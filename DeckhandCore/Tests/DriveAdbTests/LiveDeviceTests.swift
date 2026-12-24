import CryptoKit
import DriveKit
import Foundation
import Testing
@testable import DriveAdb

/// Tests against a real device or emulator, run only when `DECKHAND_LIVE_SERIAL` names one:
///
///     DECKHAND_LIVE_SERIAL=emulator-5554 swift test --filter LiveDevice
///
/// They read anything readable and write only below `/sdcard/deckhand-drive-test/`, which they remove afterwards.
enum Live {
    static let serial = ProcessInfo.processInfo.environment["DECKHAND_LIVE_SERIAL"]
    static let enabled = serial?.isEmpty == false

    static func makeFileSystem() -> AndroidDeviceFileSystem { AndroidDeviceFileSystem(serial: serial ?? "") }

    /// A folder of its own for one test, gone afterwards.
    static func withScratch<T>(_ body: (AndroidDeviceFileSystem, String) async throws -> T) async throws -> T {
        let fileSystem = makeFileSystem()
        let parent = "/sdcard/deckhand-drive-test"
        let folder = "\(parent)/\(UUID().uuidString.prefix(8))"
        try? await fileSystem.makeDirectory(parent)
        try await fileSystem.makeDirectory(folder)
        do {
            let value = try await body(fileSystem, folder)
            try await removeTree(fileSystem, folder)
            try? await fileSystem.remove(parent)   // stays when another run is using it
            return value
        } catch {
            try? await removeTree(fileSystem, folder)
            try? await fileSystem.remove(parent)
            throw error
        }
    }

    static func removeTree(_ fileSystem: AndroidDeviceFileSystem, _ path: String) async throws {
        guard let attributes = try await fileSystem.attributes(at: path) else { return }
        if attributes.kind == .directory {
            for entry in try await fileSystem.list(path) { try await removeTree(fileSystem, path + "/" + entry.name) }
        }
        try await fileSystem.remove(path)
    }

    static func sha256(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    static func randomData(_ count: Int, seed: UInt64 = 1) -> Data {
        var state = seed &* 0x9E3779B97F4A7C15 | 1
        var bytes = [UInt8](repeating: 0, count: count)
        for index in 0..<count {
            state ^= state << 13; state ^= state >> 7; state ^= state << 17
            bytes[index] = UInt8(truncatingIfNeeded: state >> 24)
        }
        return Data(bytes)
    }

    static func temporaryURL(_ name: String = UUID().uuidString) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("dh-live-\(name)")
    }

    static func median(_ samples: [Double]) -> Double { samples.sorted()[samples.count / 2] }

    static func milliseconds(_ body: () async throws -> Void) async rethrows -> Double {
        let start = DispatchTime.now().uptimeNanoseconds
        try await body()
        return Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
    }
}

@Suite(.serialized, .enabled(if: Live.enabled, "set DECKHAND_LIVE_SERIAL to run against a device"))
struct LiveDevice {
    @Test func listsTheSharedStorageWithAttributes() async throws {
        let fileSystem = Live.makeFileSystem()
        let entries = try await fileSystem.list("/sdcard")
        #expect(!entries.isEmpty)
        #expect(entries.allSatisfy { !$0.name.isEmpty && $0.name != "." && $0.name != ".." })
        #expect(entries.contains { $0.name == "Download" || $0.name == "Android" })
        let root = try await fileSystem.attributes(at: "/sdcard")
        #expect(root?.kind == .symlink)
        let primary = try await fileSystem.readLink("/sdcard")
        #expect(primary.hasPrefix("/storage"))
        let android = try #require(try await fileSystem.attributes(at: "/sdcard/Android"))
        #expect(android.kind == .directory)
        #expect(try await fileSystem.attributes(at: "/sdcard/does-not-exist-\(UUID().uuidString)") == nil)
        await #expect(throws: DeviceFileSystemError.notFound("/sdcard/does-not-exist")) { try await fileSystem.list("/sdcard/does-not-exist") }
    }

