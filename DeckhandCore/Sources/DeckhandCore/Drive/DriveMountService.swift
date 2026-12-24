import DriveKit
import Foundation

/// Finder locations (File Provider domains), as the app's `DriveProviderHost` provides them. The service hands it the device's file
/// system, which is the one a drive of the same device is served from.
public protocol FileProviderDomainManaging: Sendable {
    /// Shows the device in Finder, served from `fileSystem` below `rootPath`.
    func addDevice(serial: String, name: String, fileSystem: any DeviceFileSystem, rootPath: String, readOnly: Bool) async throws
    func removeDevice(serial: String) async
    /// Where the location is on disk (under `~/Library/CloudStorage`), when it is shown.
    func userVisibleURL(forSerial serial: String) async -> URL?
}

/// What is still mounted when the app is about to quit.
public struct DriveQuitReport: Equatable, Sendable {
    /// Drives that could not be unmounted (a file is open on them): the app should not quit, or the user should know that the volume is lost.
    public var stillMounted: [DriveDevice] = []
    public var isClean: Bool { stillMounted.isEmpty }
}

/// What `cleanUpStaleMounts()` did, by mount point.
public struct DriveCleanupReport: Equatable, Sendable {
    public var unmounted: [String] = []
    public var removedFolders: [String] = []
    /// Left alone: a Deckhand still runs the server, or the mount is not the one that was recorded.
    public var skipped: [String] = []
    /// Could not be unmounted.
    public var busy: [String] = []
}

