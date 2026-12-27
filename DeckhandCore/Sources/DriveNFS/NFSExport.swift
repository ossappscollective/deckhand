import DriveKit
import Darwin
import Foundation
import Synchronization

public struct NFSExportOptions: Sendable {
    /// Every change is refused with `NFS3ERR_ROFS`.
    public var readOnly = false
    /// The owner every item shows (the Mac user running the server), so Finder treats the volume as the user's own.
    public var ownerUID: UInt32 = geteuid()
    public var ownerGID: UInt32 = getegid()
    /// A file with pending writes is uploaded this long after the last write (some clients never COMMIT).
    public var idleFlushDelay: Duration = .seconds(2)
    /// How long a COMMIT (or a synchronous WRITE) waits for the upload before it answers "try again" (`NFS3ERR_JUKEBOX`). A client
    /// gives up on a call after about ten seconds, which a big file does not upload in.
    public var commitPatience: Duration = .seconds(4)
    /// For this long after an upload, a write of the bytes the device already has is dropped (a client sends its buffers again when
    /// a COMMIT was answered "try again").
    public var retransmitWindow: Duration = .seconds(120)
    /// How many times in a row the idle flush tries a failing upload (a COMMIT always tries).
    public var maxAutomaticUploadAttempts = 3
    /// How long what the device said about an item (from a listing or a stat) is believed.
    public var attributeCacheTime: Duration = .seconds(3)
    public var negativeCacheTime: Duration = .seconds(1)
    /// File ids kept before the least recently used ones nobody depends on are forgotten.
    public var maxInodes = 200_000
    /// The largest READ or WRITE (FSINFO's rtmax and wtmax).
    public var maxTransferSize = 1 << 20
    /// Where written data waits for its upload (a folder of its own is made inside). The temporary directory by default.
    public var stagingDirectory: URL?
    /// Shows an empty `.metadata_never_index` in the root, which tells Spotlight not to index the device.
    public var exposeNeverIndex = true
    /// How much the in-memory files of macOS (`MacJunk`) may hold in all.
    public var overlayQuota = 64 << 20
    /// How many of those files and folders there are at most (empty ones count): past it the least recently used go, because macOS
    /// makes one `._name` per file with extended attributes and nothing ever removes them.
    public var maxOverlayNodes = 4096
    /// Small reads are served from blocks of this size, kept up to `readCacheSize` bytes in all.
    public var readBlockSize = 256 << 10
    public var readCacheSize = 16 << 20
    /// Directory scans kept for paging, and for how long after their last page.
    public var maxSnapshots = 16
    public var snapshotLifetime: Duration = .seconds(120)

    public init() {}
}

