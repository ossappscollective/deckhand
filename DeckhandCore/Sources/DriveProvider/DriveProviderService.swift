import DriveKit
import Foundation

/// What a Finder location of one device is served from. It knows no XPC and no File Provider: the extension asks, the host calls
/// the methods below, and the device is reached only through `DeviceFileSystem`.
///
/// What it keeps, and why:
///   * a snapshot of every folder that was listed, so Finder's stat storm and the later pages of a folder never reach the device
///     (a listing already carries the attributes of every item);
///   * a list of changes, fed by comparing a fresh listing of a watched folder with its snapshot, which the system reads with a
///     sync anchor (`changes(since:)`);
///   * the identity of items across moves (`ItemIdentity`).
/// Everything runs on the actor, but it awaits the device, so a call can be interleaved with another: a folder that is written to while
/// it is being listed is listed again (`mutations`), so that a listing that predates a write never replaces what the write patched.
public actor DriveProviderService {
    public struct Configuration: Sendable {
        /// The device path that is the root of the location.
        public var rootPath = "/storage/emulated/0"
        /// Nothing can be changed from the Mac.
        public var readOnly = false
        /// How long what a listing said about an item is good enough to answer `item(_:)` without asking the device.
        public var attributeTTL: Duration = .seconds(3)
        public var defaultPageSize = 500
        public var maximumPageSize = 5_000
        /// A file up to this size is fetched whole, even for a partial fetch.
        public var wholeFileThreshold: UInt64 = 4 << 20
        /// A partial fetch reads at least this much (rounded up to the alignment).
        public var minimumRangeLength: UInt64 = 1 << 20
        public var readChunk = 4 << 20
        /// Changes reported to the system in one call.
        public var changeBatchSize = 500
        public var maximumChangeRecords = 20_000
        public var maximumSnapshots = 4_000
        /// Folders the system holds on disk that are looked at for changes (see `setMaterialized`); the rest are not.
        public var maximumMaterializedFolders = 1_000
        /// How many of those are listed in one `pollWatched()`, the ones that went longest without.
        public var materializedPollsPerRound = 8
        /// Links resolved per listing; a folder with more links than that shows the first ones.
        public var maximumLinkLookups = 128
        public var thumbnailHeadBytes = 192 << 10
        public var thumbnailMaximumFullBytes: UInt64 = 16 << 20
        /// A picture of more pixels than this gets no thumbnail (decoding it would take gigabytes).
        public var thumbnailMaximumSourcePixels = 100_000_000

        public init(rootPath: String = "/storage/emulated/0", readOnly: Bool = false) {
            self.rootPath = rootPath
            self.readOnly = readOnly
        }
    }

    public let configuration: Configuration
    let fileSystem: any DeviceFileSystem
    var identity: ItemIdentity
    var snapshots: [String: FolderSnapshot] = [:]
    /// Bumped when this service writes in a folder, to tell a listing that raced with the write.
    var mutations: [String: Int] = [:]
    var listings: [String: Task<Void, Error>] = [:]
    var watches: [String: Int] = [:]
    /// The folders the system holds on disk, with the round of `pollWatched()` that last listed each (`0` for never).
    var materialized: [String: UInt64] = [:]
    var pollRound: UInt64 = 0
    var log: ChangeLog
    let epoch: UInt64
    let clock = ContinuousClock()
    var changeHandler: (@Sendable () -> Void)?
    let thumbnails: ThumbnailGenerator
    var links: [String: (modified: Date, target: String)] = [:]
    /// The last change the system took from the working set: what is recorded after it, the system has not seen.
    var reportedSequence: UInt64 = 0

    public init(fileSystem: any DeviceFileSystem, configuration: Configuration = Configuration()) {
        self.fileSystem = fileSystem
        self.configuration = configuration
        identity = ItemIdentity(rootPath: configuration.rootPath)
        log = ChangeLog(limit: configuration.maximumChangeRecords)
        epoch = UInt64.random(in: 1...UInt64.max)
        thumbnails = ThumbnailGenerator(configuration: .init(
            headBytes: configuration.thumbnailHeadBytes, maximumFullBytes: configuration.thumbnailMaximumFullBytes,
            maximumSourcePixels: configuration.thumbnailMaximumSourcePixels))
    }

    /// Called (from the service's own context) when changes were recorded: the host tells the system to ask for them.
    public func setChangeHandler(_ handler: (@Sendable () -> Void)?) {
        changeHandler = handler
    }

    // MARK: Device access

    /// Runs a device call and turns what it throws into a `ProviderError`.
    func device<T>(_ body: () async throws -> T) async throws -> T {
        do {
            return try await body()
        } catch {
            throw ProviderError.from(error)
        }
    }

    func path(for identifier: String) throws -> String {
        guard let path = identity.path(for: identifier) else { throw ProviderError.noSuchItem(identifier) }
        return path
    }

    // MARK: Items

    public func item(_ identifier: String) async throws -> ProviderItem {
        let path = try path(for: identifier)
        if path == identity.rootPath { return try await rootItem() }
        let parent = ProviderPath.parent(of: path)
        let name = ProviderPath.name(of: path)
        if let snapshot = snapshots[parent], let entry = snapshot.entries[name], clock.now - snapshot.fetched < configuration.attributeTTL {
            return makeItem(parent: parent, name: name, entry: entry)
        }
        guard let attributes = try await device({ try await fileSystem.attributes(at: path) }), attributes.kind != .other else {
            throw ProviderError.noSuchItem(path)
        }
        return makeItem(parent: parent, name: name, entry: FolderSnapshot.Entry(attributes: attributes, linkTarget: try await linkTarget(path, attributes)))
    }

    func rootItem() async throws -> ProviderItem {
        let path = identity.rootPath
        // A root that is a link (`/sdcard`) is followed by the device when it is listed, so it is taken for the folder it leads to.
        guard let attributes = try await device({ try await fileSystem.attributes(at: path) }),
              attributes.kind == .directory || attributes.kind == .symlink else {
            throw ProviderError.noSuchItem(path)
        }
        return ProviderItem(
            identifier: ProviderID.root, parentIdentifier: ProviderID.root, path: path, name: ProviderPath.name(of: path), kind: .folder,
            size: 0, modified: attributes.modified, permissions: attributes.permissions, version: ProviderItemVersion(attributes),
            capabilities: configuration.readOnly ? .readOnly : [.reading, .writing], symlinkTarget: nil)
    }

    func makeItem(parent: String, name: String, entry: FolderSnapshot.Entry) -> ProviderItem {
        let path = ProviderPath.child(parent, name)
        let attributes = entry.attributes
        let kind: ProviderItem.Kind
        var capabilities = ProviderCapabilities.all
        switch attributes.kind {
        case .directory: kind = .folder
        case .symlink:
            kind = .symlink
            capabilities = [.reading, .renaming, .reparenting, .deleting]
        default: kind = .file
        }
        if configuration.readOnly || attributes.permissions & 0o222 == 0 { capabilities = .readOnly }
        return ProviderItem(
            identifier: identity.identifier(for: path), parentIdentifier: identity.identifier(for: parent), path: path, name: name,
            kind: kind, size: kind == .folder ? 0 : attributes.size, modified: attributes.modified, permissions: attributes.permissions,
            version: ProviderItemVersion(attributes), capabilities: capabilities, symlinkTarget: entry.linkTarget)
    }

    func linkTarget(_ path: String, _ attributes: RemoteFileAttributes) async throws -> String? {
        guard attributes.kind == .symlink else { return nil }
        if let cached = links[path], cached.modified == attributes.modified { return cached.target }
        let target = try await device { try await fileSystem.readLink(path) }
        links[path] = (attributes.modified, target)
        return target
    }

    // MARK: Folders

    /// One page of a folder. A first page (`page` is `nil`) lists the folder on the device; later pages come from that listing, so
    /// the folder cannot change under the cursor, and the cursor is the name of the last item, so an item that is created or deleted
    /// in the meantime shifts nothing.
    public func folderContent(_ identifier: String, page: Data?, pageSize: Int? = nil) async throws -> ProviderPage {
        let folder = try path(for: identifier)
        let size = min(max(pageSize ?? configuration.defaultPageSize, 1), configuration.maximumPageSize)
        var after: String?
        if let page {
            guard let key = Self.decodeCursor(page) else { throw ProviderError.syncAnchorExpired }
            after = key
        }
        if page == nil || snapshots[folder] == nil { try await refresh(folder) }
        guard var snapshot = snapshots[folder] else { throw ProviderError.noSuchItem(folder) }
        snapshot.touched = clock.now
        let names = snapshot.sortedNames()
        snapshots[folder] = snapshot
        var start = 0
        if let after {
            var low = 0
            var high = names.count
            while low < high {
                let middle = (low + high) / 2
                if FolderSnapshot.sortKey(names[middle]) <= after { low = middle + 1 } else { high = middle }
            }
            start = low
        }
        let end = min(start + size, names.count)
        let items = names[start..<end].compactMap { name in snapshot.entries[name].map { makeItem(parent: folder, name: name, entry: $0) } }
        let next = end < names.count ? Self.encodeCursor(FolderSnapshot.sortKey(names[end - 1])) : nil
        return ProviderPage(items: items, next: next)
    }

    static func encodeCursor(_ key: String) -> Data { Data("DHP1".utf8) + Data(key.utf8) }

    static func decodeCursor(_ data: Data) -> String? {
        guard data.count >= 4, data.prefix(4) == Data("DHP1".utf8) else { return nil }
        return String(data: data.dropFirst(4), encoding: .utf8)
    }

    /// The folder is open somewhere (Finder holds an enumerator on it): it is checked for changes by `pollWatched()`.
    public func beginWatching(_ identifier: String) {
        guard let path = identity.path(for: identifier) else { return }
        watches[path, default: 0] += 1
    }

    public func endWatching(_ identifier: String) {
        guard let path = identity.path(for: identifier), let count = watches[path] else { return }
        watches[path] = count > 1 ? count - 1 : nil
    }

    public var watchedFolders: [String] { watches.keys.sorted() }

    /// Lists a folder on the device and keeps the result as its snapshot. A folder that was listed before is compared with the new
    /// listing, and what differs goes to the list of changes.
    func refresh(_ folder: String) async throws {
        if let running = listings[folder] {
            try await running.value
            return
        }
        let task = Task<Void, Error> { [self] in
            var attempts = 0
            while true {
                attempts += 1
                let generation = mutations[folder, default: 0]
                let entries = try await listOnDevice(folder)
                if mutations[folder, default: 0] != generation && attempts < 3 { continue }
                apply(entries, to: folder)
                return
            }
        }
        listings[folder] = task
        defer { listings[folder] = nil }
        try await task.value
    }

    func listOnDevice(_ folder: String) async throws -> [String: FolderSnapshot.Entry] {
        let raw = try await device { try await fileSystem.list(folder) }
        var entries: [String: FolderSnapshot.Entry] = [:]
        var linkNames: [String] = []
        for item in raw where ProviderPath.isValidName(item.name) && item.attributes.kind != .other {
            entries[item.name] = FolderSnapshot.Entry(attributes: item.attributes, linkTarget: nil)
            if item.attributes.kind == .symlink { linkNames.append(item.name) }
        }
        for (index, name) in linkNames.enumerated() {
            guard index < configuration.maximumLinkLookups, let attributes = entries[name]?.attributes,
                  let target = try? await linkTarget(ProviderPath.child(folder, name), attributes) else {
                entries[name] = nil
                continue
            }
            entries[name]?.linkTarget = target
        }
        return entries
    }

    func apply(_ entries: [String: FolderSnapshot.Entry], to folder: String) {
        let now = clock.now
        if let old = snapshots[folder] {
            let difference = old.difference(to: entries)
            var snapshot = old
            snapshot.replace(entries: entries, at: now)
            snapshots[folder] = snapshot
            record(difference, in: folder, old: old, new: entries)
        } else {
            snapshots[folder] = FolderSnapshot(entries: entries, at: now)
            evictSnapshots()
        }
    }

    /// Puts what a comparison found into the list of changes, parents before children.
    func record(_ difference: (created: [String], changed: [String], deleted: [String]), in folder: String, old: FolderSnapshot,
                new: [String: FolderSnapshot.Entry]) {
        guard !(difference.created.isEmpty && difference.changed.isEmpty && difference.deleted.isEmpty) else { return }
        let parent = identity.identifier(for: folder)
        for name in difference.deleted {
            let path = ProviderPath.child(folder, name)
            let identifier = identity.identifier(for: path)
            log.append(identifier: identifier, parent: parent, operation: .delete)
            if old.entries[name]?.attributes.kind == .directory { purge(path) }
            identity.forget(under: path)
        }
        for name in difference.changed + difference.created {
            let path = ProviderPath.child(folder, name)
            log.append(identifier: identity.identifier(for: path), parent: parent, operation: .upsert(path: path))
        }
        changeHandler?()
    }

    /// Forgets what is known about a folder that is gone, and what is below it.
    func purge(_ path: String) {
        for key in snapshots.keys where ProviderPath.replacingPrefix(key, from: path, to: "") != nil { snapshots[key] = nil }
        for key in watches.keys where ProviderPath.replacingPrefix(key, from: path, to: "") != nil { watches[key] = nil }
        for key in materialized.keys where ProviderPath.replacingPrefix(key, from: path, to: "") != nil { materialized[key] = nil }
        for key in links.keys where ProviderPath.replacingPrefix(key, from: path, to: "") != nil { links[key] = nil }
    }

    func evictSnapshots() {
        guard snapshots.count > configuration.maximumSnapshots else { return }
        let candidates = snapshots.filter { watches[$0.key] == nil && materialized[$0.key] == nil }.sorted { $0.value.touched < $1.value.touched }
        for (key, _) in candidates.prefix(snapshots.count - configuration.maximumSnapshots) { snapshots[key] = nil }
    }

    // MARK: Changes

    public func currentAnchor() -> ProviderAnchor {
        ProviderAnchor(epoch: epoch, sequence: log.last)
    }

    /// The changes since `anchor`, for the working set (`container` is `ProviderID.workingSet`, everything) or for one folder (only
    /// its direct children). Without an anchor nothing is reported: the system learns what is there by listing.
    public func changes(in container: String, since anchor: ProviderAnchor?) throws -> ProviderChanges {
        let current = currentAnchor()
        guard let anchor else { return ProviderChanges(updated: [], deleted: [], anchor: current, moreComing: false) }
        guard anchor.epoch == epoch, anchor.sequence >= log.dropped, anchor.sequence <= log.last else { throw ProviderError.syncAnchorExpired }
        let filter: String? = container == ProviderID.workingSet ? nil : container
        var latest: [String: ChangeLog.Record] = [:]
        var order: [String] = []
        var consumed = anchor.sequence
        var more = false
        for record in log.records(after: anchor.sequence) {
            if let filter, record.parent != filter {
                consumed = record.sequence
                continue
            }
            if latest[record.identifier] == nil {
                if order.count >= configuration.changeBatchSize {
                    more = true
                    break
                }
                order.append(record.identifier)
            }
            latest[record.identifier] = record
            consumed = record.sequence
        }
        var updated: [ProviderItem] = []
        var deleted: [String] = []
        for identifier in order {
            guard let record = latest[identifier] else { continue }
            switch record.operation {
            case .delete: deleted.append(identifier)
            case .upsert:
                // the item may have been renamed or moved since the change was recorded: it is where its identifier leads now
                guard let path = identity.path(for: identifier) else {
                    deleted.append(identifier)
                    continue
                }
                let parent = ProviderPath.parent(of: path)
                let name = ProviderPath.name(of: path)
                if let entry = snapshots[parent]?.entries[name] {
                    updated.append(makeItem(parent: parent, name: name, entry: entry))
                } else {
                    deleted.append(identifier)
                }
            }
        }
        updated.sort { ProviderPath.depth($0.path) < ProviderPath.depth($1.path) }
        if container == ProviderID.workingSet { reportedSequence = max(reportedSequence, consumed) }
        return ProviderChanges(updated: updated, deleted: deleted, anchor: ProviderAnchor(epoch: epoch, sequence: consumed), moreComing: more)
    }

    /// Compares a fresh listing of the folder at `path` (or, when `path` is a file or is gone, of the folder it is in) with what was
    /// known, and records the differences. A folder that was never listed has nothing to compare with and is left alone: the system
    /// does not know what is in it either. Returns whether something changed.
    @discardableResult
    public func pollNow(path: String) async -> Bool {
        let normal = ProviderPath.normalize(path)
        guard ProviderPath.contains(identity.rootPath, normal) else { return false }
        let before = log.last
        if snapshots[normal] != nil {
            do {
                try await refresh(normal)
            } catch ProviderError.noSuchItem, ProviderError.notAFolder {
                if normal != identity.rootPath { _ = await pollNow(path: ProviderPath.parent(of: normal)) }
            } catch {}
        } else if normal != identity.rootPath, snapshots[ProviderPath.parent(of: normal)] != nil {
            try? await refresh(ProviderPath.parent(of: normal))
        }
        return log.last != before
    }

    /// Checks every watched folder, and some of the folders the system holds on disk. A folder that cannot be listed any more (deleted,
    /// device gone) is skipped.
    public func pollWatched() async {
        for folder in watches.keys.sorted() where snapshots[folder] != nil { await poll(folder) }
        await pollMaterialized()
    }

    /// The folders the system holds on disk are the ones it does not list again when they are opened, so a change on the device reaches
    /// it only through the changes of the working set. `identifiers` is the whole set of those folders (the extension says it each time
    /// the system changes it); what is not in it any more is not looked at.
    public func setMaterialized(_ identifiers: [String]) {
        var folders: [String: UInt64] = [:]
        for identifier in identifiers {
            guard folders.count < configuration.maximumMaterializedFolders, let path = identity.path(for: identifier) else { continue }
            folders[path] = materialized[path] ?? 0
        }
        materialized = folders
    }

    public var materializedFolders: [String] { materialized.keys.sorted() }

    /// Lists the materialized folders that nobody has open and that went longest without being listed, a few at a time: a device
    /// answers a listing in milliseconds, but a hundred folders every five seconds would keep it busy. A folder that was never listed
    /// gets its first listing as the base the next ones are compared with.
    func pollMaterialized() async {
        pollRound += 1
        let due = materialized.filter { watches[$0.key] == nil }.sorted { ($0.value, $0.key) < ($1.value, $1.key) }
            .prefix(configuration.materializedPollsPerRound)
        for (folder, _) in due where materialized[folder] != nil {
            materialized[folder] = pollRound
            await poll(folder)
        }
    }

    private func poll(_ folder: String) async {
        do {
            try await refresh(folder)
        } catch ProviderError.noSuchItem, ProviderError.notAFolder {
            // The folder itself is gone: its parent reports that.
            materialized[folder] = nil
            if folder != identity.rootPath { _ = await pollNow(path: ProviderPath.parent(of: folder)) }
        } catch {}
    }

    /// Marks that this service writes in `folder`, so a listing that is in flight is not trusted.
    func noteWrite(in folder: String) {
        mutations[folder, default: 0] += 1
    }

    func patch(folder: String, name: String, attributes: RemoteFileAttributes?, linkTarget: String? = nil) {
        guard var snapshot = snapshots[folder] else { return }
        snapshot.set(name, attributes.map { FolderSnapshot.Entry(attributes: $0, linkTarget: linkTarget) })
        snapshots[folder] = snapshot
    }
}
