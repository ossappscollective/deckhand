import DriveProvider
import Foundation

/// Answers the extension on one connection: each call is turned into a call of the service of the device the domain stands for.
/// The state is a lock-guarded table of requests that can be cancelled and of folders watched through this connection, so that a
/// connection that ends (the extension was killed) lets go of both.
nonisolated final class DriveXPCServer: NSObject, DriveServing, @unchecked Sendable {
    private let registry: DriveServiceRegistry
    // `connection` is set once, before the connection resumes. The lock guards `requests` and `watching`.
    nonisolated(unsafe) weak var connection: NSXPCConnection?
    private let lock = NSLock()
    private var requests: [String: Task<Void, Never>] = [:]
    private var watching: [String: (domain: String, identifier: String)] = [:]

    init(registry: DriveServiceRegistry) {
        self.registry = registry
    }

    // MARK: Plumbing

    /// Runs `work` on the service of `domain` and sends its result (or its error) back. A request with a `token` can be cancelled.
    private func respond<T: Sendable>(
        _ domain: String, token: String? = nil, writing: Bool = false, reply: @escaping @Sendable (T?, NSError?) -> Void,
        _ work: @escaping @Sendable (DriveProviderService) async throws -> T
    ) {
        let registry = registry
        let task = Task { [weak self] in
            do {
                let service = try await registry.service(for: domain)
                let value = try await work(service)
                reply(value, nil)
            } catch {
                reply(nil, DriveXPCErrors.make(error, writing: writing))
            }
            if let token { self?.finish(token) }
        }
        if let token {
            lock.lock()
            requests[token] = task
            lock.unlock()
        }
    }

    private func finish(_ token: String) {
        lock.lock()
        requests[token] = nil
        lock.unlock()
    }

    func connectionEnded() {
        lock.lock()
        let tasks = Array(requests.values)
        let watched = Array(watching.values)
        requests = [:]
        watching = [:]
        lock.unlock()
        for task in tasks { task.cancel() }
        let registry = registry
        Task {
            for entry in watched {
                guard let service = try? await registry.service(for: entry.domain) else { continue }
                await service.endWatching(entry.identifier)
            }
        }
    }

    private func progress(_ token: String) -> @Sendable (UInt64, UInt64) -> Void {
        { [weak self] done, total in
            (self?.connection?.remoteObjectProxy as? any DriveExtensionControl)?
                .reportProgress(token: token, completed: Int64(clamping: done), total: Int64(clamping: total))
        }
    }

    private static func version(_ version: DHVersion?) -> ProviderItemVersion? {
        version.map { ProviderItemVersion(content: $0.content, metadata: $0.metadata) }
    }

    // MARK: DriveServing

    func hello(reply: @escaping @Sendable (Int) -> Void) {
        reply(DriveXPC.protocolVersion)
    }

    func item(domain: String, identifier: String, reply: @escaping @Sendable (DHItem?, NSError?) -> Void) {
        respond(domain, reply: reply) { DHItem(try await $0.item(identifier)) }
    }

    func folderContent(domain: String, identifier: String, page: Data?, pageSize: Int, reply: @escaping @Sendable (DHPage?, NSError?) -> Void) {
        respond(domain, reply: reply) { service in
            let result = try await service.folderContent(identifier, page: page, pageSize: pageSize)
            return DHPage(items: result.items.map(DHItem.init), nextPage: result.next)
        }
    }

    func watch(domain: String, identifier: String, watcher: String, watching isWatching: Bool) {
        lock.lock()
        let known = watching[watcher] != nil
        if isWatching == known {
            lock.unlock()
            return
        }
        watching[watcher] = isWatching ? (domain, identifier) : nil
        lock.unlock()
        let registry = registry
        Task {
            guard let service = try? await registry.service(for: domain) else { return }
            if isWatching { await service.beginWatching(identifier) } else { await service.endWatching(identifier) }
        }
    }

    func materializedFolders(domain: String, identifiers: [String]) {
        let registry = registry
        Task {
            guard let service = try? await registry.service(for: domain) else { return }
            await service.setMaterialized(identifiers)
        }
    }

    func currentAnchor(domain: String, reply: @escaping @Sendable (Data?, NSError?) -> Void) {
        respond(domain, reply: reply) { await $0.currentAnchor().data }
    }

    func changes(domain: String, container: String, anchor: Data?, reply: @escaping @Sendable (DHChanges?, NSError?) -> Void) {
        respond(domain, reply: reply) { service in
            var parsed: ProviderAnchor?
            if let anchor {
                guard let value = ProviderAnchor(data: anchor) else { throw ProviderError.syncAnchorExpired }
                parsed = value
            }
            let changes = try await service.changes(in: container, since: parsed)
            return DHChanges(updated: changes.updated.map(DHItem.init), deleted: changes.deleted, anchor: changes.anchor.data,
                             moreComing: changes.moreComing)
        }
    }

    func fetchContents(domain: String, identifier: String, version: DHVersion?, strict: Bool, destination: FileHandle, token: String,
                       reply: @escaping @Sendable (DHItem?, NSError?) -> Void) {
        let report = progress(token)
        let wanted = Self.version(version)
        respond(domain, token: token, reply: reply) { service in
            let local = DriveFileTransfer.temporaryURL()
            defer { try? FileManager.default.removeItem(at: local) }
            let item = try await service.fetchContents(identifier, version: wanted, strictVersion: strict, to: local, progress: report)
            try DriveFileTransfer.copy(local, to: destination, range: nil)
            try? destination.close()
            return DHItem(item)
        }
    }

    func fetchPartialContents(domain: String, identifier: String, version: DHVersion?, strict: Bool, location: Int64, length: Int64,
                              alignment: Int64, destination: FileHandle, token: String, reply: @escaping @Sendable (DHFetchedRange?, NSError?) -> Void) {
        let report = progress(token)
        let wanted = Self.version(version)
        respond(domain, token: token, reply: reply) { service in
            let local = DriveFileTransfer.temporaryURL()
            defer { try? FileManager.default.removeItem(at: local) }
            let fetched = try await service.fetchPartialContents(
                identifier, version: wanted, strictVersion: strict, location: UInt64(max(location, 0)), length: UInt64(max(length, 0)),
                alignment: UInt64(max(alignment, 1)), to: local, progress: report)
            try DriveFileTransfer.copy(local, to: destination, range: fetched.isWholeFile ? nil : fetched.location..<(fetched.location + fetched.length))
            try? destination.close()
            return DHFetchedRange(item: DHItem(fetched.item), location: Int64(clamping: fetched.location), length: Int64(clamping: fetched.length),
                                  isWholeFile: fetched.isWholeFile)
        }
    }

    func fetchThumbnail(domain: String, identifier: String, maxPixel: Int, reply: @escaping @Sendable (Data?, NSError?) -> Void) {
        // An empty answer is "no thumbnail for this item".
        respond(domain, reply: reply) { try await $0.thumbnail(identifier, maxPixel: maxPixel) ?? Data() }
    }

    func createItem(domain: String, template: DHCreate, contents: FileHandle?, token: String, reply: @escaping @Sendable (DHItem?, NSError?) -> Void) {
        let kind = ProviderItem.Kind(rawValue: template.kind) ?? .file
        let modified = template.modified.map { Date(timeIntervalSince1970: $0.doubleValue) }
        let permissions = template.permissions.map { UInt16(truncatingIfNeeded: $0.intValue) }
        respond(domain, token: token, writing: true, reply: reply) { service in
            let local = try Self.localCopy(of: contents)
            defer { if let local { try? FileManager.default.removeItem(at: local) } }
            let request = ProviderCreateRequest(
                parentIdentifier: template.parentIdentifier, name: template.filename, kind: kind, contents: local, modified: modified,
                permissions: permissions, mayAlreadyExist: template.mayAlreadyExist)
            return DHItem(try await service.createItem(request))
        }
    }

    func modifyItem(domain: String, change: DHModify, contents: FileHandle?, token: String, reply: @escaping @Sendable (DHModifyResult?, NSError?) -> Void) {
        let wanted = Self.version(change.baseVersion)
        let modified = change.modified.map { Date(timeIntervalSince1970: $0.doubleValue) }
        respond(domain, token: token, writing: true, reply: reply) { service in
            let local = try Self.localCopy(of: contents)
            defer { if let local { try? FileManager.default.removeItem(at: local) } }
            let request = ProviderModifyRequest(
                identifier: change.identifier, baseVersion: wanted, contents: local, newName: change.newName,
                newParentIdentifier: change.newParentIdentifier, modified: modified, failOnConflict: change.failOnConflict)
            let result = try await service.modifyItem(request)
            return DHModifyResult(item: DHItem(result.item), fetchContent: result.fetchContent)
        }
    }

    /// The content the system sends, copied to a file of ours, which the device layer can upload from.
    private static func localCopy(of handle: FileHandle?) throws -> URL? {
        guard let handle else { return nil }
        let local = DriveFileTransfer.temporaryURL()
        defer { try? handle.close() }
        try DriveFileTransfer.copy(handle, to: local)
        return local
    }

    func deleteItem(domain: String, identifier: String, baseVersion: DHVersion?, recursive: Bool, reply: @escaping @Sendable (NSError?) -> Void) {
        let base = Self.version(baseVersion)
        respond(domain, writing: true, reply: { (done: Bool?, error: NSError?) in reply(error) }) { service in
            try await service.deleteItem(identifier, baseVersion: base, recursive: recursive)
            return true
        }
    }

    func cancel(token: String) {
        lock.lock()
        let task = requests[token]
        lock.unlock()
        task?.cancel()
    }
}

