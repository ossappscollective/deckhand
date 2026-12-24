import AppKit
import DriveKit
import DriveProvider
import FileProvider
import Foundation
import notify
import os

/// Puts devices in Finder: one File Provider domain per device (a location under Locations in the sidebar, and a folder in
/// `~/Library/CloudStorage`), served by `DriveProviderService` over the device's `DeviceFileSystem`.
///
/// The host runs the XPC listener the extension talks to, adds and removes the domains, hands the extension the listener's endpoint
/// (see `DriveProviderXPC.swift` for how the two find each other), watches the open folders for changes and tells the system to look
/// when there are some. It knows no view: the integrator calls `addDevice` when a device can be mounted and `removeDevice` when it goes.
@MainActor
final class DriveProviderHost {
    private struct Mounted {
        let serial: String
        let domain: NSFileProviderDomain
        let service: DriveProviderService
        /// The connection to the extension's service, kept so that the extension's side stays up while it is used. `nil` when the
        /// extension went away: it asks for the endpoint again by itself when the system starts it for a request.
        var control: NSXPCConnection?
        var lastControlAttempt = Date.distantPast
    }

    private let log = Logger(subsystem: "com.ossappscollective.Deckhand", category: "drive-provider")
    private let registry = DriveServiceRegistry()
    private let listener = NSXPCListener.anonymous()
    private let listenerDelegate: DriveListenerDelegate
    private var devices: [String: Mounted] = [:]
    private var mounting: Set<String> = []
    private var startTask: Task<Void, Never>?
    private var pollTask: Task<Void, Never>?
    private var pendingSignals: Set<String> = []
    private var signalTask: Task<Void, Never>?
    private var notifyToken: Int32 = 0
    private var handouts = EndpointHandoutThrottle()

    /// How often the open folders are looked at for changes made on the device.
    var pollInterval: Duration = .seconds(5)

    init() {
        listenerDelegate = DriveListenerDelegate(registry: registry)
        listener.delegate = listenerDelegate
        // The domains a run that crashed or was killed left behind are removed at launch, not when the first device is added: a user
        // who never turns a Finder location on would otherwise keep dead locations in the sidebar. `addDevice` waits for this.
        Task { @MainActor [weak self] in await self?.start() }
    }

    /// The serials of the devices that are shown in Finder.
    var mountedSerials: [String] { devices.keys.sorted() }

    func isMounted(serial: String) -> Bool { devices[serial] != nil }

    // MARK: Starting and stopping

    /// Starts the listener and removes the domains a run that crashed left behind (they would show as unreachable locations).
    /// Safe to call more than once; `addDevice` calls it.
    func start() async {
        if let startTask {
            await startTask.value
            return
        }
        let task = Task { @MainActor in await self.performStart() }
        startTask = task
        await task.value
    }

