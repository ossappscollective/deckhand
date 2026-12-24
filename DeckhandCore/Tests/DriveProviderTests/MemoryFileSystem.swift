import DriveKit
import Foundation

/// A device in memory, with counters for what the provider asks of it.
actor MemoryFileSystem: DeviceFileSystem {
    enum Node {
        case file(Data)
        case directory
        case link(String)
        case other
    }

    struct Entry {
        var node: Node
        var permissions: UInt16
        var modified: Date
    }

    private(set) var entries: [String: Entry] = ["/": Entry(node: .directory, permissions: 0o775, modified: Date(timeIntervalSince1970: 1_700_000_000))]
    private var clock: TimeInterval = 1_700_000_000

    private(set) var listCalls: [String] = []
    private(set) var attributeCalls: [String] = []
    private(set) var reads: [(path: String, offset: UInt64, length: Int)] = []
    private(set) var downloads: [String] = []
    private(set) var uploads: [String] = []
    /// Time `list` takes, to let another call run in the middle of a listing.
    var listDelay: Duration = .zero
    /// Runs inside `download` (to change the file while it is copied).
    var onDownload: (@Sendable (MemoryFileSystem, String) async -> Void)?
    var failure: DeviceFileSystemError?
    /// Like the shared storage of a phone: `IMG.JPG` is `img.jpg`.
    private(set) var caseInsensitive = false

    func setListDelay(_ delay: Duration) { listDelay = delay }
    func setOnDownload(_ hook: (@Sendable (MemoryFileSystem, String) async -> Void)?) { onDownload = hook }
    func setFailure(_ error: DeviceFileSystemError?) { failure = error }
    func makeCaseInsensitive() { caseInsensitive = true }

    func resetCounters() {
        listCalls = []
        attributeCalls = []
        reads = []
        downloads = []
        uploads = []
    }

    private func tick() -> Date {
        clock += 10
        return Date(timeIntervalSince1970: clock)
    }

    // MARK: Building a tree

    func addDirectory(_ path: String, permissions: UInt16 = 0o775) {
        var current = ""
        for part in path.split(separator: "/") {
            current += "/" + part
            if entries[current] == nil { entries[current] = Entry(node: .directory, permissions: permissions, modified: tick()) }
        }
    }

    func addFile(_ path: String, _ data: Data, permissions: UInt16 = 0o664, modified: Date? = nil) {
        addDirectory(ProviderPathForTests.parent(path))
        entries[path] = Entry(node: .file(data), permissions: permissions, modified: modified ?? tick())
    }

    func addFile(_ path: String, text: String) { addFile(path, Data(text.utf8)) }

    func addLink(_ path: String, to target: String) {
        addDirectory(ProviderPathForTests.parent(path))
        entries[path] = Entry(node: .link(target), permissions: 0o777, modified: tick())
    }

    func addOther(_ path: String) {
        entries[path] = Entry(node: .other, permissions: 0o600, modified: tick())
    }

    /// Changes a file as another program on the device would.
    func overwrite(_ path: String, _ data: Data) {
        entries[path] = Entry(node: .file(data), permissions: entries[path]?.permissions ?? 0o664, modified: tick())
    }

    func delete(_ path: String) {
        for key in entries.keys where key == path || key.hasPrefix(path + "/") { entries[key] = nil }
    }

    func data(_ path: String) -> Data? {
        if case .file(let data) = entries[path]?.node { return data }
        return nil
    }

    func exists(_ path: String) -> Bool { entries[path] != nil }

    func children(_ path: String) -> [String] {
        entries.keys.filter { $0 != "/" && ProviderPathForTests.parent($0) == path }.map { ProviderPathForTests.name($0) }.sorted()
    }

    private func attributes(of entry: Entry) -> RemoteFileAttributes {
        switch entry.node {
        case .file(let data): RemoteFileAttributes(kind: .file, size: UInt64(data.count), modified: entry.modified, permissions: entry.permissions)
        case .directory: RemoteFileAttributes(kind: .directory, size: 4096, modified: entry.modified, permissions: entry.permissions)
        case .link(let target): RemoteFileAttributes(kind: .symlink, size: UInt64(target.utf8.count), modified: entry.modified, permissions: entry.permissions)
        case .other: RemoteFileAttributes(kind: .other, size: 0, modified: entry.modified, permissions: entry.permissions)
        }
    }

    private func check() throws {
        if let failure { throw failure }
    }

    // MARK: DeviceFileSystem

    func attributes(at path: String) async throws -> RemoteFileAttributes? {
        try check()
        attributeCalls.append(path)
        return (entries[path] ?? (caseInsensitive ? entries.first { $0.key.lowercased() == path.lowercased() }?.value : nil)).map(attributes(of:))
    }

    func list(_ path: String) async throws -> [RemoteEntry] {
        try check()
        listCalls.append(path)
        guard let entry = entries[path] else { throw DeviceFileSystemError.notFound(path) }
        guard case .directory = entry.node else { throw DeviceFileSystemError.notADirectory(path) }
        let result = children(path).map { name in
            RemoteEntry(name: name, attributes: attributes(of: entries[path == "/" ? "/" + name : path + "/" + name]!))
        }
        if listDelay > .zero { try await Task.sleep(for: listDelay) }
        return result
    }

    func read(_ path: String, offset: UInt64, length: Int) async throws -> Data {
        try check()
        reads.append((path, offset, length))
        guard case .file(let data) = entries[path]?.node else { throw DeviceFileSystemError.notFound(path) }
        guard offset < UInt64(data.count) else { return Data() }
        let end = min(Int(offset) + length, data.count)
        return data.subdata(in: Int(offset)..<end)
    }

    func readLink(_ path: String) async throws -> String {
        try check()
        guard case .link(let target) = entries[path]?.node else { throw DeviceFileSystemError.notFound(path) }
        return target
    }

    func download(_ path: String, to destination: URL) async throws {
        try check()
        downloads.append(path)
        guard case .file(let data) = entries[path]?.node else { throw DeviceFileSystemError.notFound(path) }
        if let onDownload { await onDownload(self, path) }
        try data.write(to: destination)
    }

    func upload(from source: URL, to path: String, permissions: UInt16, modified: Date?) async throws {
        try check()
        uploads.append(path)
        let parent = ProviderPathForTests.parent(path)
        guard case .directory = entries[parent]?.node else { throw DeviceFileSystemError.notFound(parent) }
        if case .directory = entries[path]?.node { throw DeviceFileSystemError.isADirectory(path) }
        let data = try Data(contentsOf: source)
        entries[path] = Entry(node: .file(data), permissions: permissions, modified: modified ?? tick())
    }

    func makeDirectory(_ path: String) async throws {
        try check()
        guard entries[path] == nil else { throw DeviceFileSystemError.alreadyExists(path) }
        guard case .directory = entries[ProviderPathForTests.parent(path)]?.node else { throw DeviceFileSystemError.notFound(path) }
        entries[path] = Entry(node: .directory, permissions: 0o775, modified: tick())
    }

    func remove(_ path: String) async throws {
        try check()
        guard entries[path] != nil else { throw DeviceFileSystemError.notFound(path) }
        if case .directory = entries[path]?.node, !children(path).isEmpty { throw DeviceFileSystemError.notEmpty(path) }
        entries[path] = nil
    }

    func move(_ path: String, to destination: String) async throws {
        try check()
        guard entries[path] != nil else { throw DeviceFileSystemError.notFound(path) }
        let sameItem = caseInsensitive && path.lowercased() == destination.lowercased()
        guard sameItem || entries[destination] == nil else { throw DeviceFileSystemError.alreadyExists(destination) }
        for key in entries.keys.sorted() where key == path || key.hasPrefix(path + "/") {
            entries[destination + key.dropFirst(path.count)] = entries[key]
            entries[key] = nil
        }
    }

    func setModified(_ path: String, to date: Date) async throws {
        try check()
        guard entries[path] != nil else { throw DeviceFileSystemError.notFound(path) }
        entries[path]?.modified = date
    }

    func setPermissions(_ path: String, to permissions: UInt16) async throws {
        try check()
        entries[path]?.permissions = permissions
    }

    func volumeUsage(of path: String) async throws -> RemoteVolumeUsage {
        RemoteVolumeUsage(totalBytes: 1 << 30, freeBytes: 1 << 29)
    }
}

enum ProviderPathForTests {
    static func parent(_ path: String) -> String {
        guard let slash = path.lastIndex(of: "/"), slash != path.startIndex else { return "/" }
        return String(path[..<slash])
    }

    static func name(_ path: String) -> String { String(path[path.index(after: path.lastIndex(of: "/")!)...]) }
}