    @Test func reportsStorageUsage() async throws {
        let usage = try await Live.makeFileSystem().volumeUsage(of: "/sdcard")
        #expect(usage.totalBytes > 0)
        #expect(usage.freeBytes <= usage.totalBytes)
    }

    @Test func aRangedReadEqualsTheSameBytesOfAFullDownload() async throws {
        try await Live.withScratch { fileSystem, folder in
            let content = Live.randomData(3 * 1024 * 1024 + 12_345)
            let local = Live.temporaryURL()
            try content.write(to: local)
            defer { try? FileManager.default.removeItem(at: local) }
            try await fileSystem.upload(from: local, to: "\(folder)/big.bin", permissions: 0o660, modified: nil)

            let downloaded = Live.temporaryURL()
            defer { try? FileManager.default.removeItem(at: downloaded) }
            try await fileSystem.download("\(folder)/big.bin", to: downloaded)
            let full = try Data(contentsOf: downloaded)
            #expect(Live.sha256(full) == Live.sha256(content))

            let windows: [(UInt64, Int)] = [(0, 100), (1, 1), (65_535, 2), (65_536, 65_536), (1_048_576, 1_048_576), (1_000_003, 777_777),
                                            (3 * 1024 * 1024, 20_000), (UInt64(content.count - 10), 100), (UInt64(content.count), 10),
                                            (UInt64(content.count + 5000), 10)]
            for (offset, length) in windows {
                let window = try await fileSystem.read("\(folder)/big.bin", offset: offset, length: length)
                let expected = offset >= UInt64(full.count) ? Data() : full.subdata(in: Int(offset)..<min(full.count, Int(offset) + length))
                #expect(window == expected, "window at \(offset) of \(length)")
            }
        }
    }