/// The directory tree of a device, as an NFS v3 file system: file handles, attributes, directory scans, and the write-back
/// of changed files. Everything it knows about the device comes from a `DeviceFileSystem`.
///
/// The procedures live in the extensions of this type (`NFSExport+*.swift`); the server calls `handle(procedure:arguments:)`.
public actor NFSExport {
    let fs: any DeviceFileSystem
    let rootPath: String
    let options: NFSExportOptions
    let table: InodeTable
    let pool = StagingPool()
    let instance: UInt64
    private let secret: UInt64
    /// Changes every time the server starts: a client that sees it change sends its unstable writes again.
    private(set) var writeVerifier: UInt64
    let fsid: UInt64

    var staged: [UInt64: StagedFile] = [:]
    var snapshots: [UInt64: DirSnapshot] = [:]
    var nextSnapshot: UInt64 = 1
    var readCache = ReadCache()
    var overlayBytes = 0
    var dirtyCount = 0
    var volumeUsageCache: (usage: RemoteVolumeUsage, expires: ContinuousClock.Instant)?
    var stagingFolder: URL?
    let namespaceLock = AsyncLock()
    var stopped = false
    var log: (@Sendable (String) -> Void)?

    /// Files with data that is not on the device yet (readable without a hop through the actor).
    nonisolated let pendingWrites = Mutex<Int>(0)

    public init(fileSystem: any DeviceFileSystem, rootPath: String, options: NFSExportOptions = NFSExportOptions()) {
        self.fs = fileSystem
        var normalized = rootPath
        while normalized.count > 1, normalized.hasSuffix("/") { normalized.removeLast() }
        self.rootPath = normalized.isEmpty ? "/" : normalized
        self.options = options
        self.table = InodeTable(maxNodes: options.maxInodes)
        self.instance = UInt64.random(in: 1...UInt64.max)
        self.secret = UInt64.random(in: 1...UInt64.max)
        self.writeVerifier = UInt64.random(in: 1...UInt64.max)
        self.fsid = UInt64.random(in: 1...UInt64.max) & 0x0000_ffff_ffff_ffff
        if options.exposeNeverIndex {
            let node = table.addChild(of: table.root, name: MacJunk.neverIndexName, kind: .file, isOverlay: true)
            node.isPinned = true
            node.attributes = RemoteFileAttributes(kind: .file, size: 0, modified: Date(), permissions: 0o444)
        }
    }

    /// File ids in memory now.
    var inodeCount: Int { table.count }

    func setLog(_ log: (@Sendable (String) -> Void)?) {
        self.log = log
    }

    /// Called when a server starts on this export: a new write verifier, and the export accepts requests again.
    func begin() {
        writeVerifier = UInt64.random(in: 1...UInt64.max)
        stopped = false
    }

    // MARK: Handles

    /// A handle is a magic number, the check of the instance and the id, the instance and the file id: 24 bytes that name nothing but
    /// an id of this export. A handle of another instance (a mount of an earlier server) is stale, anything else that does not add
    /// up is malformed.
    private static let magic: UInt32 = 0x444B_4844  // "DKHD"

    func handle(for node: Node) -> [UInt8] {
        var out = XDRWriter(capacity: NFSLimits.handleSize)
        out.uint32(Self.magic)
        out.uint32(check(node.id))
        out.uint64(instance)
        out.uint64(node.id)
        return out.bytes
    }

    private func check(_ id: UInt64) -> UInt32 {
        var x = (instance ^ (id &* 0x9E37_79B9_7F4A_7C15) ^ secret) &+ 0x9E37_79B9_7F4A_7C15
        x = (x ^ (x >> 30)) &* 0xBF58_476D_1CE4_E5B9
        x = (x ^ (x >> 27)) &* 0x94D0_49BB_1331_11EB
        return UInt32(truncatingIfNeeded: x ^ (x >> 31))
    }

    func resolve(_ handle: [UInt8]) throws -> Node {
        guard handle.count == NFSLimits.handleSize else { throw NFSStat.badHandle }
        var reader = XDRReader(handle)
        guard let magic = try? reader.uint32(), magic == Self.magic, let sum = try? reader.uint32(),
              let handleInstance = try? reader.uint64(), let id = try? reader.uint64()
        else { throw NFSStat.badHandle }
        guard handleInstance == instance else { throw NFSStat.stale }
        guard sum == check(id) else { throw NFSStat.badHandle }
        guard let node = table.node(id) else { throw NFSStat.stale }
        return node
    }

    /// The handle of the root, for the mount protocol; the root must be a folder on the device.
    func rootHandle() async throws -> [UInt8] {
        let attributes = try await fs.attributes(at: rootPath)
        guard let attributes else { throw NFSStat.noent }
        guard attributes.kind == .directory else { throw NFSStat.notdir }
        store(attributes, in: table.root)
        return handle(for: table.root)
    }

    // MARK: Paths

    func path(of node: Node) -> String {
        join(rootPath, table.components(of: node))
    }

    func path(of directory: Node, child name: String) -> String {
        join(rootPath, table.components(of: directory) + [name])
    }

    private func join(_ base: String, _ components: [String]) -> String {
        guard !components.isEmpty else { return base }
        return (base == "/" ? "" : base) + "/" + components.joined(separator: "/")
    }

    /// A name a client may name: not empty, no `/` or NUL, within 255 bytes.
    func validate(name: String) throws {
        guard !name.isEmpty else { throw NFSStat.inval }
        guard name.utf8.count <= NFSLimits.maxName else { throw NFSStat.nameTooLong }
        guard !name.utf8.contains(0x2F), !name.utf8.contains(0) else { throw NFSStat.inval }
    }

    /// A name a client may create or move to: also not `.` or `..`.
    func validateNew(name: String) throws {
        try validate(name: name)
        if name == "." || name == ".." { throw NFSStat.exist }
    }

    func requireWritable() throws {
        if options.readOnly { throw NFSStat.rofs }
    }

    // MARK: Attributes

    func store(_ attributes: RemoteFileAttributes, in node: Node) {
        node.attributes = attributes
        node.attributesExpiry = .now + options.attributeCacheTime
    }

    /// What the export reports for `node`: the staged file when it has pending writes, the memory of an overlay file, or what the device
    /// said not long ago (and a new question to it when that is old).
    func effective(_ node: Node) async throws -> RemoteFileAttributes {
        if let staged = staged[node.id] {
            return RemoteFileAttributes(kind: .file, size: staged.size, modified: staged.modified, permissions: staged.permissions)
        }
        if node.isOverlay { return node.attributes ?? RemoteFileAttributes(kind: node.kind, size: UInt64(node.overlayData.count), modified: Date(), permissions: 0o644) }
        if let cached = node.attributes, .now < node.attributesExpiry { return cached }
        let fresh: RemoteFileAttributes?
        do {
            fresh = try await fs.attributes(at: path(of: node))
        } catch {
            if node.id == InodeTable.rootID, let cached = node.attributes { return cached }
            throw error
        }
        if let staged = staged[node.id] {
            return RemoteFileAttributes(kind: .file, size: staged.size, modified: staged.modified, permissions: staged.permissions)
        }
        guard let fresh, fresh.kind == node.kind || node.id == InodeTable.rootID else {
            if node.id != InodeTable.rootID { drop(node) }
            throw NFSStat.stale
        }
        store(fresh, in: node)
        return fresh
    }

    func nfsAttributes(_ node: Node, _ attributes: RemoteFileAttributes) -> NFSAttr {
        var mode = UInt32(attributes.permissions & 0o7777)
        switch node.kind {
        case .directory: mode |= options.readOnly ? 0o500 : 0o700
        case .file: mode |= options.readOnly ? 0o400 : 0o600
        case .symlink, .other: break
        }
        if options.readOnly { mode &= ~0o222 }
        let type: UInt32
        switch node.kind {
        case .file: type = NFSAttr.regular
        case .directory: type = NFSAttr.directory
        case .symlink: type = NFSAttr.link
        case .other: type = NFSAttr.socket
        }
        let time = NFSTime(attributes.modified)
        // A device can say any size: the rounding must not overflow.
        let used = attributes.kind == .directory ? 4096 : (attributes.size > UInt64.max - 4095 ? UInt64.max & ~4095 : (attributes.size + 4095) / 4096 * 4096)
        return NFSAttr(
            type: type, mode: mode, nlink: node.kind == .directory ? 2 : 1, uid: options.ownerUID, gid: options.ownerGID,
            size: attributes.size, used: used, fsid: fsid, fileid: node.id, atime: time, mtime: time, ctime: time)
    }

    func nfsAttributes(_ node: Node) async throws -> NFSAttr {
        nfsAttributes(node, try await effective(node))
    }

    /// The attributes of `node` for a reply that only wants them if they are at hand.
    func postAttributes(_ node: Node?) async -> NFSAttr? {
        guard let node else { return nil }
        return try? await nfsAttributes(node)
    }

    /// What `node` looked like before a change, from memory only (a client that gets no pre-op attributes just revalidates).
    func preAttributes(_ node: Node) -> WccAttr? {
        if let staged = staged[node.id] {
            let time = NFSTime(staged.modified)
            return WccAttr(size: staged.size, mtime: time, ctime: time)
        }
        guard let attributes = node.attributes else { return nil }
        let time = NFSTime(attributes.modified)
        return WccAttr(size: node.isOverlay ? UInt64(node.overlayData.count) : attributes.size, mtime: time, ctime: time)
    }

    /// A folder whose contents changed: its modification time moves, so clients that cached it look again.
    func touchDirectory(_ directory: Node) {
        guard var attributes = directory.attributes else { return }
        attributes.modified = Date()
        directory.attributes = attributes
        if !directory.isOverlay { directory.attributesExpiry = .now + options.attributeCacheTime }
    }

    // MARK: Finding children

    /// The child of `directory` called `name`, or `nil`. Believes what is in memory for a few seconds; `fresh` asks the device
    /// unless the child only exists here.
    func child(of directory: Node, named name: String, fresh: Bool = false) async throws -> Node? {
        if let id = directory.children[name], let known = table.node(id) {
            if known.isOverlay || known.isLocalNew || known.isHeld || known.isSilly { return known }
            if !fresh, known.attributes != nil, .now < known.attributesExpiry { return known }
            let attributes = try await fs.attributes(at: path(of: known))
            guard directory.children[name] == known.id, table.nodes[known.id] === known else {
                return try await child(of: directory, named: name, fresh: fresh)
            }
            if let attributes {
                if attributes.kind == known.kind {
                    store(attributes, in: known)
                    return known
                }
                drop(known)
            } else {
                drop(known)
                markAbsent(name, in: directory)
                return nil
            }
        }
        if directory.isOverlay || MacJunk.isJunk(name) { return nil }
        if !fresh, let until = directory.absent[name], .now < until { return nil }
        let attributes = try await fs.attributes(at: path(of: directory, child: name))
        if let id = directory.children[name], let made = table.node(id) { return made }
        guard let attributes else {
            markAbsent(name, in: directory)
            return nil
        }
        let node = table.addChild(of: directory, name: name, kind: attributes.kind, isOverlay: false)
        store(attributes, in: node)
        table.evictIfNeeded()
        return node
    }

    private func markAbsent(_ name: String, in directory: Node) {
        if directory.absent.count >= 256 {
            let now = ContinuousClock.now
            directory.absent = directory.absent.filter { $0.value > now }
            if directory.absent.count >= 256 { directory.absent = [:] }
        }
        directory.absent[name] = .now + options.negativeCacheTime
    }

    /// Forgets `node` and what is below it: its handles are stale from now on.
    func drop(_ node: Node) {
        for removed in table.remove(node) {
            discardStaging(removed.id)
            overlayBytes -= removed.overlayData.count
            readCache.purge(removed.id)
        }
    }

    /// Makes room for one more in-memory file or folder (see `NFSExportOptions.maxOverlayNodes`). What goes is junk of macOS that only
    /// lives here; its handle is stale from then on. Throws `NOSPC` when nothing can go (a table of folders with children).
    func makeRoomForOverlay(keeping directory: Node) throws {
        let limit = max(16, options.maxOverlayNodes)
        let victims = table.overlayVictims(limit: limit, keeping: directory)
        for victim in victims where table.nodes[victim.id] === victim { drop(victim) }
        guard table.overlayCount < limit else { throw NFSStat.nospc }
    }

    // MARK: Reading from the device

    /// `length` bytes of the file at `path` from `offset`, from the block cache when the request is small.
    func deviceRead(_ node: Node, version: RemoteFileAttributes, offset: UInt64, length: Int) async throws -> Data {
        let path = path(of: node)
        let blockSize = options.readBlockSize
        guard length > 0 else { return Data() }
        guard length < blockSize, blockSize > 0 else { return try await fs.read(path, offset: offset, length: length) }
        var out = Data()
        var position = offset
        let end = offset + UInt64(length)
        while position < end {
            let index = position / UInt64(blockSize)
            let key = ReadCache.Key(file: node.id, block: index, size: version.size, modified: version.modified)
            let block: Data
            if let hit = readCache.value(for: key) {
                block = hit
            } else {
                block = try await fs.read(path, offset: index * UInt64(blockSize), length: blockSize)
                readCache.insert(block, for: key, limit: options.readCacheSize)
            }
            let blockStart = index * UInt64(blockSize)
            let from = Int(position - blockStart)
            guard from < block.count else { break }
            let to = min(block.count, Int(end - blockStart))
            out.append(block.subdata(in: block.startIndex + from..<block.startIndex + to))
            position = blockStart + UInt64(to)
            if block.count < blockSize { break }
        }
        return out
    }
}

