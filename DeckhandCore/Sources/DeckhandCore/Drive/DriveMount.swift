import DriveKit
import Foundation
import Synchronization

/// How long each step may take. Every call that leaves the process is held to one of these.
public struct DriveTimings: Sendable {
    public var serverStart: Duration = .seconds(20)
    public var mount: Duration = .seconds(60)
    /// One `umount`, `umount -f` or `diskutil`.
    public var unmount: Duration = .seconds(40)
    /// Looking at the mounts, making a marker file.
    public var query: Duration = .seconds(10)
    public var flush: Duration = .seconds(30)
    public var serverStop: Duration = .seconds(60)
    /// Between two ways of unmounting, so that what held the volume for a moment can let go.
    public var retryPause: Duration = .milliseconds(500)
    /// After `mount_nfs` returned: how often the mount table is looked at, and how many times, for the mount to show up.
    public var verifyInterval: Duration = .milliseconds(300)
    public var verifyAttempts = 10
    /// How often a mounted drive is checked to still be mounted (someone can eject it in Finder). `.zero` does not check.
    public var monitorInterval: Duration = .seconds(5)
    /// How many device lists in a row must lack a device (or show it as not up) before its drive is taken down: a phone that goes
    /// offline for a moment (the Mac woke up, adb restarted) comes back, and the drive and what it has not written yet with it.
    public var deviceGoneLists = 3
    /// The most times a plain unmount is tried while the volume is busy and writes are still going to the device.
    public var plainUnmountAttempts = 60

    public init() {}
}

public enum DriveStopReason: Sendable {
    /// The user asked: a plain `umount`, which a volume with open files refuses (and is then left mounted, with a notice).
    case user
    /// The user asked again after being told the volume is in use, and said to force it: `umount -f`, then `diskutil unmount force`.
    /// Files that are open on the volume lose their data.
    case forced
    /// The device went away: the unmount still comes first (the mount is soft, so calls fail with an error instead of hanging). Plain,
    /// like every stop that nobody confirmed: a file that is open on the volume keeps it.
    case deviceGone
    /// Someone unmounted the volume (Eject in Finder).
    case ejected
    case appQuit
}

/// What a `DriveMount` is given, apart from its device. Everything that leaves the process is in here.
struct DriveMountEnvironment: Sendable {
    var runner: any DriveMountRunner
    var folders: any DriveFolders
    var safetyNet: DriveSafetyNet
    var clock: any DriveClock
    var timings: DriveTimings
    var makeServer: @Sendable (any DeviceFileSystem) -> any DriveServer
    /// The device's file system, shared with the Finder location. Called once per start, `release` once per stop.
    var acquireFileSystem: @Sendable () async throws -> any DeviceFileSystem
    var releaseFileSystem: @Sendable () async -> Void
}

extension DriveMountEnvironment {
    var unmounter: DriveUnmounter { DriveUnmounter(runner: runner, clock: clock, timings: timings) }
}

/// Takes a volume off the Mac.
///
/// Plain (`force: false`): `umount` only, and again while the volume is busy but the writes still waiting for the device go down (a big
/// copy that is still uploading holds the volume until it is done). A volume with files open on it stays mounted: that is the answer.
/// Forced (`force: true`): `umount`, then `umount -f`, then `diskutil unmount force`, which revokes the files that are open. Only for
/// what the user confirmed, and for the volumes an earlier run left, whose server is gone (the mount table is looked at before each way
/// and after the last). Used for the drives this run mounted and for the ones an earlier run left.
struct DriveUnmounter: Sendable {
    var runner: any DriveMountRunner
    var clock: any DriveClock
    var timings: DriveTimings

    /// `true` when the volume is gone. When the mount table cannot be read the volume counts as still there.
    /// - Parameter pendingWrites: files with data the device has not got yet (only a plain unmount looks at it).
    func unmount(_ mountPoint: String, force: Bool = true, pendingWrites: (@Sendable () -> Int)? = nil) async -> Bool {
        force ? await forcedUnmount(mountPoint) : await plainUnmount(mountPoint, pendingWrites: pendingWrites)
    }

