import DriveKit
import DriveNFS
import Foundation
import Synchronization
@testable import DeckhandCore

// The fakes of the drive tests: nothing here (or in the tests that use it) mounts anything, opens a socket or talks to a device.

/// The order in which the fakes were called, across all of them.
final class DriveCallLog: Sendable {
    private let lines = Mutex<[String]>([])

    func record(_ line: String) { lines.withLock { $0.append(line) } }
    var entries: [String] { lines.withLock { $0 } }
    func clear() { lines.withLock { $0.removeAll() } }

    func index(of line: String, after start: Int = 0) -> Int? {
        entries.indices.first { $0 >= start && entries[$0] == line }
    }

    func index(where predicate: (String) -> Bool) -> Int? { entries.firstIndex(where: predicate) }
    func count(where predicate: (String) -> Bool) -> Int { entries.filter(predicate).count }
    func contains(_ line: String) -> Bool { entries.contains(line) }
}

/// Time that moves when the test says so. A sleep shorter than `instantBelow` ends at once; a longer one (a timeout, the monitor)
/// waits for `advance`.
final class FakeDriveClock: DriveClock {
    private struct Waiter {
        var deadline: Duration
        var continuation: CheckedContinuation<Void, any Error>
    }

    private struct State {
        var now: Duration = .zero
        var waiters: [UInt64: Waiter] = [:]
        var next: UInt64 = 0
    }

    private let state = Mutex(State())
    let instantBelow: Duration

    init(instantBelow: Duration = .seconds(2)) {
        self.instantBelow = instantBelow
    }

    var sleeperCount: Int { state.withLock { $0.waiters.count } }

    func sleep(for duration: Duration) async throws {
        if duration < instantBelow { return try Task.checkCancellation() }
        let id = state.withLock { state -> UInt64 in
            state.next += 1
            return state.next
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let cancelled = state.withLock { state -> Bool in
                    if Task.isCancelled { return true }
                    state.waiters[id] = Waiter(deadline: state.now + duration, continuation: continuation)
                    return false
                }
                if cancelled { continuation.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            let waiter = state.withLock { $0.waiters.removeValue(forKey: id) }
            waiter?.continuation.resume(throwing: CancellationError())
        }
    }

    func advance(by duration: Duration) {
        let due = state.withLock { state -> [Waiter] in
            state.now += duration
            let ids = state.waiters.filter { $0.value.deadline <= state.now }.keys
            return ids.compactMap { state.waiters.removeValue(forKey: $0) }
        }
        for waiter in due { waiter.continuation.resume() }
    }

    /// Waits (in real time, briefly) until `count` sleeps are waiting for the clock.
    func waitForSleepers(_ count: Int = 1) async {
        for _ in 0..<2000 where sleeperCount < count { try? await Task.sleep(for: .milliseconds(2)) }
    }
}

final class FakeDriveRunner: DriveMountRunner {
    enum MountMode: Sendable {
        case ok
        /// `mount_nfs` returns 0 but no mount shows up.
        case invisible
        /// The mount shows up from another port.
        case otherPort(UInt16)
        case fail(String)
        /// The mount is made, but the mount table does not list it under the mount point that was asked for (a link in the path): only
        /// the file system itself knows it is there.
        case notInTheTable
        /// Waits until cancelled (the call honours cancellation).
        case hang
        /// Never returns and ignores cancellation.
        case wedge
    }

    private struct State {
        var mounted: [String: UInt16] = [:]
        var external: [String] = []
        var mode = MountMode.ok
        /// The ways of unmounting that work. Empty: the volume is busy.
        var effective: Set<DriveUnmountMethod> = [.plain]
        var hangingUnmounts: Set<DriveUnmountMethod> = []
        var alive: Set<UInt16> = []
        var unknownPorts: Set<String> = []
        var notListed: Set<String> = []
        var afterMount: (@Sendable () -> Void)?
        var onUnmount: (@Sendable (DriveUnmountMethod) -> Void)?
        var loopbackGate: (@Sendable () async -> Void)?
    }

    let log: DriveCallLog
    private let state = Mutex(State())

    init(log: DriveCallLog) {
        self.log = log
    }

    var mode: MountMode {
        get { state.withLock { $0.mode } }
        set { state.withLock { $0.mode = newValue } }
    }

