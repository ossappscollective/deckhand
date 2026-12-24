import Foundation

/// Puts memory in front of any `DeviceFileSystem`, so a mount that asks the same things over and over (Finder stats every
/// item of a folder again and again, a video player reads in small pieces) costs the device a few round trips instead of
/// thousands:
///
/// - the attributes of an item, and the fact that a name does not exist, are believed for `itemTTL`;
/// - a listing carries the attributes of every entry, so one `list` answers the stat of each child that follows, and a name
///   missing from a fresh listing is missing, without asking;
/// - a listing that is due is checked by looking at the folder itself: unchanged, it is believed on;
/// - identical requests that arrive while one is running share it;
/// - file content is read in aligned chunks, kept under a byte budget (least recently used out), keyed by path, size and
///   modification time so a file that changed is never served from an older copy; a reader that goes forward gets the
///   next chunk fetched ahead;
/// - every change made through this object forgets what it touched, and the folder around it.
///
/// A change made on the device by someone else is seen after the TTLs; `invalidate` and `refresh` are for callers that know sooner.
/// Waiting for a shared request is not cancelled with the task that waits: the request itself runs to its end.
public actor CachedDeviceFileSystem: DeviceFileSystem {
    private struct Item {
        var attributes: RemoteFileAttributes?
        var expires: TimeInterval
    }

    private struct Listing {
        var entries: [RemoteEntry]
        var names: Set<String>
        /// The names in lower case: the device's storage does not tell `IMG.JPG` from `img.jpg`, so a name that is missing here
        /// but whose lower case is not may still be an item of the folder.
        var lowered: Set<String>
        /// The folder was not modified in the two seconds before it was listed, so a later change is a change of its modification time.
        var settled: Bool
        var fetched: TimeInterval
        var expires: TimeInterval
        /// What the folder itself looked like when it was listed, to tell later whether it changed.
        var directory: RemoteFileAttributes?
    }

    private struct Flight<Value: Sendable> {
        var epoch: UInt64
        var task: Task<Value, Error>
    }

    private struct SequentialRead {
        var end: UInt64
        var run: Int
    }

    private let base: any DeviceFileSystem
    private let configuration: CacheConfiguration
    private var items: [String: Item] = [:]
    private var listings: [String: Listing] = [:]
    private var links: [String: (target: String, expires: TimeInterval)] = [:]
    private var usages: [String: (usage: RemoteVolumeUsage, expires: TimeInterval)] = [:]
    private var chunks: ChunkStore
    private var attributeFlights: [String: Flight<RemoteFileAttributes?>] = [:]
    private var listFlights: [String: Flight<[RemoteEntry]>] = [:]
    private var chunkFlights: [ChunkKey: Flight<Data>] = [:]
    private var sequential: [String: SequentialRead] = [:]
    /// Counts every change made through this object. A request that started before a change does not store its answer.
    private var epoch: UInt64 = 0

    public init(_ base: any DeviceFileSystem, configuration: CacheConfiguration = CacheConfiguration()) {
        self.base = base
        self.configuration = configuration
        chunks = ChunkStore(budget: configuration.chunkBudget)
    }

    private func now() -> TimeInterval { configuration.clock() }

    // MARK: paths

    /// No trailing slash (except the root itself).
    private static func canonical(_ path: String) -> String {
        var text = path
        while text.count > 1, text.hasSuffix("/") { text.removeLast() }
        return text
    }

    private static func split(_ path: String) -> (parent: String, name: String)? {
        guard path != "/", let slash = path.lastIndex(of: "/") else { return nil }
        let parent = slash == path.startIndex ? "/" : String(path[..<slash])
        return (parent, String(path[path.index(after: slash)...]))
    }

    private static func join(_ directory: String, _ name: String) -> String { directory == "/" ? "/" + name : directory + "/" + name }

    // MARK: attributes

    public func attributes(at path: String) async throws -> RemoteFileAttributes? {
        let path = Self.canonical(path)
        let time = now()
        if let item = items[path], item.expires > time { return item.attributes }
        if let (parent, name) = Self.split(path), let listing = listings[parent] {
            let lowered = name.lowercased()
            // a name that differs from a listed one only in case is the same item on the device: it is the device that tells
            let twin = !listing.names.contains(name) && listing.lowered.contains(lowered)
            if !twin {
                // a fresh listing is the authority on which names exist
                if listing.expires > time, !listing.names.contains(name) {
                    items[path] = Item(attributes: nil, expires: time + configuration.itemTTL)
                    return nil
                }
                // the siblings are asked about too, so one listing is cheaper than one stat each
                if listing.entries.count <= configuration.siblingRefreshLimit, let entries = try? await list(parent) {
                    if let found = entries.first(where: { $0.name == name }) { return found.attributes }
                    if !entries.contains(where: { $0.name.lowercased() == lowered }) { return nil }
                }
            }
        }
        return try await fetchAttributes(path)
    }

    /// Waits for a shared request. A waiter whose task is cancelled stops waiting at once and throws `CancellationError`; the
    /// request itself runs on, for the others waiting and for the cache (it ends within the client's read timeout).
    private static func wait<Value: Sendable>(for task: Task<Value, Error>) async throws -> Value {
        let waiter = Waiter<Value>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Value, Error>) in
                waiter.install(continuation)
                Task { waiter.finish(await task.result) }
            }
        } onCancel: {
            waiter.finish(.failure(CancellationError()))
        }
    }

    /// One shared stat of the device, remembered.
    private func fetchAttributes(_ path: String) async throws -> RemoteFileAttributes? {
        if let flight = attributeFlights[path] { return try await Self.wait(for: flight.task) }
        let started = epoch
        let task = Task { [self] () throws -> RemoteFileAttributes? in
            do {
                let found = try await base.attributes(at: path)
                finishAttributes(path, found, started: started)
                return found
            } catch {
                endAttributeFlight(path, started: started)
                throw error
            }
        }
        attributeFlights[path] = Flight(epoch: started, task: task)
        return try await Self.wait(for: task)
    }

    private func finishAttributes(_ path: String, _ found: RemoteFileAttributes?, started: UInt64) {
        endAttributeFlight(path, started: started)
        guard epoch == started else { return }
        store(path, found, expires: now() + configuration.itemTTL)
    }

    private func endAttributeFlight(_ path: String, started: UInt64) {
        if attributeFlights[path]?.epoch == started { attributeFlights[path] = nil }
    }

    private func store(_ path: String, _ attributes: RemoteFileAttributes?, expires: TimeInterval) {
        items[path] = Item(attributes: attributes, expires: expires)
        if items.count > configuration.maxItems { trimItems() }
    }

    private func trimItems() {
        let time = now()
        items = items.filter { $0.value.expires > time }
        if items.count > configuration.maxItems { items.removeAll() }
    }

    // MARK: listings

    public func list(_ path: String) async throws -> [RemoteEntry] {
        let path = Self.canonical(path)
        let time = now()
        if let listing = listings[path] {
            if listing.expires > time { return listing.entries }
            if try await stillUnchanged(path, listing) { return listings[path]?.entries ?? listing.entries }
        }
        return try await fetchList(path)
    }

    /// A due listing is renewed when the folder is as it was (same kind, size and modification time) and the listing is not
    /// older than `directoryMaxAge`. A folder's time moves when names come or go, so a changed entry attribute is what this
    /// cannot see: that is what the age limit is for.
    private func stillUnchanged(_ path: String, _ listing: Listing) async throws -> Bool {
        guard let before = listing.directory, listing.settled, now() - listing.fetched < configuration.directoryMaxAge else { return false }
        let started = epoch
        guard let current = try await fetchAttributes(path), current.kind == .directory || current.kind == .symlink,
              current.modified == before.modified, current.size == before.size, epoch == started,
              var kept = listings[path], kept.fetched == listing.fetched else {
            return false
        }
        let time = now()
        kept.expires = time + configuration.directoryTTL
        listings[path] = kept
        for entry in kept.entries { store(Self.join(path, entry.name), entry.attributes, expires: time + configuration.itemTTL) }
        return true
    }

    private func fetchList(_ path: String) async throws -> [RemoteEntry] {
        if let flight = listFlights[path] { return try await Self.wait(for: flight.task) }
        let started = epoch
        let task = Task { [self] () throws -> [RemoteEntry] in
            do {
                let entries = try await base.list(path)
                finishList(path, entries, started: started)
                return entries
            } catch {
                endListFlight(path, started: started)
                throw error
            }
        }
        listFlights[path] = Flight(epoch: started, task: task)
        return try await Self.wait(for: task)
    }

    private func finishList(_ path: String, _ entries: [RemoteEntry], started: UInt64) {
        endListFlight(path, started: started)
        guard epoch == started else { return }
        let time = now()
        if let old = listings[path] {
            let names = Set(entries.map(\.name))
            for gone in old.names.subtracting(names) { items[Self.join(path, gone)] = nil }
        }
        let known = items[path].flatMap { $0.expires > time ? $0.attributes : nil }
        // the folder's time has whole seconds: a change in the second of the listing leaves it as it was
        let settled = known.map { configuration.wallClock().timeIntervalSince($0.modified) >= 2 } ?? false
        listings[path] = Listing(entries: entries, names: Set(entries.map(\.name)), lowered: Set(entries.map { $0.name.lowercased() }),
                                 settled: settled, fetched: time, expires: time + configuration.directoryTTL, directory: known)
        for entry in entries { store(Self.join(path, entry.name), entry.attributes, expires: time + configuration.itemTTL) }
        trimListings(keeping: path)
    }

    /// The listings hold their entries once more than the items do, and an expired one is kept to be renewed: when all of them
    /// hold more than `maxItems` entries, the expired ones go, and then every one but the newest.
    private func trimListings(keeping path: String) {
        guard listings.count > 32, listings.values.reduce(0, { $0 + $1.entries.count }) > configuration.maxItems else { return }
        let time = now()
        listings = listings.filter { $0.key == path || $0.value.expires > time }
        if listings.values.reduce(0, { $0 + $1.entries.count }) > configuration.maxItems {
            listings = listings.filter { $0.key == path }
        }
    }

    private func endListFlight(_ path: String, started: UInt64) {
        if listFlights[path]?.epoch == started { listFlights[path] = nil }
    }

    /// Lists a folder on the device now, whatever is remembered, and says whether it differs from what was remembered
    /// (`true` too when nothing was). For callers that watch a folder for changes.
    @discardableResult
    public func refresh(_ path: String) async throws -> Bool {
        let path = Self.canonical(path)
        let before = listings[path]?.entries
        listings[path] = nil
        items[path] = nil
        // a request that is running started before the caller knew what it wants to see: it neither answers nor stores
        epoch &+= 1
        listFlights[path] = nil
        attributeFlights[path] = nil
        let entries = try await fetchList(path)
        guard let before else { return true }
        return Set(before.map(\.name)) != Set(entries.map(\.name)) || before.sorted { $0.name < $1.name } != entries.sorted { $0.name < $1.name }
    }

    // MARK: reading

    public func readLink(_ path: String) async throws -> String {
        let path = Self.canonical(path)
        if let known = links[path], known.expires > now() { return known.target }
        let started = epoch
        let target = try await base.readLink(path)
        if epoch == started {
            if links.count >= configuration.maxItems { links.removeAll() }
            links[path] = (target, now() + configuration.itemTTL)
        }
        return target
    }

    public func volumeUsage(of path: String) async throws -> RemoteVolumeUsage {
        if let known = usages[path], known.expires > now() { return known.usage }
        let started = epoch
        let usage = try await base.volumeUsage(of: path)
        if epoch == started {
            if usages.count >= 1024 { usages.removeAll() }
            usages[path] = (usage, now() + configuration.usageTTL)
        }
        return usage
    }

    public func read(_ path: String, offset: UInt64, length: Int) async throws -> Data {
        guard length > 0 else { return Data() }
        let path = Self.canonical(path)
        guard let attributes = try await self.attributes(at: path) else { throw DeviceFileSystemError.notFound(path) }
        if attributes.kind == .directory { throw DeviceFileSystemError.isADirectory(path) }
        // a link's size is its own, not its target's: the cache cannot cut chunks from it
        guard attributes.kind == .file else { return try await base.read(path, offset: offset, length: length) }
        guard offset < attributes.size else { return Data() }
        let end = min(attributes.size, offset + UInt64(length))
        if end - offset > UInt64(configuration.chunkBudget / 2) {
            return try await base.read(path, offset: offset, length: Int(end - offset))
        }
        let size = UInt64(configuration.chunkSize)
        let first = Int(offset / size)
        let last = Int((end - 1) / size)

        // everything that is missing starts at once; the answers are then taken in order
        var pieces: [(index: Int, cached: Data?, flight: Task<Data, Error>?)] = []
        for index in first...last {
            let key = ChunkKey(path: path, index: index, attributes: attributes)
            if let data = chunks.get(key) {
                pieces.append((index, data, nil))
            } else {
                pieces.append((index, nil, chunkFlight(key, attributes)))
            }
        }
        noteRead(path, offset: offset, end: end, lastChunk: last, attributes: attributes)

        var result = Data()
        result.reserveCapacity(Int(end - offset))
        for piece in pieces {
            let data: Data
            if let cached = piece.cached { data = cached } else { data = try await Self.wait(for: piece.flight!) }
            let chunkStart = UInt64(piece.index) * size
            let from = Int(max(offset, chunkStart) - chunkStart)
            let to = Int(min(end, chunkStart + UInt64(data.count)) - chunkStart)
            guard from < to else { break }
            result.append(data.subdata(in: data.startIndex.advanced(by: from)..<data.startIndex.advanced(by: to)))
            // a short chunk is the end of what the device has: the file shrank
            if UInt64(data.count) < min(size, attributes.size - chunkStart) { items[path] = nil; break }
        }
        return result
    }

    /// The task that reads one chunk, shared by everyone who wants it.
    private func chunkFlight(_ key: ChunkKey, _ attributes: RemoteFileAttributes) -> Task<Data, Error> {
        if let flight = chunkFlights[key] { return flight.task }
        let started = epoch
        let size = UInt64(configuration.chunkSize)
        let start = UInt64(key.index) * size
        let wanted = Int(min(size, attributes.size - start))
        let task = Task { [self] () throws -> Data in
            do {
                let data = try await base.read(key.path, offset: start, length: wanted)
                finishChunk(key, data, wanted: wanted, started: started)
                return data
            } catch {
                endChunkFlight(key, started: started)
                throw error
            }
        }
        chunkFlights[key] = Flight(epoch: started, task: task)
        return task
    }

    private func finishChunk(_ key: ChunkKey, _ data: Data, wanted: Int, started: UInt64) {
        endChunkFlight(key, started: started)
        guard epoch == started, data.count == wanted else { return }
        chunks.insert(key, data)
    }

    private func endChunkFlight(_ key: ChunkKey, started: UInt64) {
        if chunkFlights[key]?.epoch == started { chunkFlights[key] = nil }
    }

    /// Remembers where a reader got to; a second read that starts where the first ended is a sequential reader, and the
    /// chunks after the one it is in are fetched before it asks.
    private func noteRead(_ path: String, offset: UInt64, end: UInt64, lastChunk: Int, attributes: RemoteFileAttributes) {
        let previous = sequential[path]
        let run = previous.map { $0.end == offset ? $0.run + 1 : 0 } ?? 0
        if sequential.count > 256 { sequential.removeAll() }
        sequential[path] = SequentialRead(end: end, run: run)
        guard run >= 1, configuration.readAheadChunks > 0 else { return }
        let size = UInt64(configuration.chunkSize)
        for ahead in 1...configuration.readAheadChunks {
            let index = lastChunk + ahead
            guard UInt64(index) * size < attributes.size else { break }
            let key = ChunkKey(path: path, index: index, attributes: attributes)
            if chunks.contains(key) || chunkFlights[key] != nil { continue }
            _ = chunkFlight(key, attributes)
        }
    }

    // MARK: whole files

    public func download(_ path: String, to destination: URL) async throws {
        try await base.download(Self.canonical(path), to: destination)
    }

    // MARK: changes

    public func upload(from source: URL, to path: String, permissions: UInt16, modified: Date?) async throws {
        let path = Self.canonical(path)
        willChange()
        defer { didChange(path) }
        try await base.upload(from: source, to: path, permissions: permissions, modified: modified)
    }

    public func makeDirectory(_ path: String) async throws {
        let path = Self.canonical(path)
        willChange()
        defer { didChange(path) }
        try await base.makeDirectory(path)
    }

    public func remove(_ path: String) async throws {
        let path = Self.canonical(path)
        willChange()
        defer { didChange(path) }
        try await base.remove(path)
    }

    public func move(_ path: String, to destination: String) async throws {
        let path = Self.canonical(path)
        let destination = Self.canonical(destination)
        willChange()
        defer { didChange(path, destination) }
        try await base.move(path, to: destination)
    }

    public func setModified(_ path: String, to date: Date) async throws {
        let path = Self.canonical(path)
        willChange()
        defer { didChange(path) }
        try await base.setModified(path, to: date)
    }

    public func setPermissions(_ path: String, to permissions: UInt16) async throws {
        let path = Self.canonical(path)
        willChange()
        defer { didChange(path) }
        try await base.setPermissions(path, to: permissions)
    }

    /// Before a change goes to the device: what is being fetched now may be about the old state, and must not be stored.
    private func willChange() {
        epoch &+= 1
        attributeFlights.removeAll()
        listFlights.removeAll()
        chunkFlights.removeAll()
    }

    /// After a change (also a failed one, which may have gone half way): forget the item, what is below it, and the folder it is in.
    private func didChange(_ paths: String...) {
        epoch &+= 1
        attributeFlights.removeAll()
        listFlights.removeAll()
        chunkFlights.removeAll()
        usages.removeAll()
        for path in paths { forget(path, subtree: true, parent: true) }
    }

    /// Forgets everything known about a path, and about what is below it.
    public func invalidate(_ path: String) {
        epoch &+= 1
        attributeFlights.removeAll()
        listFlights.removeAll()
        chunkFlights.removeAll()
        forget(Self.canonical(path), subtree: true, parent: true)
    }

    /// Forgets everything.
    public func invalidateAll() {
        epoch &+= 1
        attributeFlights.removeAll()
        listFlights.removeAll()
        chunkFlights.removeAll()
        items.removeAll()
        listings.removeAll()
        links.removeAll()
        usages.removeAll()
        sequential.removeAll()
        chunks.removeAll()
    }

    private func forget(_ path: String, subtree: Bool, parent: Bool) {
        let wasFolder = listings[path] != nil || items[path]?.attributes?.kind == .directory
        items[path] = nil
        listings[path] = nil
        links[path] = nil
        sequential[path] = nil
        chunks.removeAll { $0.path == path }
        // below a folder, or when it is not known what the path was (and the memory is small enough to look through)
        if subtree, wasFolder || items.count < 5000 {
            let prefix = path == "/" ? "/" : path + "/"
            items = items.filter { !$0.key.hasPrefix(prefix) }
            listings = listings.filter { !$0.key.hasPrefix(prefix) }
            links = links.filter { !$0.key.hasPrefix(prefix) }
            chunks.removeAll { $0.path.hasPrefix(prefix) }
        }
        if parent, let (folder, _) = Self.split(path) {
            listings[folder] = nil
            items[folder] = nil
        }
    }

    // MARK: introspection

    /// Waits until the requests running in the background (read-ahead, shared fetches) have finished: for tests, and for a mount that is going away.
    public func settle() async {
        while true {
            let attribute = attributeFlights.values.map(\.task)
            let list = listFlights.values.map(\.task)
            let chunk = chunkFlights.values.map(\.task)
            if attribute.isEmpty && list.isEmpty && chunk.isEmpty { return }
            for task in attribute { _ = try? await task.value }
            for task in list { _ = try? await task.value }
            for task in chunk { _ = try? await task.value }
        }
    }

    /// The bytes of file content held now.
    public var cachedByteCount: Int { chunks.byteCount }

    /// The chunks held now.
    public var cachedChunkCount: Int { chunks.count }
}

/// Hands one answer to one waiter, whichever of the two comes first: the request ending, or the waiter being cancelled.
///
/// `@unchecked Sendable`: every field is touched under `lock`, and the continuation is resumed after it is released.
private final class Waiter<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Error>?
    private var outcome: Result<Value, Error>?

    func install(_ continuation: CheckedContinuation<Value, Error>) {
        lock.lock()
        if let outcome {
            lock.unlock()
            continuation.resume(with: outcome)
        } else {
            self.continuation = continuation
            lock.unlock()
        }
    }

    func finish(_ result: Result<Value, Error>) {
        lock.lock()
        guard outcome == nil else {
            lock.unlock()
            return
        }
        outcome = result
        let waiting = continuation
        continuation = nil
        lock.unlock()
        waiting?.resume(with: result)
    }
}