    private func forcedUnmount(_ mountPoint: String) async -> Bool {
        for method in DriveUnmountMethod.allCases {
            if !(await isMounted(mountPoint)) { return true }
            await attempt(method, mountPoint)
            if method != .diskutil, await isMounted(mountPoint) { try? await clock.sleep(for: timings.retryPause) }
        }
        return !(await isMounted(mountPoint))
    }

    private func plainUnmount(_ mountPoint: String, pendingWrites: (@Sendable () -> Int)?) async -> Bool {
        var previous = pendingWrites?() ?? 0
        var attempts = 0
        while true {
            if !(await isMounted(mountPoint)) { return true }
            await attempt(.plain, mountPoint)
            if !(await isMounted(mountPoint)) { return true }
            attempts += 1
            let now = pendingWrites?() ?? 0
            // busy twice and nothing is going down any more: something has files open on it
            let progressing = now > 0 && now < previous
            previous = now
            if attempts >= timings.plainUnmountAttempts || (attempts >= 2 && !progressing) { return false }
            try? await clock.sleep(for: timings.retryPause)
        }
    }

    private func attempt(_ method: DriveUnmountMethod, _ mountPoint: String) async {
        let runner = runner
        _ = try? await DriveTimeout.run(timings.unmount, clock: clock, "unmounting") { await runner.unmount(mountPoint, method: method) }
    }

    /// Whether `mountPoint` is a mounted volume of ours: in the mount table, or (the table spells a path the way the kernel does, which
    /// is not always the way it was written) a volume's root according to the file system.
    func isMounted(_ mountPoint: String) async -> Bool {
        let runner = runner
        let volumes = try? await DriveTimeout.run(timings.query, clock: clock, "looking at the mounts") { await runner.loopbackMounts() }
        guard let volumes else { return true }
        if volumes.contains(where: { DriveMountPoints.same($0.mountPoint, mountPoint) }) { return true }
        let probe = try? await DriveTimeout.run(timings.query, clock: clock, "looking at the mount") { await runner.isLoopbackMountPoint(mountPoint) }
        return probe ?? true
    }
}