/// All the drives and Finder locations, by device serial.
///
/// What the app has to do: `cleanUpStaleMounts()` at launch, `reconcile(devices:)` each time the device list is read, and
/// `unmountAll(timeout:)` when it quits (and look at what it returns).
public actor DriveMountService {
    private enum Surface: Hashable { case drive, finder }

    private struct SharedFileSystem {
        var handle: DriveFileSystemHandle
        var surfaces: Set<Surface>
        /// What it was made with: a second surface needs the same.
        var settings: DriveSettings
    }

    /// Said next to a drive that stays up although its device is not answering.
    static let waitingNotice = "The device is not answering. Changes not yet saved stay here until it comes back."

    private let settings: @Sendable () -> DriveSettings
    private let backend: any DriveBackend
    private let runner: any DriveMountRunner
    private let folders: any DriveFolders
    private let safetyNet: DriveSafetyNet
    private let clock: any DriveClock
    private let timings: DriveTimings
    private let board = DriveStatusBoard()

    private let fileProviders: (any FileProviderDomainManaging)?
    private var mounts: [String: DriveMount] = [:]
    private var fileSystems: [String: SharedFileSystem] = [:]
    private var finderDevices: Set<String> = []
    private var finderQueue: [String: Task<Void, Never>] = [:]
    /// How many `unmountAll` run now.
    private var quittingRuns = 0
    /// The app has decided to quit (see `commitToQuit`): nothing is mounted any more, for good.
    private var committedToQuit = false
    /// Consecutive device lists that lack a serial (or show it as not up).
    private var missingLists: [String: Int] = [:]
    private var quitting: Bool { quittingRuns > 0 || committedToQuit }

    public init(settings: @escaping @Sendable () -> DriveSettings = { DriveSettingsStore().load() },
                backend: any DriveBackend = NFSDriveBackend(),
                runner: any DriveMountRunner = SystemDriveMountRunner(),
                folders: any DriveFolders = SystemDriveFolders(),
                safetyNet: DriveSafetyNet = DriveSafetyNet(),
                clock: any DriveClock = SystemDriveClock(),
                timings: DriveTimings = DriveTimings(),
                fileProviders: (any FileProviderDomainManaging)? = nil) {
        self.settings = settings
        self.backend = backend
        self.runner = runner
        self.folders = folders
        self.safetyNet = safetyNet
        self.clock = clock
        self.timings = timings
        self.fileProviders = fileProviders
    }

    // MARK: Status

    public func status(of serial: String) -> DriveStatus { board.status(of: serial) }

    public func statuses() -> [String: DriveStatus] { board.all() }

    /// The current status of every device, then every change.
    public nonisolated func events() -> AsyncStream<DriveEvent> { board.events() }

    /// Looks at what each mounted drive has not written to the device yet, and updates the status.
    public func refreshPendingWrites() async {
        for (serial, mount) in mounts where mount.status.state.isMounted {
            let pending = await mount.pendingWrites()
            board.update(serial) { $0.pendingWrites = pending }
        }
    }

    // MARK: Drives

    /// Mounts the device as a drive and returns its status (`mounted`, or `failed` with the reason). Calling it again while the drive is
    /// starting or mounted changes nothing.
    @discardableResult
    public func mount(_ device: DriveDevice) async -> DriveStatus {
        let serial = device.serial
        if quitting {
            return fail(serial, DriveMountError.unavailable("Deckhand is quitting").localizedDescription)
        }
        if let existing = mounts[serial], existing.status.state.isActive {
            await existing.start()
            return board.status(of: serial)
        }
        let settings = settings()
        let systemMounts = await runner.loopbackMounts()
        // the app can have started to quit while the mounts were read: nothing may be mounted after `unmountAll` looked
        if quitting {
            return fail(serial, DriveMountError.unavailable("Deckhand is quitting").localizedDescription)
        }
        // nothing is awaited from here to the reservation: two devices with the same name get two mount points
        if let existing = mounts[serial], existing.status.state.isActive {
            await existing.start()
            return board.status(of: serial)
        }
        let mountPoint: String
        do {
            let base = try DriveMountPoints.baseFolder(for: settings, folders: folders)
            mountPoint = try DriveMountPoints.choose(
                deviceName: device.name, base: base, reserved: mounts.values.filter { $0.status.state.isActive }.map(\.mountPoint),
                mounted: systemMounts.map(\.mountPoint), folders: folders)
        } catch {
            return fail(serial, error.localizedDescription)
        }
        let mount = makeMount(device, mountPoint: mountPoint, settings: settings)
        mounts[serial] = mount
        board.update(serial) {
            $0.mountPoint = URL(fileURLWithPath: mountPoint, isDirectory: true)
            $0.drive = .starting
            $0.driveNotice = nil
        }
        await mount.start()
        // `unmountAll` did not see this mount when it looked (it was not started yet): it does not outlive the quit
        if quitting { await mount.stop(reason: .appQuit) }
        return board.status(of: serial)
    }

    /// Unmounts the drive. When the volume is in use it stays mounted (`status.driveNotice` says why) and nothing is stopped: files that are
    /// open on it keep it. `force` (what the user confirms after that) takes it off whatever is open on it.
    @discardableResult
    public func unmount(serial: String, force: Bool = false) async -> DriveStatus {
        await mounts[serial]?.stop(reason: force ? .forced : .user)
        return board.status(of: serial)
    }

    private func fail(_ serial: String, _ message: String) -> DriveStatus {
        board.update(serial) {
            $0.drive = .failed(message)
            $0.driveNotice = message
            $0.mountPoint = nil
        }
        return board.status(of: serial)
    }

    private func makeMount(_ device: DriveDevice, mountPoint: String, settings: DriveSettings) -> DriveMount {
        let backend = backend
        let board = board
        let serial = device.serial
        let environment = DriveMountEnvironment(
            runner: runner, folders: folders, safetyNet: safetyNet, clock: clock, timings: timings,
            makeServer: { backend.makeServer(fileSystem: $0, settings: settings, displayName: device.name) },
            acquireFileSystem: { try await self.acquireFileSystem(for: device, surface: .drive, settings: settings) },
            releaseFileSystem: { await self.releaseFileSystem(serial: serial, surface: .drive) })
        return DriveMount(device: device, mountPoint: mountPoint, settings: settings, environment: environment) { status in
            board.update(serial) { current in
                current.drive = status.state
                switch status.state {
                case .off:
                    current.mountPoint = nil
                    current.pendingWrites = 0
                    current.deviceNotice = nil
                    current.driveNotice = status.notice
                case .failed(let message):
                    current.mountPoint = nil
                    current.pendingWrites = 0
                    current.deviceNotice = nil
                    current.driveNotice = message
                case .starting, .mounted, .stopping:
                    current.mountPoint = URL(fileURLWithPath: mountPoint, isDirectory: true)
                    current.driveNotice = status.notice
                }
            }
        }
    }

    // MARK: Shared file system

    /// One file system (and cache) per device, whichever of the drive and the Finder location uses it. It is made with the settings of
    /// the first one: a second surface with other settings for the same folder or caches is refused, not served by a file system that
    /// starts somewhere else (it would refuse every path outside its own folder).
    private func acquireFileSystem(for device: DriveDevice, surface: Surface, settings: DriveSettings) throws -> any DeviceFileSystem {
        if var shared = fileSystems[device.serial] {
            let used = shared.settings
            guard used.deviceRoot == settings.deviceRoot, used.fileCacheMegabytes == settings.fileCacheMegabytes,
                  used.maxCachedItems == settings.maxCachedItems else {
                let other = surface == .drive ? "Finder location" : "drive"
                throw DriveMountError.unavailable(
                    "The \(other) starts at \(used.deviceRoot) and the settings are different now. Turn the \(other) off, then try again.")
            }
            shared.surfaces.insert(surface)
            fileSystems[device.serial] = shared
            return shared.handle.fileSystem
        }
        let handle = backend.makeFileSystem(for: device, settings: settings)
        fileSystems[device.serial] = SharedFileSystem(handle: handle, surfaces: [surface], settings: settings)
        return handle.fileSystem
    }

    private func releaseFileSystem(serial: String, surface: Surface) async {
        guard var shared = fileSystems[serial] else { return }
        shared.surfaces.remove(surface)
        if shared.surfaces.isEmpty {
            fileSystems[serial] = nil
            await shared.handle.close()
        } else {
            fileSystems[serial] = shared
        }
    }

    // MARK: Finder locations

    /// Shows the device in Finder as a location (or removes it). The location and the drive of a device use the same file system.
    @discardableResult
    public func setFinderLocation(enabled: Bool, for device: DriveDevice) async -> DriveStatus {
        let serial = device.serial
        let previous = finderQueue[serial]
        let task = Task {
            await previous?.value
            if enabled {
                await self.addFinderLocation(device)
            } else {
                await self.removeFinderLocation(serial: serial)
            }
        }
        finderQueue[serial] = task
        await task.value
        return board.status(of: serial)
    }

    /// Where the Finder location of a device is on disk.
    public func finderLocationURL(serial: String) async -> URL? {
        guard finderDevices.contains(serial) else { return nil }
        return await fileProviders?.userVisibleURL(forSerial: serial)
    }

    private func addFinderLocation(_ device: DriveDevice) async {
        let serial = device.serial
        guard !finderDevices.contains(serial) else { return }
        board.update(serial) { $0.finderError = nil }
        guard let manager = fileProviders else {
            board.update(serial) { $0.finderError = "Finder locations are not available" }
            return
        }
        if quitting {
            board.update(serial) { $0.finderError = "Deckhand is quitting" }
            return
        }
        let settings = settings()
        let fileSystem: any DeviceFileSystem
        do {
            fileSystem = try acquireFileSystem(for: device, surface: .finder, settings: settings)
        } catch {
            board.update(serial) { $0.finderError = error.localizedDescription }
            return
        }
        do {
            try await manager.addDevice(serial: serial, name: device.name, fileSystem: fileSystem, rootPath: settings.deviceRoot,
                                        readOnly: settings.readOnly)
            finderDevices.insert(serial)
            board.update(serial) {
                $0.finderLocation = true
                $0.finderError = nil
            }
        } catch {
            await releaseFileSystem(serial: serial, surface: .finder)
            board.update(serial) { $0.finderError = error.localizedDescription }
            return
        }
        // the app began to quit while the location was being added (`unmountAll` did not know it): it goes with the rest
        if quitting { await removeFinderLocation(serial: serial) }
    }

    private func removeFinderLocation(serial: String) async {
        board.update(serial) { $0.finderError = nil }
        guard finderDevices.remove(serial) != nil else { return }
        await fileProviders?.removeDevice(serial: serial)
        await releaseFileSystem(serial: serial, surface: .finder)
        board.update(serial) { $0.finderLocation = false }
    }

    // MARK: Devices coming and going

    /// Stops what belongs to devices that are no longer there: the drive is unmounted first (and then the server stopped), and the Finder
    /// location removed. Call it with every list of devices that was read successfully (not with the empty list a failed read gives).
    ///
    /// A device is gone only after `timings.deviceGoneLists` lists in a row without it (or with it not up): one list that lacks a phone
    /// that went offline for a moment (the Mac woke up, adb restarted) must not take its drive down. A phone that is still listed but
    /// does not answer keeps its drive for as long as there are writes it has not received: they go to it when it comes back.
    public func reconcile(devices: [Device]) async {
        let available = Set(devices.filter(DriveDevice.isAvailable).map { DriveDevice($0).serial })
        let listed = Set(devices.filter { $0.platform == .android }.map { DriveDevice($0).serial })
        let known = Set(mounts.filter { $0.value.status.state.isActive }.keys).union(finderDevices)
        for serial in missingLists.keys where !known.contains(serial) || available.contains(serial) { missingLists[serial] = nil }
        for serial in known where !available.contains(serial) { missingLists[serial, default: 0] += 1 }
        for serial in known.intersection(available) where board.status(of: serial).deviceNotice != nil {
            board.update(serial) { $0.deviceNotice = nil }
        }
        let threshold = max(1, timings.deviceGoneLists)
        var gone: [DriveMount] = []
        for (serial, mount) in mounts where mount.status.state.isActive && !available.contains(serial) {
            guard missingLists[serial, default: 0] >= threshold else { continue }
            if listed.contains(serial), await mount.pendingWrites() > 0 {
                board.update(serial) { $0.deviceNotice = Self.waitingNotice }
                continue
            }
            gone.append(mount)
        }
        let goneLocations = finderDevices.filter { !available.contains($0) && missingLists[$0, default: 0] >= threshold }
        await withTaskGroup(of: Void.self) { group in
            for mount in gone { group.addTask { await mount.stop(reason: .deviceGone) } }
            for serial in goneLocations {
                group.addTask {
                    await self.setFinderLocation(enabled: false, for: DriveDevice(serial: serial, name: serial))
                }
            }
        }
    }

    // MARK: Quitting and launching

    /// Unmounts every drive and removes every Finder location, in `timeout` at the most. A drive that cannot be unmounted is still served
    /// (and still watched), and is in the report: quitting with it mounted is what the safety net is for, but the user should be asked.
    public func unmountAll(timeout: Duration = .seconds(60), force: Bool = false) async -> DriveQuitReport {
        quittingRuns += 1
        defer { quittingRuns -= 1 }
        let active = mounts.values.filter { $0.status.state.isActive }
        let locations = Array(finderDevices)
        _ = try? await DriveTimeout.run(timeout, clock: clock, "unmounting the drives") {
            await withTaskGroup(of: Void.self) { group in
                for mount in active { group.addTask { await mount.stop(reason: force ? .forced : .appQuit) } }
                for serial in locations {
                    group.addTask { await self.setFinderLocation(enabled: false, for: DriveDevice(serial: serial, name: serial)) }
                }
            }
        }
        let remaining = mounts.values.filter { $0.status.state.isActive }.map(\.device)
        if remaining.isEmpty { await safetyNet.shutdown() }
        return DriveQuitReport(stillMounted: remaining)
    }

    /// The app is going to quit, whatever happens next (the user said so, or the Mac is shutting down): from here nothing is mounted,
    /// and a drive that a `mount` was still starting is taken down again. Call it before answering "yes, quit", after `unmountAll`.
    public func commitToQuit(timeout: Duration = .seconds(10)) async -> DriveQuitReport {
        committedToQuit = true
        return await unmountAll(timeout: timeout)
    }

    /// Unmounts what an earlier run left mounted: only mount points recorded in `drives.json` that are still NFS mounts from `127.0.0.1`
    /// and whose server is gone. Any other mount is left alone, and so is one that a Deckhand which runs still serves. Empty folders that
    /// the earlier run made go too.
    @discardableResult
    public func cleanUpStaleMounts() async -> DriveCleanupReport {
        var report = DriveCleanupReport()
        let entries = await safetyNet.inheritedEntries()
        guard !entries.isEmpty else { return report }
        let volumes = await runner.loopbackMounts()
        let unmounter = DriveUnmounter(runner: runner, clock: clock, timings: timings)
        for entry in entries {
            guard volumes.contains(where: { DriveMountPoints.same($0.mountPoint, entry.mountPoint) }) else {
                // a Deckhand that runs may be about to mount it (between recording it and the end of `mount_nfs`): its folder and its
                // line stay
                if await runner.serverIsAlive(pid: entry.pid, port: entry.port) {
                    report.skipped.append(entry.mountPoint)
                    continue
                }
                // nothing is mounted: a folder that is left over, and a line in the registry that is not true any more
                if entry.createdFolder, folders.state(of: entry.mountPoint) == .emptyFolder, folders.removeIfEmpty(entry.mountPoint) {
                    report.removedFolders.append(entry.mountPoint)
                }
                await safetyNet.disarm(mountPoint: entry.mountPoint)
                continue
            }
            let actual = await runner.port(ofMountAt: entry.mountPoint)
            if let actual, actual != entry.port {
                // the mount is not the one that was recorded: it is not ours to touch
                report.skipped.append(entry.mountPoint)
                await safetyNet.disarm(mountPoint: entry.mountPoint)
                continue
            }
            if await runner.serverIsAlive(pid: entry.pid, port: actual ?? entry.port) {
                report.skipped.append(entry.mountPoint)
                continue
            }
            guard await unmounter.unmount(entry.mountPoint) else {
                report.busy.append(entry.mountPoint)
                continue
            }
            report.unmounted.append(entry.mountPoint)
            if entry.createdFolder, folders.removeIfEmpty(entry.mountPoint) { report.removedFolders.append(entry.mountPoint) }
            await safetyNet.disarm(mountPoint: entry.mountPoint)
        }
        return report
    }
}
