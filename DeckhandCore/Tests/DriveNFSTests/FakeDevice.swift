import DriveKit
import Foundation

/// An in-memory `DeviceFileSystem` with the behaviour of the adb one that matters here: a missing path has no attributes, a
/// folder is removed only when empty, and a move over a file replaces it. Counts every call and can fail or slow any of them.
actor FakeDevice: DeviceFileSystem {
    struct Item {
        var kind: RemoteFileAttributes.Kind
        var data = Data()
        var modified = Date(timeIntervalSince1970: 1_700_000_000)
        var permissions: UInt16 = 0o644
        var target = ""
    }

    private(set) var items: [String: Item] = ["/": Item(kind: .directory, permissions: 0o755)]
    private(set) var calls: [String: Int] = [:]
    private var failures: [String: [DeviceFileSystemError]] = [:]
    private var delays: [String: Duration] = [:]
    private(set) var uploads: [(path: String, size: Int)] = []
    /// Every path any call was given, in order.
    private(set) var touched: [String] = []
    private var active = 0
    /// The most calls that were ever in progress at once.
    private(set) var peak = 0
    var usage = RemoteVolumeUsage(totalBytes: 64 << 30, freeBytes: 20 << 30)

    // MARK: Setup and inspection

    func put(_ path: String, _ data: Data = Data(), permissions: UInt16 = 0o644, modified: Date? = nil) {
        makeParents(of: path)
        items[path] = Item(kind: .file, data: data, modified: modified ?? Date(timeIntervalSince1970: 1_700_000_000), permissions: permissions)
    }

    func put(_ path: String, text: String, permissions: UInt16 = 0o644, modified: Date? = nil) {
        put(path, Data(text.utf8), permissions: permissions, modified: modified)
    }

    func putDirectory(_ path: String) {
        makeParents(of: path)
        items[path] = Item(kind: .directory, permissions: 0o775)
    }

    func putLink(_ path: String, to target: String) {
        makeParents(of: path)
        items[path] = Item(kind: .symlink, permissions: 0o777, target: target)
    }

    func data(_ path: String) -> Data? { items[path]?.data }
    func exists(_ path: String) -> Bool { items[path] != nil }
    func count(_ operation: String) -> Int { calls[operation, default: 0] }
    func resetCounters() { calls = [:] }
    func paths() -> [String] { items.keys.sorted() }

    /// The next `times` calls of `operation` throw `error`.
    func fail(_ operation: String, with error: DeviceFileSystemError, times: Int = 1) {
        failures[operation, default: []].append(contentsOf: Array(repeating: error, count: times))
    }

    func delay(_ operation: String, _ duration: Duration?) {
        delays[operation] = duration
    }

    func setUsage(_ usage: RemoteVolumeUsage) { self.usage = usage }

    private func makeParents(of path: String) {
        var parent = (path as NSString).deletingLastPathComponent
        var missing: [String] = []
        while parent != "/", !parent.isEmpty, items[parent] == nil {
            missing.append(parent)
            parent = (parent as NSString).deletingLastPathComponent
        }
        for directory in missing { items[directory] = Item(kind: .directory, permissions: 0o775) }
    }

    private func enter(_ operation: String, _ path: String) async throws {
        calls[operation, default: 0] += 1
        touched.append(path)
        active += 1
        peak = max(peak, active)
        defer { active -= 1 }
        if let delay = delays[operation] { try await Task.sleep(for: delay) }
        if var queue = failures[operation], !queue.isEmpty {
            let error = queue.removeFirst()
            failures[operation] = queue
            throw error
        }
    }

    private func attributes(of item: Item) -> RemoteFileAttributes {
        RemoteFileAttributes(
            kind: item.kind, size: item.kind == .directory ? 4096 : UInt64(item.kind == .symlink ? item.target.utf8.count : item.data.count),
            modified: item.modified, permissions: item.permissions)
    }

    private func children(of path: String) -> [(name: String, item: Item)] {
        let prefix = path == "/" ? "/" : path + "/"
        return items.compactMap { key, item in
            guard key != "/", key.hasPrefix(prefix) else { return nil }
            let rest = key.dropFirst(prefix.count)
            return rest.contains("/") ? nil : (String(rest), item)
        }
    }

    // MARK: DeviceFileSystem

    func attributes(at path: String) async throws -> RemoteFileAttributes? {
        try await enter("attributes", path)
        return items[path].map(attributes(of:))
    }

    /// A listing is taken when the call arrives and answered after the delay, as a device that is slow to send it does.
    private(set) var listsBeforeDelay = false
    func setListsBeforeDelay(_ on: Bool) { listsBeforeDelay = on }

    func list(_ path: String) async throws -> [RemoteEntry] {
        if listsBeforeDelay {
            let early = items[path].flatMap { $0.kind == .directory ? children(of: path).map { RemoteEntry(name: $0.name, attributes: attributes(of: $0.item)) } : nil }
            try await enter("list", path)
            if let early { return early }
        }
        try await enter("list", path)
        guard let item = items[path] else { throw DeviceFileSystemError.notFound(path) }
        guard item.kind == .directory else { throw DeviceFileSystemError.notADirectory(path) }
        return children(of: path).map { RemoteEntry(name: $0.name, attributes: attributes(of: $0.item)) }
    }

    func read(_ path: String, offset: UInt64, length: Int) async throws -> Data {
        try await enter("read", path)
        guard let item = items[path] else { throw DeviceFileSystemError.notFound(path) }
        guard item.kind != .directory else { throw DeviceFileSystemError.isADirectory(path) }
        guard offset < UInt64(item.data.count) else { return Data() }
        let start = Int(offset)
        return Data(item.data[start..<min(item.data.count, start + length)])
    }

    func readLink(_ path: String) async throws -> String {
        try await enter("readLink", path)
        guard let item = items[path], item.kind == .symlink else { throw DeviceFileSystemError.notFound(path) }
        return item.target
    }

    func download(_ path: String, to destination: URL) async throws {
        try await enter("download", path)
        guard let item = items[path] else { throw DeviceFileSystemError.notFound(path) }
        try item.data.write(to: destination)
    }

    func upload(from source: URL, to path: String, permissions: UInt16, modified: Date?) async throws {
        try await enter("upload", path)
        let parent = (path as NSString).deletingLastPathComponent
        guard items[parent]?.kind == .directory else { throw DeviceFileSystemError.notFound(parent) }
        if items[path]?.kind == .directory { throw DeviceFileSystemError.isADirectory(path) }
        let data = try Data(contentsOf: source)
        items[path] = Item(kind: .file, data: data, modified: modified ?? Date(), permissions: permissions)
        uploads.append((path, data.count))
    }

    func makeDirectory(_ path: String) async throws {
        try await enter("makeDirectory", path)
        let parent = (path as NSString).deletingLastPathComponent
        guard items[parent]?.kind == .directory else { throw DeviceFileSystemError.notFound(parent) }
        guard items[path] == nil else { throw DeviceFileSystemError.alreadyExists(path) }
        items[path] = Item(kind: .directory, permissions: 0o775)
    }

    func remove(_ path: String) async throws {
        try await enter("remove", path)
        guard let item = items[path] else { throw DeviceFileSystemError.notFound(path) }
        if item.kind == .directory, !children(of: path).isEmpty { throw DeviceFileSystemError.notEmpty(path) }
        items[path] = nil
    }

    func move(_ path: String, to destination: String) async throws {
        try await enter("move", path)
        guard let item = items[path] else { throw DeviceFileSystemError.notFound(path) }
        let parent = (destination as NSString).deletingLastPathComponent
        guard items[parent]?.kind == .directory else { throw DeviceFileSystemError.notFound(parent) }
        if let existing = items[destination] {
            if existing.kind == .directory || item.kind == .directory { throw DeviceFileSystemError.alreadyExists(destination) }
        }
        items[path] = nil
        items[destination] = item
        if item.kind == .directory {
            let prefix = path + "/"
            for (key, value) in items where key.hasPrefix(prefix) {
                items[key] = nil
                items[destination + "/" + key.dropFirst(prefix.count)] = value
            }
        }
    }

    func setModified(_ path: String, to date: Date) async throws {
        try await enter("setModified", path)
        guard items[path] != nil else { throw DeviceFileSystemError.notFound(path) }
        items[path]?.modified = date
    }

    func setPermissions(_ path: String, to permissions: UInt16) async throws {
        try await enter("setPermissions", path)
        guard items[path] != nil else { throw DeviceFileSystemError.notFound(path) }
        items[path]?.permissions = permissions
    }

    func volumeUsage(of path: String) async throws -> RemoteVolumeUsage {
        try await enter("volumeUsage", path)
        return usage
    }
}