/// One device as a drive: an NFS server over the device's file system, mounted on a folder of the Mac.
///
/// If the NFS server goes away while the volume is mounted and being written to, the macOS NFS client can take the whole Mac down.
/// So the order is always the same: stop writing (flush), unmount, check that it is gone, and only then stop the server. When a
/// volume will not unmount (a file is open on it) the server keeps running and the drive is `mounted` again, with a notice. A mount
/// never outlives its server because the server never stops before the unmount is confirmed (and a crash of the app is the
/// watchdog's and the next launch's to deal with: see `DriveSafetyNet`).
public actor DriveMount {
    public static let busyNotice = "busy: close the files using it"

    public nonisolated let device: DriveDevice
    public nonisolated let mountPoint: String
    /// Where the drive is now. Readable from anywhere, and changed only by this actor, in order.
    public nonisolated var status: DriveMountStatus { box.withLock { $0 } }

    private nonisolated let box = Mutex(DriveMountStatus())
    private let settings: DriveSettings
    private let env: DriveMountEnvironment
    private let report: @Sendable (DriveMountStatus) -> Void

    private var server: (any DriveServer)?
    private var createdFolder = false
    private var armed = false
    private var fileSystemHeld = false
    private var mountAttempted = false
    private var keepArmed = false
    private var transition: Task<Void, Never>?
    private var monitor: Task<Void, Never>?

    init(device: DriveDevice, mountPoint: String, settings: DriveSettings, environment: DriveMountEnvironment,
         report: @escaping @Sendable (DriveMountStatus) -> Void = { _ in }) {
        self.device = device
        self.mountPoint = mountPoint
        self.settings = settings
        self.env = environment
        self.report = report
    }

    private var url: URL { URL(fileURLWithPath: mountPoint, isDirectory: true) }

    /// Files with data that is not on the device yet.
    public func pendingWrites() -> Int { server?.pendingWrites ?? 0 }

    // MARK: Start

    /// Mounts the drive and returns where it ended up: `mounted`, or `failed`, or `off` when `stop()` came first. Calling it again while
    /// it starts waits for that start, and while it is mounted does nothing. When the caller is cancelled the start is undone.
    @discardableResult
    public func start() async -> DriveState {
        while true {
            switch status.state {
            case .mounted:
                return status.state
            case .starting:
                await transition?.value
                return status.state
            case .stopping:
                await transition?.value
            case .off, .failed:
                let task = Task {
                    await self.performStart()
                    self.transition = nil
                }
                transition = task
                publish(.starting)
                await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
                return status.state
            }
        }
    }

    private func performStart() async {
        server = nil
        createdFolder = false
        armed = false
        fileSystemHeld = false
        mountAttempted = false
        keepArmed = false
        do {
            let fileSystem = try await env.acquireFileSystem()
            fileSystemHeld = true
            try Task.checkCancellation()

            let server = env.makeServer(fileSystem)
            self.server = server
            let port: UInt16
            do {
                port = try await timeout(env.timings.serverStart, "the file server") { try await server.start() }
            } catch DriveMountError.timedOut(let what) {
                throw DriveMountError.timedOut(what)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw DriveMountError.serverFailed(error.localizedDescription)
            }
            try Task.checkCancellation()

            switch env.folders.state(of: mountPoint) {
            case .missing:
                do { try env.folders.create(mountPoint) } catch { throw DriveMountError.mountPointUnavailable(mountPoint) }
                createdFolder = true
            case .emptyFolder:
                createdFolder = false
            case .occupied:
                throw DriveMountError.mountPointUnavailable(mountPoint)
            }

            // written down (and watched) before the mount exists: a crash from here on leaves something to clean up from
            try await env.safetyNet.arm(serial: device.serial, mountPoint: mountPoint, port: port, createdFolder: createdFolder)
            armed = true
            try Task.checkCancellation()

            mountAttempted = true
            let runner = env.runner, point = mountPoint, options = settings.mountOptions
            do {
                try await timeout(env.timings.mount, "mount_nfs") { try await runner.mount(port: port, at: point, options: options) }
            } catch DriveMountError.timedOut(let what) {
                // it may still finish later: the registry and the watchdog keep the mount point until it is known to be gone
                keepArmed = true
                throw DriveMountError.timedOut(what)
            }
            try Task.checkCancellation()
            try await verify(port: port)
            try Task.checkCancellation()

            if settings.thumbnails == .skip {
                let folders = env.folders, marker = mountPoint + "/.ql_disablethumbnails"
                _ = try? await timeout(env.timings.query, "creating a file on the drive") { folders.createEmptyFile(at: marker) }
            }
            publish(.mounted(url))
            startMonitor()
        } catch {
            let cancelled = error is CancellationError || Task.isCancelled
            let message = error.localizedDescription
            // the undoing must not be cut short by the cancellation that caused it
            await Task { await self.unwindStart(failure: cancelled ? nil : message) }.value
        }
    }

    /// The volume must show in the mount table as an NFS mount of this server: our mount point and our port.
    private func verify(port: UInt16) async throws {
        let runner = env.runner, point = mountPoint
        var lastProblem = "the volume does not show up among the mounts"
        for attempt in 0..<max(1, env.timings.verifyAttempts) {
            if attempt > 0 { try await env.clock.sleep(for: env.timings.verifyInterval) }
            guard try await isShown(point) else { continue }
            let actual = try await timeout(env.timings.query, "looking at the mount") { await runner.port(ofMountAt: point) }
            if actual == port { return }
            lastProblem = actual.map { "it is mounted from port \($0), not \(port)" } ?? "the port of the mount is not known"
        }
        throw DriveMountError.notVerified(lastProblem)
    }

    /// Whether the volume is there, by the mount table or by the file system itself (see `DriveUnmounter.isMounted`).
    private func isShown(_ point: String) async throws -> Bool {
        let runner = env.runner
        let volumes = try await timeout(env.timings.query, "looking at the mounts") { await runner.loopbackMounts() }
        if volumes.contains(where: { DriveMountPoints.same($0.mountPoint, point) }) { return true }
        return (try? await timeout(env.timings.query, "looking at the mount") { await runner.isLoopbackMountPoint(point) }) ?? false
    }

    /// A start that did not work: nothing is mounted (or the volume is unmounted first), then the server goes.
    private func unwindStart(failure: String?) async {
        publish(.stopping)
        if mountAttempted, !(await unmountEscalation(force: true)) {
            publish(.mounted(url), notice: Self.busyNotice)
            startMonitor()
            return
        }
        _ = await finishTeardown(disarm: !keepArmed)
        publish(failure.map { .failed($0) } ?? .off)
    }

    // MARK: Stop

    /// Unmounts the drive and stops its server, in that order, and returns where it ended up: `off`, or `mounted` when the volume is in
    /// use and cannot be unmounted (the server keeps running, so nothing breaks, and `status.notice` says so; stop again to retry).
    /// A start that is still going is undone. This is never cut short by the cancellation of the caller.
    @discardableResult
    public func stop(reason: DriveStopReason = .user) async -> DriveState {
        while true {
            switch status.state {
            case .off, .failed:
                return status.state
            case .stopping:
                await transition?.value
                return status.state
            case .starting:
                transition?.cancel()
                await transition?.value
            case .mounted:
                let task = Task {
                    await self.performStop(reason: reason)
                    self.transition = nil
                }
                transition = task
                publish(.stopping)
                await task.value
                return status.state
            }
        }
    }

    private func performStop(reason: DriveStopReason) async {
        monitor?.cancel()
        monitor = nil
        // stop writing: what the server holds goes to the device before the volume goes
        if let server {
            _ = try? await timeout(env.timings.flush, "saving to the device") { try await server.flush() }
        }
        guard await unmountEscalation(force: reason == .forced) else {
            publish(.mounted(url), notice: Self.busyNotice)
            startMonitor()
            return
        }
        let lost = await finishTeardown(disarm: true)
        if lost {
            publish(.off, notice: "Some changes could not be written to the device.")
            return
        }
        switch reason {
        case .deviceGone: publish(.off, notice: "The device was disconnected, so its drive was unmounted.")
        case .ejected: publish(.off, notice: "The drive was ejected.")
        case .user, .forced, .appQuit: publish(.off)
        }
    }

    // MARK: Pieces

    /// `force` is for a volume nobody uses yet (a start that did not work) and for what the user confirmed. Anything else is plain, and
    /// is retried while what the server still holds goes down.
    private func unmountEscalation(force: Bool) async -> Bool {
        let server = server
        return await env.unmounter.unmount(mountPoint, force: force, pendingWrites: { server?.pendingWrites ?? 0 })
    }

    /// What is left to do once nothing is mounted: forget the mount point, stop the server, remove the folder, let go of the file
    /// system. Returns `true` when changes could not be written to the device.
    private func finishTeardown(disarm: Bool) async -> Bool {
        monitor?.cancel()
        monitor = nil
        if armed, disarm {
            await env.safetyNet.disarm(mountPoint: mountPoint)
            armed = false
        }
        var lost = false
        if let server {
            if server.pendingWrites > 0 {
                do {
                    try await timeout(env.timings.flush, "saving to the device") { try await server.flush() }
                } catch {
                    lost = true
                }
            }
            _ = try? await timeout(env.timings.serverStop, "stopping the file server") { await server.stop() }
            self.server = nil
        }
        if createdFolder, disarm {
            _ = env.folders.removeIfEmpty(mountPoint)
            createdFolder = false
        }
        if fileSystemHeld {
            await env.releaseFileSystem()
            fileSystemHeld = false
        }
        return lost
    }

    private func startMonitor() {
        monitor?.cancel()
        let interval = env.timings.monitorInterval
        guard interval > .zero else { return }
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                guard let clock = self?.env.clock else { return }
                do { try await clock.sleep(for: interval) } catch { return }
                guard let self else { return }
                await self.checkStillMounted()
            }
        }
    }

    /// Someone can unmount the volume behind our back (Eject in Finder): the server is then stopped too.
    private func checkStillMounted() async {
        guard status.state.isMounted, transition == nil else { return }
        let shown = try? await isShown(mountPoint)
        guard let shown, status.state.isMounted, transition == nil else { return }
        if shown { return }
        await stop(reason: .ejected)
    }

    private func publish(_ state: DriveState, notice: String? = nil) {
        let status = DriveMountStatus(state: state, notice: notice)
        box.withLock { $0 = status }
        report(status)
    }

    private func timeout<Value: Sendable>(_ limit: Duration, _ what: String,
                                          _ operation: @escaping @Sendable () async throws -> Value) async throws -> Value {
        try await DriveTimeout.run(limit, clock: env.clock, what, operation)
    }
}
