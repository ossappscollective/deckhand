import FileProvider
import Foundation
import notify
import os

/// The extension's way to the app: one connection per process, shared by the extension instance of every domain.
///
/// The system starts the extension; the app cannot be started by it. Deckhand hands the endpoint of its listener to the extension when
/// it adds a domain (`ControlService`), and again when the extension asks for it. Until it has one, a request waits a moment for it,
/// then fails as unreachable: the system shows the location as unavailable and asks again when the endpoint arrives (`endpointArrived`).
final class AppLink: @unchecked Sendable {
    // The lock guards `endpoint`, `connection`, `waiters`, `domains`, `progress` and `materialized`; nothing else is shared.
    static let shared = AppLink()

    private let lock = NSLock()
    private var endpoint: NSXPCListenerEndpoint?
    private var connection: NSXPCConnection?
    private var waiters: [UUID: CheckedContinuation<NSXPCConnection, Error>] = [:]
    private var domains: [String: NSFileProviderDomain] = [:]
    private var progress: [String: Progress] = [:]
    private var materialized: [String: [String]] = [:]
    private var lastPoke = Date.distantPast
    private let log = Logger(subsystem: DriveXPC.extensionBundleIdentifier, category: "link")

    // MARK: Domains

    func register(_ domain: NSFileProviderDomain) {
        lock.lock()
        domains[domain.identifier.rawValue] = domain
        lock.unlock()
    }

    func unregister(_ domain: NSFileProviderDomain) {
        lock.lock()
        domains[domain.identifier.rawValue] = nil
        materialized[domain.identifier.rawValue] = nil
        lock.unlock()
    }

    // MARK: Connection

    /// Deckhand gave a new endpoint (it was restarted, or the extension was). Connections that waited can go on, and the system is
    /// told that the locations are reachable again.
    func endpointArrived(_ endpoint: NSXPCListenerEndpoint) {
        let fresh = NSXPCConnection(listenerEndpoint: endpoint)
        fresh.remoteObjectInterface = DriveXPC.servingInterface()
        fresh.exportedInterface = DriveXPC.controlInterface()
        fresh.exportedObject = ExtensionControlHandler()
        fresh.setCodeSigningRequirement(DriveXPC.peerRequirement(for: DriveXPC.appBundleIdentifier))
        fresh.invalidationHandler = { [weak self, weak fresh] in
            guard let self, let fresh else { return }
            self.connectionEnded(fresh)
        }
        fresh.interruptionHandler = { [weak self, weak fresh] in
            guard let self, let fresh else { return }
            self.connectionEnded(fresh)
        }
        fresh.resume()
        // An app that speaks another version of the protocol (this extension outlived an update, or the other way round) is not used:
        // its replies could not be read, and the system is told the location is not reachable.
        let freshID = ObjectIdentifier(fresh)
        (fresh.remoteObjectProxyWithErrorHandler { _ in } as? any DriveServing)?.hello { [weak self] version in
            guard version != DriveXPC.protocolVersion else { return }
            self?.reject(connection: freshID, protocolVersion: version)
        }
        lock.lock()
        let old = connection
        self.endpoint = endpoint
        connection = fresh
        let ready = waiters
        waiters = [:]
        let known = Array(domains.values)
        let sets = materialized
        lock.unlock()
        old?.invalidate()
        // The app may be a new run, which knows nothing of what the system holds.
        for (domain, identifiers) in sets {
            (fresh.remoteObjectProxy as? any DriveServing)?.materializedFolders(domain: domain, identifiers: identifiers)
        }
        for continuation in ready.values { continuation.resume(returning: fresh) }
        log.info("connected to Deckhand, \(known.count) domains")
        for domain in known {
            guard let manager = NSFileProviderManager(for: domain) else { continue }
            manager.signalErrorResolved(NSFileProviderError(.serverUnreachable)) { _ in }
            manager.signalEnumerator(for: .workingSet) { _ in }
        }
    }

    private func reject(connection id: ObjectIdentifier, protocolVersion: Int) {
        lock.lock()
        let rejected = connection.flatMap { ObjectIdentifier($0) == id ? $0 : nil }
        lock.unlock()
        log.error("Deckhand speaks protocol \(protocolVersion), this extension \(DriveXPC.protocolVersion)")
        rejected?.invalidate()
    }

    private func connectionEnded(_ ended: NSXPCConnection) {
        lock.lock()
        if connection === ended {
            connection = nil
            endpoint = nil
        }
        lock.unlock()
        log.info("the connection to Deckhand ended")
    }

    /// Asks Deckhand (Darwin notification) to hand out its endpoint again. At most once in two seconds.
    private func pokeApp() {
        lock.lock()
        let now = Date()
        let skip = now.timeIntervalSince(lastPoke) < 2
        if !skip { lastPoke = now }
        lock.unlock()
        if !skip { notify_post(DriveXPC.endpointWantedNotification) }
    }