    @Test func aFileRoundTripKeepsItsBytesTimeAndPermissions() async throws {
        try await Live.withScratch { fileSystem, folder in
            let content = Live.randomData(200_000, seed: 7)
            let local = Live.temporaryURL()
            try content.write(to: local)
            defer { try? FileManager.default.removeItem(at: local) }
            let stamp = Date(timeIntervalSince1970: 1_700_000_000)
            // the shared storage refuses some characters (`"`, `*`, `:`, `<`, `>`, `?`, `|`) whatever the quoting
            let name = "a b'c$e $(id) `f` ü 日本.txt"
            try await fileSystem.upload(from: local, to: "\(folder)/\(name)", permissions: 0o660, modified: stamp)
            let attributes = try #require(try await fileSystem.attributes(at: "\(folder)/\(name)"))
            #expect(attributes.kind == .file)
            #expect(attributes.size == 200_000)
            #expect(attributes.modified == stamp)
            let back = Live.temporaryURL()
            defer { try? FileManager.default.removeItem(at: back) }
            try await fileSystem.download("\(folder)/\(name)", to: back)
            #expect(Live.sha256(try Data(contentsOf: back)) == Live.sha256(content))
            // nothing of the temporary copy is left behind
            #expect(try await fileSystem.list(folder).map(\.name) == [name])
            // an empty file replaces it
            let empty = Live.temporaryURL()
            try Data().write(to: empty)
            defer { try? FileManager.default.removeItem(at: empty) }
            try await fileSystem.upload(from: empty, to: "\(folder)/\(name)", permissions: 0o660, modified: nil)
            #expect(try await fileSystem.attributes(at: "\(folder)/\(name)")?.size == 0)
            // a parent that is not there fails with its own words and leaves nothing behind
            await #expect(throws: DeviceFileSystemError.notFound("\(folder)/missing")) {
                try await fileSystem.upload(from: local, to: "\(folder)/missing/f.bin", permissions: 0o660, modified: nil)
            }
            #expect(try await fileSystem.list(folder).map(\.name) == [name])
        }
    }

    @Test func foldersMovesAndRemovals() async throws {
        try await Live.withScratch { fileSystem, folder in
            try await fileSystem.makeDirectory("\(folder)/dir one")
            await #expect(throws: DeviceFileSystemError.alreadyExists("\(folder)/dir one")) { try await fileSystem.makeDirectory("\(folder)/dir one") }
            await #expect(throws: DeviceFileSystemError.notFound("\(folder)/no/parent")) { try await fileSystem.makeDirectory("\(folder)/no/parent") }
            let local = Live.temporaryURL()
            try Data("hello".utf8).write(to: local)
            defer { try? FileManager.default.removeItem(at: local) }
            try await fileSystem.upload(from: local, to: "\(folder)/dir one/f.txt", permissions: 0o660, modified: nil)
            await #expect(throws: DeviceFileSystemError.notEmpty("\(folder)/dir one")) { try await fileSystem.remove("\(folder)/dir one") }
            try await fileSystem.move("\(folder)/dir one/f.txt", to: "\(folder)/dir one/g h.txt")
            #expect(try await fileSystem.attributes(at: "\(folder)/dir one/f.txt") == nil)
            #expect(try await fileSystem.list("\(folder)/dir one").map(\.name) == ["g h.txt"])
            await #expect(throws: DeviceFileSystemError.alreadyExists("\(folder)/dir one")) {
                try await fileSystem.move("\(folder)/dir one/g h.txt", to: "\(folder)/dir one")
            }
            try await fileSystem.setModified("\(folder)/dir one/g h.txt", to: Date(timeIntervalSince1970: 1_600_000_000))
            #expect(try await fileSystem.attributes(at: "\(folder)/dir one/g h.txt")?.modified == Date(timeIntervalSince1970: 1_600_000_000))
            await #expect(throws: DeviceFileSystemError.notADirectory("\(folder)/dir one/g h.txt")) {
                try await fileSystem.list("\(folder)/dir one/g h.txt")
            }
            await #expect(throws: DeviceFileSystemError.isADirectory("\(folder)/dir one")) {
                try await fileSystem.read("\(folder)/dir one", offset: 0, length: 10)
            }
            try await fileSystem.remove("\(folder)/dir one/g h.txt")
            try await fileSystem.remove("\(folder)/dir one")
            await #expect(throws: DeviceFileSystemError.notFound("\(folder)/dir one")) { try await fileSystem.remove("\(folder)/dir one") }
        }
    }

    @Test func manyConcurrentOperationsEachGetACleanConnection() async throws {
        let fileSystem = Live.makeFileSystem()
        let outcomes = await withTaskGroup(of: Bool.self) { group in
            for index in 0..<60 {
                group.addTask {
                    switch index % 3 {
                    case 0: return (try? await fileSystem.list("/sdcard").isEmpty) == false
                    case 1: return (try? await fileSystem.attributes(at: "/sdcard/Android")) != nil
                    default: return (try? await fileSystem.read("/sdcard/Android", offset: 0, length: 1)) == nil   // a folder: fails
                    }
                }
            }
            var all: [Bool] = []
            for await outcome in group { all.append(outcome) }
            return all
        }
        #expect(outcomes.count == 60)
        #expect(outcomes.allSatisfy { $0 })
        #expect(fileSystem.idleConnectionCount <= 4)
    }

    /// Prints the latencies a mount is made of, for the integrator: `swift test --filter LiveDevice/measuresLatency`.
    @Test func measuresLatency() async throws {
        try await Live.withScratch { fileSystem, folder in
            let serial = Live.serial ?? ""
            var lines: [String] = []
            func record(_ name: String, _ samples: [Double]) { lines.append(String(format: "%-26@ median %8.2f ms  (n=%d)", name as NSString, Live.median(samples), samples.count)) }

            _ = try await fileSystem.attributes(at: "/sdcard")   // connects, learns the features
            var samples: [Double] = []
            for _ in 0..<30 { samples.append(try await Live.milliseconds { _ = try await fileSystem.attributes(at: "/sdcard/Android") }) }
            record("stat", samples)

            // a folder of 200 entries
            let dir = "\(folder)/many"
            try await fileSystem.makeDirectory(dir)
            let tiny = Live.temporaryURL()
            try Data("x".utf8).write(to: tiny)
            defer { try? FileManager.default.removeItem(at: tiny) }
            _ = try await fileSystem.run200(dir: dir, local: tiny)
            samples = []
            for _ in 0..<10 { samples.append(try await Live.milliseconds { let entries = try await fileSystem.list(dir); #expect(entries.count == 200) }) }
            record("list 200", samples)

            let big = Live.randomData(32 * 1024 * 1024, seed: 3)
            let bigURL = Live.temporaryURL("big")
            try big.write(to: bigURL)
            defer { try? FileManager.default.removeItem(at: bigURL) }
            let uploadMs = try await Live.milliseconds { try await fileSystem.upload(from: bigURL, to: "\(folder)/big.bin", permissions: 0o660, modified: nil) }
            lines.append(String(format: "%-26@ %8.1f MiB/s (32 MiB in %.0f ms)", "upload" as NSString, 32 / (uploadMs / 1000), uploadMs))
            let downloaded = Live.temporaryURL("down")
            defer { try? FileManager.default.removeItem(at: downloaded) }
            let downloadMs = try await Live.milliseconds { try await fileSystem.download("\(folder)/big.bin", to: downloaded) }
            lines.append(String(format: "%-26@ %8.1f MiB/s (32 MiB in %.0f ms)", "download" as NSString, 32 / (downloadMs / 1000), downloadMs))

            samples = []
            for index in 0..<15 {
                samples.append(try await Live.milliseconds { _ = try await fileSystem.read("\(folder)/big.bin", offset: UInt64(index) * 1_000_003 + 20_000_000, length: 65_536) })
            }
            record("ranged read 64 KiB @20MB", samples)
            samples = []
            for index in 0..<15 {
                samples.append(try await Live.milliseconds { _ = try await fileSystem.read("\(folder)/big.bin", offset: UInt64(index) * 1_048_576, length: 1_048_576) })
            }
            record("ranged read 1 MiB aligned", samples)
            samples = []
            for _ in 0..<15 { samples.append(try await Live.milliseconds { _ = try await fileSystem.read("\(folder)/big.bin", offset: 4096, length: 4096) }) }
            record("ranged read 4 KiB @4K", samples)
            // the same through the cache: a listing and then a stat of every entry, a chunk and then small reads inside it
            let cached = CachedDeviceFileSystem(fileSystem)
            let listMs = try await Live.milliseconds { _ = try await cached.list(dir) }
            let stormMs = try await Live.milliseconds {
                for index in 0..<200 {
                    let attributes = try await cached.attributes(at: "\(dir)/file-\(index).txt")
                    #expect(attributes?.size == 1)
                }
            }
            lines.append(String(format: "%-26@ list %.1f ms, then 200 stats %.2f ms in all", "cached" as NSString, listMs, stormMs))
            let firstMs = try await Live.milliseconds { _ = try await cached.read("\(folder)/big.bin", offset: 0, length: 4096) }
            let insideMs = try await Live.milliseconds { for index in 1..<16 { _ = try await cached.read("\(folder)/big.bin", offset: UInt64(index) * 4096, length: 4096) } }
            await cached.settle()
            lines.append(String(format: "%-26@ first 4 KiB %.1f ms, next 15 reads %.2f ms in all", "cached read" as NSString, firstMs, insideMs))
            let tinyMs = try await Live.milliseconds {
                try await withThrowingTaskGroup(of: Void.self) { group in
                    for index in 0..<8 { group.addTask { _ = try await fileSystem.read("\(folder)/big.bin", offset: UInt64(index) * 1_048_576, length: 1_048_576) } }
                    try await group.waitForAll()
                }
            }
            lines.append(String(format: "%-26@ 8 x 1 MiB in parallel: %.1f ms", "parallel reads" as NSString, tinyMs))
            print("LIVE LATENCY [\(serial)]\n" + lines.joined(separator: "\n"))
        }
    }
}

extension AndroidDeviceFileSystem {
    /// Fills a folder with 200 small files (for the listing measurement), in a handful of commands.
    fileprivate func run200(dir: String, local: URL) async throws {
        for index in 0..<200 {
            try await upload(from: local, to: "\(dir)/file-\(index).txt", permissions: 0o660, modified: nil)
        }
    }
}