    var effective: Set<DriveUnmountMethod> {
        get { state.withLock { $0.effective } }
        set { state.withLock { $0.effective = newValue } }
    }

    var hangingUnmounts: Set<DriveUnmountMethod> {
        get { state.withLock { $0.hangingUnmounts } }
        set { state.withLock { $0.hangingUnmounts = newValue } }
    }

    /// Called once `mount_nfs` has made the mount, before it returns.
    var afterMount: (@Sendable () -> Void)? {
        get { state.withLock { $0.afterMount } }
        set { state.withLock { $0.afterMount = newValue } }
    }

    /// Called at the start of each unmount attempt, before it does anything.
    var onUnmount: (@Sendable (DriveUnmountMethod) -> Void)? {
        get { state.withLock { $0.onUnmount } }
        set { state.withLock { $0.onUnmount = newValue } }
    }

    /// Awaited by every look at the mount table, before it answers.
    var loopbackGate: (@Sendable () async -> Void)? {
        get { state.withLock { $0.loopbackGate } }
        set { state.withLock { $0.loopbackGate = newValue } }
    }

    var mountedPoints: [String] { state.withLock { Array($0.mounted.keys).sorted() } }
    func isMounted(_ point: String) -> Bool { state.withLock { $0.mounted[point] != nil } }
    func addExternal(_ point: String) { state.withLock { $0.external.append(point) } }
    func addStale(_ point: String, port: UInt16) { state.withLock { $0.mounted[point] = port } }
    func setAlive(_ port: UInt16) { state.withLock { _ = $0.alive.insert(port) } }
    func ejectBehindOurBack(_ point: String) { state.withLock { _ = $0.mounted.removeValue(forKey: point) } }
    func hidePort(of point: String) { state.withLock { _ = $0.unknownPorts.insert(point) } }

    func mount(port: UInt16, at mountPoint: String, options: NFSMount.Options) async throws {
        log.record("mount_nfs \(mountPoint) \(port)")
        switch mode {
        case .ok:
            state.withLock { $0.mounted[mountPoint] = port }
            afterMount?()
        case .invisible: break
        case .otherPort(let other): state.withLock { $0.mounted[mountPoint] = other }
        case .notInTheTable:
            state.withLock {
                $0.mounted[mountPoint] = port
                $0.notListed.insert(mountPoint)
            }
        case .fail(let message): throw DriveMountError.mountFailed(message)
        case .hang: try await Task.sleep(for: .seconds(3600))
        case .wedge: await withUnsafeContinuation { (_: UnsafeContinuation<Void, Never>) in }
        }
    }

    func unmount(_ mountPoint: String, method: DriveUnmountMethod) async {
        onUnmount?(method)
        switch method {
        case .plain: log.record("umount \(mountPoint)")
        case .force: log.record("umount -f \(mountPoint)")
        case .diskutil: log.record("diskutil unmount force \(mountPoint)")
        }
        if hangingUnmounts.contains(method) { try? await Task.sleep(for: .seconds(3600)) }
        if state.withLock({ $0.effective.contains(method) }) {
            state.withLock { _ = $0.mounted.removeValue(forKey: mountPoint) }
        }
    }

    func loopbackMounts() async -> [DriveVolume] {
        if let gate = loopbackGate { await gate() }
        return state.withLock { state in (state.external + state.mounted.keys.filter { !state.notListed.contains($0) }).map { DriveVolume(mountPoint: $0) } }
    }

    func isLoopbackMountPoint(_ path: String) async -> Bool {
        return state.withLock { $0.mounted[path] != nil }
    }

    func port(ofMountAt mountPoint: String) async -> UInt16? {
        state.withLock { $0.unknownPorts.contains(mountPoint) ? nil : $0.mounted[mountPoint] }
    }

    func serverIsAlive(pid: Int32, port: UInt16) async -> Bool {
        state.withLock { $0.alive.contains(port) }
    }
}

final class FakeDriveFolders: DriveFolders {
    private struct State {
        var folders: [String: DriveFolderState] = [:]
        var creatable: Set<String> = ["/Volumes"]
        var markers: [String] = []
        var links: [String: String] = [:]
    }

    let log: DriveCallLog
    private let state = Mutex(State())

    init(log: DriveCallLog) {
        self.log = log
    }

