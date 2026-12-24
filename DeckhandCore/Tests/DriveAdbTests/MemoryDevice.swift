import DriveKit
import Foundation

/// A device in memory that counts what it is asked, and can hold its answers back.
actor MemoryDevice: DeviceFileSystem {
    struct Node {
        var kind: RemoteFileAttributes.Kind
        var data = Data()
        var modified = Date(timeIntervalSince1970: 1_700_000_000)
        var permissions: UInt16 = 0o644
        var target = ""

        var attributes: RemoteFileAttributes {
            RemoteFileAttributes(kind: kind, size: kind == .directory ? 4096 : UInt64(kind == .symlink ? target.utf8.count : data.count),
                                 modified: modified, permissions: permissions)
        }
    }

    struct Read: Equatable {
        var path: String
        var offset: UInt64
        var length: Int
    }

    private(set) var nodes: [String: Node] = ["/": Node(kind: .directory)]
    private(set) var counts: [String: Int] = [:]
    private(set) var reads: [Read] = []
    private var held: Set<String> = []
    private var waiting: [String: [CheckedContinuation<Void, Never>]] = [:]
    var failing: Set<String> = []
    /// Like the shared storage of a phone: `IMG.JPG` is `img.jpg`.
    private(set) var caseInsensitive = false

    func makeCaseInsensitive() { caseInsensitive = true }

    func count(_ operation: String) -> Int { counts[operation, default: 0] }
    func resetCounts() { counts = [:]; reads = [] }
    func fail(_ operations: Set<String>) { failing = operations }

    // MARK: arranging the device without counting

    func addFile(_ path: String, _ data: Data, modified: Date = Date(timeIntervalSince1970: 1_700_000_000)) {
        addParents(path)
        nodes[path] = Node(kind: .file, data: data, modified: modified)
        touchParent(path)
    }

    func addDirectory(_ path: String) {
        addParents(path)
        if nodes[path] == nil { nodes[path] = Node(kind: .directory) }
    }

    func addLink(_ path: String, to target: String) {
        addParents(path)
        nodes[path] = Node(kind: .symlink, target: target)
    }

    /// Someone else changes a file on the device.
    func change(_ path: String, _ data: Data, modified: Date) {
        nodes[path]?.data = data
        nodes[path]?.modified = modified
    }

    func delete(_ path: String) {
        nodes[path] = nil
        touchParent(path)
    }

    func data(_ path: String) -> Data? { nodes[path]?.data }

    private func addParents(_ path: String) {
        var parent = DeviceFileSystemPaths.parent(path)
        while parent != "/" {
            if nodes[parent] == nil { nodes[parent] = Node(kind: .directory) }
            parent = DeviceFileSystemPaths.parent(parent)
        }
    }

    private func touchParent(_ path: String) {
        let parent = DeviceFileSystemPaths.parent(path)
        guard let modified = nodes[parent]?.modified else { return }
        nodes[parent]?.modified = modified.addingTimeInterval(1)
    }

    // MARK: holding answers back

    func hold(_ operations: Set<String>) { held.formUnion(operations) }

    func release() {
        held = []
        let all = waiting.values.flatMap { $0 }
        waiting = [:]
        for continuation in all { continuation.resume() }
    }

    private func gate(_ operation: String) async {
        guard held.contains(operation) else { return }
        await withCheckedContinuation { waiting[operation, default: []].append($0) }
    }

    private func enter(_ operation: String) throws {
        counts[operation, default: 0] += 1
        if failing.contains(operation) { throw DeviceFileSystemError.failed("\(operation) failed") }
    }

    // MARK: DeviceFileSystem

    func attributes(at path: String) async throws -> RemoteFileAttributes? {
        try enter("attributes")
        let answer = (nodes[path] ?? (caseInsensitive ? nodes.first { $0.key.lowercased() == path.lowercased() }?.value : nil))?.attributes
        await gate("attributes")
        return answer
    }

    func list(_ path: String) async throws -> [RemoteEntry] {
        try enter("list")
        guard let node = nodes[path] else { throw DeviceFileSystemError.notFound(path) }
        guard node.kind == .directory else { throw DeviceFileSystemError.notADirectory(path) }
        let prefix = path == "/" ? "/" : path + "/"
        let entries = nodes.compactMap { key, value -> RemoteEntry? in
            guard key.hasPrefix(prefix), key != path, !key.dropFirst(prefix.count).contains("/") else { return nil }
            return RemoteEntry(name: String(key.dropFirst(prefix.count)), attributes: value.attributes)
        }.sorted { $0.name < $1.name }
        await gate("list")
        return entries
    }

    func read(_ path: String, offset: UInt64, length: Int) async throws -> Data {
        try enter("read")
        reads.append(Read(path: path, offset: offset, length: length))
        guard let node = nodes[path] else { throw DeviceFileSystemError.notFound(path) }
        guard node.kind == .file else { throw DeviceFileSystemError.isADirectory(path) }
        let from = Int(min(offset, UInt64(node.data.count)))
        let answer = node.data.subdata(in: from..<min(node.data.count, from + length))
        await gate("read")
        return answer
    }

    func readLink(_ path: String) async throws -> String {
        try enter("readLink")
        guard let node = nodes[path], node.kind == .symlink else { throw DeviceFileSystemError.failed("not a link") }
        return node.target
    }

    func download(_ path: String, to destination: URL) async throws {
        try enter("download")
        guard let node = nodes[path] else { throw DeviceFileSystemError.notFound(path) }
        try node.data.write(to: destination)
    }

    func upload(from source: URL, to path: String, permissions: UInt16, modified: Date?) async throws {
        try enter("upload")
        let content = try Data(contentsOf: source)
        var node = Node(kind: .file, data: content)
        node.permissions = permissions
        node.modified = modified ?? Date(timeIntervalSince1970: 1_800_000_000)
        nodes[path] = node
        touchParent(path)
    }

    func makeDirectory(_ path: String) async throws {
        try enter("makeDirectory")
        if nodes[path] != nil { throw DeviceFileSystemError.alreadyExists(path) }
        nodes[path] = Node(kind: .directory)
        touchParent(path)
    }

    func remove(_ path: String) async throws {
        try enter("remove")
        guard nodes[path] != nil else { throw DeviceFileSystemError.notFound(path) }
        let prefix = path + "/"
        for key in nodes.keys where key == path || key.hasPrefix(prefix) { nodes[key] = nil }
        touchParent(path)
    }

    func move(_ path: String, to destination: String) async throws {
        try enter("move")
        guard let node = nodes[path] else { throw DeviceFileSystemError.notFound(path) }
        let prefix = path + "/"
        for key in nodes.keys where key.hasPrefix(prefix) {
            nodes[destination + "/" + key.dropFirst(prefix.count)] = nodes[key]
            nodes[key] = nil
        }
        nodes[destination] = node
        nodes[path] = nil
        touchParent(path)
        touchParent(destination)
    }

    func setModified(_ path: String, to date: Date) async throws {
        try enter("setModified")
        guard nodes[path] != nil else { throw DeviceFileSystemError.notFound(path) }
        nodes[path]?.modified = date
    }

    func setPermissions(_ path: String, to permissions: UInt16) async throws {
        try enter("setPermissions")
        guard nodes[path] != nil else { throw DeviceFileSystemError.notFound(path) }
        nodes[path]?.permissions = permissions
    }

    func volumeUsage(of path: String) async throws -> RemoteVolumeUsage {
        try enter("volumeUsage")
        return RemoteVolumeUsage(totalBytes: 1000, freeBytes: 400)
    }
}

enum DeviceFileSystemPaths {
    static func parent(_ path: String) -> String {
        guard let slash = path.lastIndex(of: "/"), slash != path.startIndex else { return "/" }
        return String(path[..<slash])
    }
}

/// A clock the test moves by hand.
final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var time: TimeInterval = 1000

    var now: TimeInterval { lock.withLock { time } }
    func advance(_ seconds: TimeInterval) { lock.withLock { time += seconds } }
}
