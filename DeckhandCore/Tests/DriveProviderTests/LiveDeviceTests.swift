// Runs the provider against a real device or emulator over adb. It needs the adb client of `DriveAdb`, which this test target does not
// depend on: to run these, add "DriveAdb" to the dependencies of DriveProviderTests, build with `-Xswiftc -DLIVE_ADB`, and set
// `DECKHAND_LIVE_DRIVE=1`. Reads anywhere; writes only below /sdcard/deckhand-drive-test/, which it creates and removes.
//
//   DECKHAND_LIVE_DRIVE=1 [DECKHAND_LIVE_SERIAL=emulator-5554] swift test -Xswiftc -DLIVE_ADB --filter LiveDevice
#if LIVE_ADB
import DriveAdb
import DriveKit
import Foundation
import Testing
@testable import DriveProvider

private let live = ProcessInfo.processInfo.environment["DECKHAND_LIVE_DRIVE"] != nil
private let serial = ProcessInfo.processInfo.environment["DECKHAND_LIVE_SERIAL"] ?? "emulator-5554"
private let sandbox = "/sdcard/deckhand-drive-test"

private func timed<T>(_ label: String, _ body: () async throws -> T) async rethrows -> T {
    let start = ContinuousClock.now
    let result = try await body()
    print("LIVE \(serial) \(label): \(ContinuousClock.now - start)")
    return result
}

@Suite("LiveDevice", .serialized, .enabled(if: live))
struct LiveDeviceTests {
    @Test func browsingTheSharedStorage() async throws {
        let fs = AndroidDeviceFileSystem(serial: serial)
        defer { fs.close() }
        let service = DriveProviderService(fileSystem: fs, configuration: .init(rootPath: "/storage/emulated/0"))
        let root = try await timed("root item") { try await service.item(ProviderID.root) }
        #expect(root.isFolder)
        let first = try await timed("list root") { try await service.folderContent(ProviderID.root, page: nil, pageSize: 50) }
        #expect(!first.items.isEmpty)
        // The listing answers every item that was in it, without the device.
        let start = ContinuousClock.now
        for item in first.items { _ = try await service.item(item.identifier) }
        print("LIVE \(serial) \(first.items.count) item lookups after the listing: \(ContinuousClock.now - start)")
        #expect(ContinuousClock.now - start < .milliseconds(200))
        for folder in first.items where folder.isFolder && !folder.name.hasPrefix(".") && folder.name != "Android" {
            let content = try await timed("list \(folder.name)") { try await service.folderContent(folder.identifier, page: nil) }
            #expect(content.items.allSatisfy { $0.parentIdentifier == folder.identifier })
        }
    }

    @Test func aRangeOfABigFileAndAThumbnail() async throws {
        let fs = AndroidDeviceFileSystem(serial: serial)
        defer { fs.close() }
        let service = DriveProviderService(fileSystem: fs, configuration: .init(rootPath: "/storage/emulated/0"))
        var big: ProviderItem?
        var picture: ProviderItem?
        var queue = [ProviderID.root]
        var visited = 0
        while let folder = queue.first, visited < 40, big == nil || picture == nil {
            queue.removeFirst()
            visited += 1
            guard let page = try? await service.folderContent(folder, page: nil, pageSize: 500) else { continue }
            for item in page.items {
                if item.isFolder, item.name != "Android" { queue.append(item.identifier) }
                if item.kind == .file, item.size > 12 << 20, big == nil { big = item }
                if item.kind == .file, item.size > 100_000, ThumbnailGenerator.supports(name: item.name), picture == nil { picture = item }
            }
        }
        if let big {
            let destination = temporaryURL("live-range")
            defer { try? FileManager.default.removeItem(at: destination) }
            let location = big.size / 2
            let fetched = try await timed("range of \(big.name) (\(big.size / 1_000_000) MB)") {
                try await service.fetchPartialContents(big.identifier, location: location, length: 64 << 10, alignment: 16384, to: destination)
            }
            let expected = try await fs.read(big.path, offset: fetched.location, length: Int(fetched.length))
            let handle = try FileHandle(forReadingFrom: destination)
            try handle.seek(toOffset: fetched.location)
            let written = try handle.read(upToCount: Int(fetched.length))
            #expect(written == expected)
            #expect(fetched.length < big.size)
        } else {
            print("LIVE \(serial): no file over 12 MB found, range test skipped")
        }
        if let picture {
            let data = try await timed("thumbnail of \(picture.name) (\(picture.size / 1000) kB)") {
                try await service.thumbnail(picture.identifier, maxPixel: 256)
            }
            print("LIVE \(serial) thumbnail bytes: \(data?.count ?? 0)")
        } else {
            print("LIVE \(serial): no picture found, thumbnail test skipped")
        }
    }