    /// `path` is a link to `target`: `canonicalPath` resolves it.
    func link(_ path: String, to target: String) { state.withLock { $0.links[path] = target } }

    func canonicalPath(_ path: String) -> String {
        state.withLock { state in
            for (link, target) in state.links where path == link || path.hasPrefix(link + "/") {
                return target + path.dropFirst(link.count)
            }
            return path
        }
    }

    func set(_ path: String, _ value: DriveFolderState) { state.withLock { $0.folders[path] = value } }
    func setCreatable(_ bases: Set<String>) { state.withLock { $0.creatable = bases } }
    var markers: [String] { state.withLock { $0.markers } }
    func exists(_ path: String) -> Bool { state.withLock { $0.folders[path] != nil } }

    func state(of path: String) -> DriveFolderState { state.withLock { $0.folders[path] ?? .missing } }

    func create(_ path: String) throws {
        log.record("mkdir \(path)")
        state.withLock { $0.folders[path] = .emptyFolder }
    }

    func removeIfEmpty(_ path: String) -> Bool {
        log.record("rmdir \(path)")
        return state.withLock { state in
            switch state.folders[path] {
            case .none: return true
            case .emptyFolder:
                state.folders[path] = nil
                return true
            case .some: return false
            }
        }
    }

    func canCreateFolders(in base: String) -> Bool { state.withLock { $0.creatable.contains(base) } }

    func createEmptyFile(at path: String) { state.withLock { $0.markers.append(path) } }
}

final class FakeDriveServer: DriveServer {
    private struct State {
        var port: UInt16 = 0
        var pending = 0
        var flushFails = false
        var startFails = false
        var startHangs = false
        var flushHangs = false
        var started = false
        var stopped = false
    }

    let log: DriveCallLog
    private let state = Mutex(State())

    init(log: DriveCallLog, port: UInt16) {
        self.log = log
        state.withLock { $0.port = port }
    }

    var port: UInt16 { state.withLock { $0.port } }
    var isStopped: Bool { state.withLock { $0.stopped } }
    var pendingWrites: Int {
        get { state.withLock { $0.pending } }
        set { state.withLock { $0.pending = newValue } }
    }

    var flushFails: Bool {
        get { state.withLock { $0.flushFails } }
        set { state.withLock { $0.flushFails = newValue } }
    }

    var startFails: Bool {
        get { state.withLock { $0.startFails } }
        set { state.withLock { $0.startFails = newValue } }
    }

    var startHangs: Bool {
        get { state.withLock { $0.startHangs } }
        set { state.withLock { $0.startHangs = newValue } }
    }

    var flushHangs: Bool {
        get { state.withLock { $0.flushHangs } }
        set { state.withLock { $0.flushHangs = newValue } }
    }

    func start() async throws -> UInt16 {
        log.record("server.start \(port)")
        if startHangs { try await Task.sleep(for: .seconds(3600)) }
        if startFails { throw DriveMountError.unavailable("no port") }
        state.withLock { $0.started = true }
        return port
    }

    func flush() async throws {
        log.record("server.flush \(port)")
        if flushHangs { try await Task.sleep(for: .seconds(3600)) }
        if flushFails { throw DriveMountError.unavailable("the device does not answer") }
        state.withLock { $0.pending = 0 }
    }

    func stop() async {
        log.record("server.stop \(port)")
        state.withLock { $0.stopped = true }
    }
}

final class FakeDeviceFileSystem: DeviceFileSystem {
    let label: String
    init(label: String) { self.label = label }

    func attributes(at path: String) async throws -> RemoteFileAttributes? { nil }
    func list(_ path: String) async throws -> [RemoteEntry] { [] }
    func read(_ path: String, offset: UInt64, length: Int) async throws -> Data { Data() }
    func readLink(_ path: String) async throws -> String { path }
    func download(_ path: String, to destination: URL) async throws {}
    func upload(from source: URL, to path: String, permissions: UInt16, modified: Date?) async throws {}
    func makeDirectory(_ path: String) async throws {}
    func remove(_ path: String) async throws {}
    func move(_ path: String, to destination: String) async throws {}
    func setModified(_ path: String, to date: Date) async throws {}
    func setPermissions(_ path: String, to permissions: UInt16) async throws {}
    func volumeUsage(of path: String) async throws -> RemoteVolumeUsage { RemoteVolumeUsage(totalBytes: 100, freeBytes: 50) }
}

final class FakeDriveBackend: DriveBackend {
    private struct State {
        var filesystems: [FakeDeviceFileSystem] = []
        var servers: [FakeDriveServer] = []
        var displayNames: [String] = []
        var closed = 0
        var nextPort: UInt16 = 50_000
        var pending = 0
        var flushFails = false
        var startFails = false
        var startHangs = false
    }