    private func performStart() async {
        DriveFileTransfer.removeStaleFiles()
        listener.resume()
        notify_register_dispatch(DriveXPC.endpointWantedNotification, &notifyToken, DispatchQueue.main) { [weak self] _ in
            Task { @MainActor in self?.handOutEndpoints() }
        }
        do {
            for domain in try await NSFileProviderManager.domains() where DriveDomain.isDeckhandDomain(domain.identifier.rawValue) {
                log.info("removing the stale domain \(domain.identifier.rawValue)")
                _ = try? await NSFileProviderManager.remove(domain, mode: .preserveDirtyUserData)
            }
        } catch {
            log.error("cannot list the domains: \(error.localizedDescription)")
        }
        pollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: self?.pollInterval ?? .seconds(5))
                guard let self else { return }
                for mounted in devices.values { await mounted.service.pollWatched() }
                reconnectLostControls()
            }
        }
    }

    /// Removes every domain (when Deckhand quits): a location that stays would be unreachable until the next run.
    func shutdown() async {
        pollTask?.cancel()
        for serial in mountedSerials { await removeDevice(serial: serial) }
        listener.invalidate()
        if notifyToken != 0 { notify_cancel(notifyToken) }
        startTask = nil
    }

    // MARK: Devices

    /// Shows the device in Finder. `rootPath` is the folder of the device that the location starts at (the shared storage).
    func addDevice(serial: String, name: String, fileSystem: any DeviceFileSystem, rootPath: String = "/storage/emulated/0",
                   readOnly: Bool = false) async throws {
        await start()
        guard devices[serial] == nil, !mounting.contains(serial) else { return }
        mounting.insert(serial)
        defer { mounting.remove(serial) }

        let identifier = DriveDomain.identifier(forSerial: serial)
        let taken = Set(devices.values.map(\.domain.displayName))
        let domain = NSFileProviderDomain(
            identifier: NSFileProviderDomainIdentifier(rawValue: identifier),
            displayName: DriveDomain.displayName(deviceName: name, serial: serial, taken: taken))
        let service = DriveProviderService(fileSystem: fileSystem, configuration: .init(rootPath: rootPath, readOnly: readOnly))
        await registry.register(service, for: identifier)
        await service.setChangeHandler { [weak self] in
            guard let self else { return }
            Task { @MainActor in self.scheduleSignal(domain: identifier) }
        }
        do {
            try await add(domain)
        } catch {
            await registry.remove(identifier)
            log.error("cannot add the domain \(identifier): \(error.localizedDescription)")
            throw DriveProviderHostError.classify(addingFailure: error)
        }
        devices[serial] = Mounted(serial: serial, domain: domain, service: service, control: nil)
        await connectControl(serial: serial)
    }

    /// Adds the domain. One of the same name that is still there (this run's removal did not finish, or the system kept it) is removed first.
    private func add(_ domain: NSFileProviderDomain) async throws {
        do {
            try await NSFileProviderManager.add(domain)
        } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileWriteFileExistsError {
            let existing = try await NSFileProviderManager.domains().filter { $0.identifier == domain.identifier }
            for stale in existing { _ = try? await NSFileProviderManager.remove(stale, mode: .preserveDirtyUserData) }
            try await NSFileProviderManager.add(domain)
        }
    }

    func removeDevice(serial: String) async {
        guard let mounted = devices.removeValue(forKey: serial) else { return }
        handouts.forget(serial)
        mounted.control?.invalidate()
        await registry.remove(mounted.domain.identifier.rawValue)
        do {
            _ = try await NSFileProviderManager.remove(mounted.domain, mode: .preserveDirtyUserData)
        } catch {
            log.error("cannot remove the domain \(mounted.domain.identifier.rawValue): \(error.localizedDescription)")
        }
    }

    /// The folder of the location on the Mac (`~/Library/CloudStorage/Deckhand-<name>`).
    func userVisibleURL(serial: String) async throws -> URL {
        guard let mounted = devices[serial], let manager = NSFileProviderManager(for: mounted.domain) else {
            throw DriveProviderHostError.notMounted(serial)
        }
        return try await manager.getUserVisibleURL(for: .rootContainer)
    }

    func openInFinder(serial: String) async throws {
        let url = try await userVisibleURL(serial: serial)
        NSWorkspace.shared.open(url)
    }

    // MARK: Telling the system

    /// Changes come in bursts (a poll finds twenty files): the system is told once.
    private func scheduleSignal(domain identifier: String) {
        pendingSignals.insert(identifier)
        guard signalTask == nil else { return }
        signalTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard let self else { return }
            let pending = pendingSignals
            pendingSignals = []
            signalTask = nil
            for mounted in devices.values where pending.contains(mounted.domain.identifier.rawValue) {
                try? await NSFileProviderManager(for: mounted.domain)?.signalEnumerator(for: .workingSet)
            }
        }
    }

    // MARK: Reaching the extension

    /// The extension asked for the endpoint. Any local process can post that notification, so asks that come while a hand-out is
    /// running or just after one worked are dropped (see `EndpointHandoutThrottle`).
    private func handOutEndpoints() {
        for serial in devices.keys { Task { await connectControl(serial: serial, requested: true) } }
    }

    /// The extension asks for the endpoint by itself (a Darwin notification), which is what normally brings it back after it was
    /// stopped. Should that notification not get through, a lost connection is tried again, at most once a minute.
    private func reconnectLostControls() {
        for (serial, mounted) in devices where mounted.control == nil && Date().timeIntervalSince(mounted.lastControlAttempt) > 60 {
            Task { await connectControl(serial: serial) }
        }
    }

    private func controlEnded(serial: String, connection: NSXPCConnection) {
        guard devices[serial]?.control === connection else { return }
        devices[serial]?.control = nil
        log.info("the connection to the extension of \(serial) ended")
    }

    /// Asks the system for the extension's service of the domain, connects to it and gives it the endpoint of this host's listener.
    /// The extension may take a moment to be started by the system after the domain was added, so it is tried a few times.
    private func connectControl(serial: String, requested: Bool = false) async {
        guard let domain = devices[serial]?.domain, let manager = NSFileProviderManager(for: domain) else { return }
        guard handouts.begin(serial, requested: requested) else { return }
        var succeeded = false
        defer { handouts.end(serial, succeeded: succeeded) }
        devices[serial]?.lastControlAttempt = Date()
        for attempt in 0..<6 {
            do {
                guard let service = try await manager.service(named: NSFileProviderServiceName(DriveXPC.controlServiceName), for: .rootContainer) else {
                    throw DriveProviderHostError.notMounted(serial)
                }
                let connection = try await service.fileProviderConnection()
                connection.remoteObjectInterface = DriveXPC.controlInterface()
                connection.setCodeSigningRequirement(DriveXPC.peerRequirement(for: DriveXPC.extensionBundleIdentifier))
                connection.invalidationHandler = { [weak self, weak connection] in
                    guard let self, let connection else { return }
                    Task { @MainActor in self.controlEnded(serial: serial, connection: connection) }
                }
                connection.resume()
                let endpoint = listener.endpoint
                try await Self.send(endpoint, over: connection)
                devices[serial]?.control?.invalidate()
                devices[serial]?.control = connection
                succeeded = true
                log.info("the extension of \(domain.identifier.rawValue) has the endpoint")
                return
            } catch {
                log.info("the extension of \(domain.identifier.rawValue) is not there yet (\(attempt)): \(error.localizedDescription)")
                try? await Task.sleep(for: .seconds(min(1 << attempt, 8)))
                if devices[serial] == nil { return }
            }
        }
    }

    /// Calls `setEndpoint` and waits for its reply; a connection that fails, or an extension that does not answer in five seconds,
    /// is an error.
    private nonisolated static func send(_ endpoint: NSXPCListenerEndpoint, over connection: NSXPCConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let once = OnceResumer(continuation)
            guard let control = connection.remoteObjectProxyWithErrorHandler({ once.fail($0) }) as? any DriveExtensionControl else {
                once.fail(CocoaError(.xpcConnectionInvalid))
                return
            }
            control.setEndpoint(endpoint) { once.succeed() }
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) { once.fail(CocoaError(.xpcConnectionInterrupted)) }
        }
    }
}

/// Resumes a continuation once, whichever of the reply, the failure and the timeout comes first.
private nonisolated final class OnceResumer: @unchecked Sendable {
    // The lock guards `continuation`, which the first caller takes.
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?

    init(_ continuation: CheckedContinuation<Void, Error>) {
        self.continuation = continuation
    }

    private func take() -> CheckedContinuation<Void, Error>? {
        lock.lock()
        defer { lock.unlock() }
        let taken = continuation
        continuation = nil
        return taken
    }

    func succeed() { take()?.resume() }
    func fail(_ error: Error) { take()?.resume(throwing: error) }
}
