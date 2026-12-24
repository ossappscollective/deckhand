import DriveKit
import Darwin
import Foundation
import Testing
@testable import DriveProvider

let deviceRoot = "/storage/emulated/0"

func pid(_ path: String) -> String { "p:" + path }
func dev(_ path: String) -> String { deviceRoot + path }

/// A service over an in-memory device with a small tree:
/// DCIM/Camera/a.jpg, Download/(empty), Music/song.mp3, notes.txt.
struct Fixture {
    let fs: MemoryFileSystem
    let service: DriveProviderService

    static func make(
        populate: (MemoryFileSystem) async -> Void = { _ in }, configure: (inout DriveProviderService.Configuration) -> Void = { _ in }
    ) async -> Fixture {
        let fs = MemoryFileSystem()
        await fs.addDirectory(dev("/DCIM/Camera"))
        await fs.addDirectory(dev("/Download"))
        await fs.addFile(dev("/DCIM/Camera/a.jpg"), text: "not really a jpeg")
        await fs.addFile(dev("/Music/song.mp3"), text: "la la la")
        await fs.addFile(dev("/notes.txt"), text: "hello")
        await populate(fs)
        var configuration = DriveProviderService.Configuration(rootPath: deviceRoot)
        configuration.attributeTTL = .seconds(60)
        configure(&configuration)
        return Fixture(fs: fs, service: DriveProviderService(fileSystem: fs, configuration: configuration))
    }

    func names(_ identifier: String = ProviderID.root) async throws -> [String] {
        var names: [String] = []
        var page: Data?
        repeat {
            let result = try await service.folderContent(identifier, page: page, pageSize: 1000)
            names += result.items.map(\.name)
            page = result.next
        } while page != nil
        return names
    }
}

/// The folder of the files of this test process, taken away when it ends: a test that fails or forgets its `defer` leaves nothing in
/// the temporary folder.
private let scratchFolder: URL = {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("dh-provider-tests-\(getpid())-\(UUID().uuidString.prefix(8))")
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    atexit { try? FileManager.default.removeItem(at: scratchFolder) }
    return url
}()

/// A place for a file (not made). A test removes it with a `defer`.
func temporaryURL(_ name: String = UUID().uuidString) -> URL {
    scratchFolder.appendingPathComponent("\(UUID().uuidString.prefix(8))-\(name)")
}

func temporaryFile(_ data: Data) throws -> URL {
    let url = temporaryURL()
    try data.write(to: url)
    return url
}

/// Bytes that differ from place to place, so that a range read from the wrong offset shows.
func patterned(_ count: Int) -> Data {
    Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 8) })
}