    let log: DriveCallLog
    private let state = Mutex(State())

    init(log: DriveCallLog) {
        self.log = log
    }

    var filesystems: [FakeDeviceFileSystem] { state.withLock { $0.filesystems } }
    var servers: [FakeDriveServer] { state.withLock { $0.servers } }
    /// The names the volumes were to be called by, one per server made.
    var displayNames: [String] { state.withLock { $0.displayNames } }
    var closedCount: Int { state.withLock { $0.closed } }

    /// What servers made from now on start with.
    func configureServers(pending: Int = 0, flushFails: Bool = false, startFails: Bool = false, startHangs: Bool = false) {
        state.withLock {
            $0.pending = pending
            $0.flushFails = flushFails
            $0.startFails = startFails
            $0.startHangs = startHangs
        }
    }

    func makeFileSystem(for device: DriveDevice, settings: DriveSettings) -> DriveFileSystemHandle {
        let fileSystem = FakeDeviceFileSystem(label: device.serial)
        state.withLock { $0.filesystems.append(fileSystem) }
        log.record("fs.open \(device.serial)")
        return DriveFileSystemHandle(fileSystem: fileSystem) { [self] in
            log.record("fs.close \(device.serial)")
            state.withLock { $0.closed += 1 }
        }
    }

    func makeServer(fileSystem: any DeviceFileSystem, settings: DriveSettings, displayName: String) -> any DriveServer {
        let server = state.withLock { state -> FakeDriveServer in
            state.displayNames.append(displayName)
            state.nextPort += 1
            let server = FakeDriveServer(log: log, port: state.nextPort)
            server.pendingWrites = state.pending
            server.flushFails = state.flushFails
            server.startFails = state.startFails
            server.startHangs = state.startHangs
            state.servers.append(server)
            return server
        }
        return server
    }
}

final class FakeDriveStore: DriveRegistryStore {
    private let entries = Mutex<[DriveRegistryEntry]>([])
    private let failing = Mutex(false)
    let log: DriveCallLog

    init(log: DriveCallLog, entries: [DriveRegistryEntry] = []) {
        self.log = log
        self.entries.withLock { $0 = entries }
    }

    var saved: [DriveRegistryEntry] { entries.withLock { $0 } }
    var failsToSave: Bool {
        get { failing.withLock { $0 } }
        set { failing.withLock { $0 = newValue } }
    }

    func load() -> [DriveRegistryEntry] { entries.withLock { $0 } }

    func save(_ entries: [DriveRegistryEntry]) throws {
        if failsToSave { throw DriveMountError.unavailable("read-only disk") }
        log.record("registry.save \(entries.map(\.mountPoint).sorted().joined(separator: ","))")
        self.entries.withLock { $0 = entries }
    }
}

final class FakeDriveWatchdog: DriveWatchdog {
    struct Call: Equatable, Sendable {
        var mounts: [DriveWatchedMount]
        var pid: Int32
    }

    private let calls = Mutex<[Call]>([])
    private let stopCount = Mutex(0)
    let log: DriveCallLog

    init(log: DriveCallLog) {
        self.log = log
    }

    var watched: [Call] { calls.withLock { $0 } }
    var lastWatched: [String] { calls.withLock { $0.last?.mounts.map(\.mountPoint).sorted() ?? [] } }
    var stops: Int { stopCount.withLock { $0 } }

    func watch(_ mounts: [DriveWatchedMount], parentPID: Int32) async {
        log.record("watchdog \(mounts.map(\.mountPoint).sorted().joined(separator: ","))")
        calls.withLock { $0.append(Call(mounts: mounts, pid: parentPID)) }
    }

    func stop() async {
        log.record("watchdog.stop")
        stopCount.withLock { $0 += 1 }
    }
}

final class FakeFileProviders: FileProviderDomainManaging {
    private struct State {
        var added: [String: any DeviceFileSystem] = [:]
        var failure: String?
    }