    private func existingConnection() -> NSXPCConnection? {
        lock.lock()
        defer { lock.unlock() }
        return connection
    }

    /// Queues a waiter, or hands back the connection if one arrived in the meantime.
    private func enqueue(_ id: UUID, _ continuation: CheckedContinuation<NSXPCConnection, Error>) -> NSXPCConnection? {
        lock.lock()
        defer { lock.unlock() }
        if let connection { return connection }
        waiters[id] = continuation
        return nil
    }

    private func dequeue(_ id: UUID) -> CheckedContinuation<NSXPCConnection, Error>? {
        lock.lock()
        defer { lock.unlock() }
        return waiters.removeValue(forKey: id)
    }

    private func currentConnection(wait: TimeInterval) async throws -> NSXPCConnection {
        if let connection = existingConnection() { return connection }
        pokeApp()
        let id = UUID()
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<NSXPCConnection, Error>) in
            if let connection = enqueue(id, continuation) {
                continuation.resume(returning: connection)
                return
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + wait) { [weak self] in
                self?.dequeue(id)?.resume(throwing: ProviderErrors.unreachable)
            }
        }
    }

    // MARK: Requests

    /// Runs one call of `DriveServing` and returns what it replies with. A connection that fails mid-call fails the call as unreachable.
    func request<T: Sendable>(
        _ call: @escaping @Sendable (any DriveServing, @escaping @Sendable (T?, NSError?) -> Void) -> Void
    ) async throws -> T {
        let connection = try await currentConnection(wait: 2)
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
            let once = Once(continuation)
            guard let remote = connection.remoteObjectProxyWithErrorHandler({ once.fail(ProviderErrors.map($0)) }) as? any DriveServing else {
                once.fail(ProviderErrors.unreachable)
                return
            }
            call(remote) { value, error in
                if let error {
                    once.fail(ProviderErrors.map(error))
                } else if let value {
                    once.succeed(value)
                } else {
                    once.fail(ProviderErrors.unreachable)
                }
            }
        }
    }

    /// Runs a call whose reply is only an error, or none.
    func requestVoid(_ call: @escaping @Sendable (any DriveServing, @escaping @Sendable (NSError?) -> Void) -> Void) async throws {
        let connection = try await currentConnection(wait: 2)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let once = Once(continuation)
            guard let remote = connection.remoteObjectProxyWithErrorHandler({ once.fail(ProviderErrors.map($0)) }) as? any DriveServing else {
                once.fail(ProviderErrors.unreachable)
                return
            }
            call(remote) { error in
                if let error { once.fail(ProviderErrors.map(error)) } else { once.succeed(()) }
            }
        }
    }

    /// Tells the app to stop a request whose progress was cancelled. Best effort.
    func cancel(token: String) {
        lock.lock()
        let connection = connection
        lock.unlock()
        (connection?.remoteObjectProxy as? any DriveServing)?.cancel(token: token)
    }

    /// Tells the app that a folder is open (or not any more). Saying it again is harmless. Without a connection it is dropped; the
    /// enumerator says it again with each request it makes.
    func watch(domain: String, identifier: String, watcher: String, watching: Bool) {
        lock.lock()
        let connection = connection
        lock.unlock()
        (connection?.remoteObjectProxy as? any DriveServing)?.watch(domain: domain, identifier: identifier, watcher: watcher, watching: watching)
    }

    /// Tells the app which folders the system holds on disk. Kept, and said again to an app that connects later.
    func setMaterialized(domain: String, identifiers: [String]) {
        lock.lock()
        materialized[domain] = identifiers
        let connection = connection
        lock.unlock()
        (connection?.remoteObjectProxy as? any DriveServing)?.materializedFolders(domain: domain, identifiers: identifiers)
    }

    // MARK: Progress

    func track(_ progress: Progress, token: String) {
        lock.lock()
        self.progress[token] = progress
        lock.unlock()
    }

    func untrack(token: String) {
        lock.lock()
        progress[token] = nil
        lock.unlock()
    }

    func reportProgress(token: String, completed: Int64, total: Int64) {
        lock.lock()
        let progress = progress[token]
        lock.unlock()
        guard let progress, total > 0 else { return }
        progress.totalUnitCount = total
        progress.completedUnitCount = completed
    }
}

/// Resumes a continuation once, whichever of the reply and the connection error comes first (or both).
final class Once<T: Sendable>: @unchecked Sendable {
    // The lock guards `continuation`, which is taken by the first caller.
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?

    init(_ continuation: CheckedContinuation<T, Error>) {
        self.continuation = continuation
    }

    private func take() -> CheckedContinuation<T, Error>? {
        lock.lock()
        defer { lock.unlock() }
        let taken = continuation
        continuation = nil
        return taken
    }

    func succeed(_ value: T) { take()?.resume(returning: value) }
    func fail(_ error: Error) { take()?.resume(throwing: error) }
}