/// Serializes the namespace changes (create, remove, rename...) of one export, in the order they ask.
final class AsyncLock {
    private var locked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire(isolation: isolated (any Actor)? = #isolation) async {
        if !locked {
            locked = true
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        if waiters.isEmpty {
            locked = false
        } else {
            waiters.removeFirst().resume()
        }
    }
}

/// Blocks of file data, least recently used out first. A block is named by the file's size and time, so a changed file never hits.
struct ReadCache {
    struct Key: Hashable {
        var file: UInt64
        var block: UInt64
        var size: UInt64
        var modified: Date
    }

    private var blocks: [Key: (data: Data, tick: UInt64)] = [:]
    private var bytes = 0
    private var tick: UInt64 = 0

    mutating func value(for key: Key) -> Data? {
        guard var entry = blocks[key] else { return nil }
        tick &+= 1
        entry.tick = tick
        blocks[key] = entry
        return entry.data
    }

    mutating func insert(_ data: Data, for key: Key, limit: Int) {
        tick &+= 1
        if let old = blocks[key] { bytes -= old.data.count }
        blocks[key] = (data, tick)
        bytes += data.count
        guard bytes > limit else { return }
        for (key, entry) in blocks.sorted(by: { $0.value.tick < $1.value.tick }) {
            if bytes <= limit * 3 / 4 { break }
            blocks[key] = nil
            bytes -= entry.data.count
        }
    }

    mutating func purge(_ file: UInt64) {
        for key in blocks.keys where key.file == file {
            bytes -= blocks[key]?.data.count ?? 0
            blocks[key] = nil
        }
    }
}