    let log: DriveCallLog
    private let state = Mutex(State())

    init(log: DriveCallLog) {
        self.log = log
    }

    var failure: String? {
        get { state.withLock { $0.failure } }
        set { state.withLock { $0.failure = newValue } }
    }

    var serials: [String] { state.withLock { Array($0.added.keys).sorted() } }
    func fileSystem(for serial: String) -> (any DeviceFileSystem)? { state.withLock { $0.added[serial] } }

    func addDevice(serial: String, name: String, fileSystem: any DeviceFileSystem, rootPath: String, readOnly: Bool) async throws {
        log.record("finder.add \(serial)")
        if let failure = failure { throw DriveMountError.unavailable(failure) }
        state.withLock { $0.added[serial] = fileSystem }
    }

    func removeDevice(serial: String) async {
        log.record("finder.remove \(serial)")
        state.withLock { _ = $0.added.removeValue(forKey: serial) }
    }

    func userVisibleURL(forSerial serial: String) async -> URL? {
        state.withLock { $0.added[serial] == nil ? nil : URL(fileURLWithPath: "/Users/test/Library/CloudStorage/Deckhand-\(serial)") }
    }
}

final class SettingsBox: Sendable {
    let value = Mutex(DriveSettings())
}

/// Everything a drive test needs, wired together.
final class DriveRig: Sendable {
    let log = DriveCallLog()
    let runner: FakeDriveRunner
    let folders: FakeDriveFolders
    let backend: FakeDriveBackend
    let store: FakeDriveStore
    let watchdog: FakeDriveWatchdog
    let clock: FakeDriveClock
    let providers: FakeFileProviders
    let safetyNet: DriveSafetyNet
    let service: DriveMountService
    let settings = SettingsBox()

    init(settings initial: DriveSettings = DriveSettings(), registry: [DriveRegistryEntry] = [], timings: DriveTimings = .test, pid: Int32 = 4242,
         withFinder: Bool = true) {
        runner = FakeDriveRunner(log: log)
        folders = FakeDriveFolders(log: log)
        backend = FakeDriveBackend(log: log)
        store = FakeDriveStore(log: log, entries: registry)
        watchdog = FakeDriveWatchdog(log: log)
        clock = FakeDriveClock()
        providers = FakeFileProviders(log: log)
        safetyNet = DriveSafetyNet(store: store, watchdog: watchdog, pid: pid)
        settings.value.withLock { $0 = initial }
        let box = settings
        service = DriveMountService(settings: { box.value.withLock { $0 } }, backend: backend, runner: runner, folders: folders, safetyNet: safetyNet,
                                    clock: clock, timings: timings, fileProviders: withFinder ? providers : nil)
    }

    /// A one-off `DriveMount`, without the service.
    func makeMount(_ device: DriveDevice = DriveRig.pixel, mountPoint: String = "/Volumes/Pixel 8", settings: DriveSettings = DriveSettings(),
                   timings: DriveTimings = .test, report: @escaping @Sendable (DriveMountStatus) -> Void = { _ in }) -> DriveMount {
        let backend = backend
        let log = log
        let environment = DriveMountEnvironment(
            runner: runner, folders: folders, safetyNet: safetyNet, clock: clock, timings: timings,
            makeServer: { backend.makeServer(fileSystem: $0, settings: settings, displayName: device.name) },
            acquireFileSystem: {
                log.record("fs.acquire \(device.serial)")
                return backend.makeFileSystem(for: device, settings: settings).fileSystem
            },
            releaseFileSystem: { log.record("fs.release \(device.serial)") })
        return DriveMount(device: device, mountPoint: mountPoint, settings: settings, environment: environment, report: report)
    }

    static let pixel = DriveDevice(serial: "emulator-5554", name: "Pixel 8")
}

extension DriveTimings {
    /// Long timeouts (they only fire when a test advances the clock) and no monitor.
    static var test: DriveTimings {
        var timings = DriveTimings()
        timings.monitorInterval = .zero
        timings.deviceGoneLists = 1
        return timings
    }
}

func androidDevice(_ serial: String, name: String, state: DeviceState = .running) -> Device {
    Device(id: serial, name: name, platform: .android, osVersion: "14", state: state, serial: serial)
}