nonisolated extension DHItem {
    convenience init(_ item: ProviderItem) {
        self.init(
            identifier: item.identifier, parentIdentifier: item.parentIdentifier, filename: item.name, kind: item.kind.rawValue,
            size: Int64(clamping: item.size), modified: item.modified.timeIntervalSince1970, permissions: Int(item.permissions),
            contentVersion: item.version.content, metadataVersion: item.version.metadata, symlinkTarget: item.symlinkTarget,
            capabilities: item.capabilities.rawValue, isHidden: item.isHidden)
    }
}

/// Accepts the extension's connections (and only the extension's: the code signing requirement names it).
nonisolated final class DriveListenerDelegate: NSObject, NSXPCListenerDelegate, Sendable {
    private let registry: DriveServiceRegistry

    init(registry: DriveServiceRegistry) {
        self.registry = registry
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.setCodeSigningRequirement(DriveXPC.peerRequirement(for: DriveXPC.extensionBundleIdentifier))
        let server = DriveXPCServer(registry: registry)
        server.connection = connection
        connection.exportedInterface = DriveXPC.servingInterface()
        connection.exportedObject = server
        connection.remoteObjectInterface = DriveXPC.controlInterface()
        connection.invalidationHandler = { [weak server] in server?.connectionEnded() }
        connection.interruptionHandler = { [weak server] in server?.connectionEnded() }
        connection.resume()
        return true
    }
}