    @Test func writingAndChangesInTheSandboxFolder() async throws {
        let fs = AndroidDeviceFileSystem(serial: serial)
        defer { fs.close() }
        // A run that failed halfway leaves its folder: it goes first, and the folder goes again at the end.
        try? await Self.removeTree(fs, sandbox)
        try await fs.makeDirectory(sandbox)
        let service = DriveProviderService(fileSystem: fs, configuration: .init(rootPath: sandbox))

        let folder = try await service.createItem(ProviderCreateRequest(parentIdentifier: ProviderID.root, name: "sub", kind: .folder))
        let source = try temporaryFile(Data("live content".utf8))
        defer { try? FileManager.default.removeItem(at: source) }
        let file = try await timed("create a file") {
            try await service.createItem(ProviderCreateRequest(parentIdentifier: folder.identifier, name: "inner.txt", kind: .file, contents: source))
        }
        #expect(file.size == 12)
        #expect(try await fs.read(sandbox + "/sub/inner.txt", offset: 0, length: 100) == Data("live content".utf8))

        // A change made on the device is found by a poll.
        _ = try await service.folderContent(folder.identifier, page: nil)
        let anchor = await service.currentAnchor()
        try await fs.upload(from: source, to: sandbox + "/sub/other.txt", permissions: 0o660, modified: nil)
        #expect(await service.pollNow(path: sandbox + "/sub"))
        let changes = try await service.changes(in: ProviderID.workingSet, since: anchor)
        #expect(changes.updated.map(\.name) == ["other.txt"])

        // So is one in a folder that the system holds on disk, with nobody watching it.
        await service.setMaterialized([folder.identifier])
        try await fs.upload(from: source, to: sandbox + "/sub/third.txt", permissions: 0o660, modified: nil)
        await service.pollWatched()
        let more = try await service.changes(in: ProviderID.workingSet, since: changes.anchor)
        #expect(more.updated.map(\.name) == ["third.txt"])

        // A rename keeps the identifier and a folder move takes its content along.
        let renamed = try await service.modifyItem(ProviderModifyRequest(identifier: file.identifier, newName: "renamed.txt"))
        #expect(renamed.item.identifier == file.identifier)
        let moved = try await service.modifyItem(ProviderModifyRequest(identifier: folder.identifier, newName: "moved"))
        #expect(moved.item.identifier == folder.identifier)
        #expect(try await service.item(file.identifier).path == sandbox + "/moved/renamed.txt")

        let destination = temporaryURL("live-fetch")
        defer { try? FileManager.default.removeItem(at: destination) }
        _ = try await service.fetchContents(file.identifier, to: destination)
        #expect(try Data(contentsOf: destination) == Data("live content".utf8))

        try await timed("delete a folder with its content") { try await service.deleteItem(folder.identifier, recursive: true) }
        #expect(try await fs.attributes(at: sandbox + "/moved") == nil)
        try await Self.removeTree(fs, sandbox)
    }

    private static func removeTree(_ fs: AndroidDeviceFileSystem, _ path: String) async throws {
        for entry in try await fs.list(path) {
            let child = path + "/" + entry.name
            if entry.attributes.kind == .directory { try await removeTree(fs, child) } else { try await fs.remove(child) }
        }
        try await fs.remove(path)
    }
}
#endif
