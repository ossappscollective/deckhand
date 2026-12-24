import AppKit
import DeckhandCore
import DriveAdb
import Foundation
import Observation

/// The one place the app puts devices on the Mac: a `DriveMountService` with its view model, and the Finder side behind it.
///
/// It follows the device list (a drive is unmounted when its device goes, but only after a list that was read, never after a failed
/// read that left the list empty), cleans up what an earlier run left before the first mount, and decides what quitting does when a
/// drive is in use.
@MainActor
@Observable
final class DriveController {
    let model: DriveViewModel
    /// Devices whose Finder location is being turned on or off.
    private(set) var finderBusy: Set<String> = []

    @ObservationIgnored private let service: DriveMountService
    @ObservationIgnored private let host: DriveProviderHost
    @ObservationIgnored private let list: DeviceListViewModel
    @ObservationIgnored private var started = false
    @ObservationIgnored private var cleanUp: Task<Void, Never>?
    /// The Mac is shutting down, restarting or logging out: nobody can answer a question, and the helper that Deckhand leaves behind
    /// unmounts what could not be unmounted.
    @ObservationIgnored private var systemIsLeaving = false
    @ObservationIgnored private var powerOffObserver: NSObjectProtocol?

    init(list: DeviceListViewModel) {
        let host = DriveProviderHost()
        let service = DriveMountService(
            backend: NFSDriveBackend(adbOptions: { Self.adbOptions() }),
            fileProviders: DriveProviderHostAdapter(host: host))
        self.host = host
        self.service = service
        self.list = list
        model = DriveViewModel(service: service)
    }

    // MARK: Launching

    /// Cleans up what an earlier run left, and starts following the devices and the drives. Safe to call more than once.
    func start() {
        guard !started else { return }
        started = true
        model.start()
        powerOffObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willPowerOffNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in self.systemIsLeaving = true }
        }
        let service = service
        cleanUp = Task { [weak self] in
            let report = await service.cleanUpStaleMounts()
            guard !report.busy.isEmpty else { return }
            // a question, so it must not hold the first mount up
            Task { @MainActor [weak self] in self?.tellStaleDrivesAreBusy(report.busy) }
        }
        watchDevices()
    }

    /// Looks at the device list each time it changes, and hands the devices over when the list is one that was read.
    private func watchDevices() {
        withObservationTracking {
            _ = list.androidDevices
            _ = list.physicalDevices
            _ = list.androidError
        } onChange: {
            // one change at a time: the observation is set up again each time, and the controller lives as long as the app
            Task { @MainActor in
                self.devicesChanged()
                self.watchDevices()
            }
        }
    }

    private func devicesChanged() {
        // a failed read keeps the last list (or, with no SDK, has none): neither says that a device is gone
        guard list.androidError == nil else { return }
        var seen: Set<String> = []
        let devices = (list.androidDevices + list.physicalDevices.filter { $0.platform == .android }).filter { seen.insert($0.id).inserted }
        Task { await model.devicesChanged(devices) }
    }

    // MARK: What the buttons do

    /// Whether the device can be put on the Mac: an Android emulator or phone that is up.
    func isSupported(_ device: Device) -> Bool { model.isSupported(device) }

    func status(for device: Device) -> DriveStatus { model.status(for: device) }

    /// Whether the device is on the Mac now, as a drive that is mounted or as a Finder location: what the tool's tile and the menus show.
    func isShown(on device: Device) -> Bool {
        let status = status(for: device)
        return status.drive.isMounted || status.finderLocation
    }

    /// Drives that are mounted now.
    var mountedCount: Int { model.statuses.values.filter { $0.drive.isMounted }.count }

    func mount(_ device: Device) async {
        start()
        await cleanUp?.value
        await model.mount(device)
    }

    func eject(_ device: Device) async {
        await model.unmount(device)
        await offerForceEject(of: [DriveDevice(device).serial])
    }

    /// Takes the drive off whatever is open on it. What the apps that use it have not saved is lost, so the buttons that call this ask
    /// first.
    func forceEject(_ device: Device) async {
        await service.unmount(serial: DriveDevice(device).serial, force: true)
    }

    /// Opens the drive in Finder (the Finder location when there is no drive).
    func openDrive(of device: Device) async {
        await model.openInFinder(serial: DriveDevice(device).serial)
    }

    /// Shows the drive's folder selected in its parent.
    func revealDrive(of device: Device) {
        model.revealMountPoint(serial: DriveDevice(device).serial)
    }

    /// Unmounts every drive (the Finder locations stay) and says which could not be, because something uses them.
    func ejectAll() async {
        let active = model.statuses.filter { $0.value.drive.isActive }.map(\.key)
        guard !active.isEmpty else { return }
        let service = service
        await withTaskGroup(of: Void.self) { group in
            for serial in active { group.addTask { await service.unmount(serial: serial) } }
        }
        await offerForceEject(of: active)
    }

    /// An eject is a plain unmount: a volume with open files stays mounted. This says so, and forces it only when the user says to:
    /// the files that are open lose what they have not saved.
    private func offerForceEject(of serials: [String]) async {
        let after = await service.statuses()
        let inUse = serials.filter { after[$0]?.drive.isMounted == true }
        guard !inUse.isEmpty else { return }
        let names = inUse.map { after[$0]?.mountPoint?.lastPathComponent ?? $0 }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = names.count == 1 ? "\(names[0]) is in use" : "\(names.count) drives are in use"
        alert.informativeText = "Close the files that use "
            + (names.count == 1 ? "it" : "them") + " (\(names.joined(separator: ", "))), then eject again. Deckhand keeps the drive until it can be ejected safely.\n\n"
            + "Force Eject takes it away now: what the apps that use it have not saved is lost."
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Force Eject")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        let service = service
        await withTaskGroup(of: Void.self) { group in
            for serial in inUse { group.addTask { await service.unmount(serial: serial, force: true) } }
        }
    }

    func setFinderLocation(_ enabled: Bool, for device: Device) async {
        let drive = DriveDevice(device)
        guard !finderBusy.contains(drive.serial) else { return }
        finderBusy.insert(drive.serial)
        defer { finderBusy.remove(drive.serial) }
        await model.setFinderLocation(enabled, for: device)
    }

    /// Opens the device's location in Finder (the folder in `~/Library/CloudStorage`), not the drive.
    func openFinderLocation(of device: Device) async {
        guard let url = await service.finderLocationURL(serial: DriveDevice(device).serial) else { return }
        NSWorkspace.shared.open(url)
    }

    // MARK: Quitting

    /// What the app does when asked to quit: unmounts everything, and when a drive is in use asks what to do. `false` keeps the app
    /// running.
    func prepareToQuit() async -> Bool {
        guard started else { return true }
        while true {
            let leaving = systemIsLeaving
            let report = await service.unmountAll(timeout: leaving ? .seconds(10) : .seconds(60))
            if report.isClean || leaving {
                await finishQuitting()
                return true
            }
            switch askAboutBusyDrives(report.stillMounted) {
            case .retry: continue
            case .quitAnyway:
                // the drive goes with the server still running: what is left to the helper is a volume without one
                _ = await service.unmountAll(timeout: .seconds(30), force: true)
                await finishQuitting()
                return true
            case .stay: return false
            }
        }
    }

    /// A signal (`kill`, a closed terminal) ends the app: the drives are unmounted if that can be done quickly, and the app goes
    /// either way, because it was told to.
    func stopForSignal() async {
        guard started else { return }
        _ = await service.unmountAll(timeout: .seconds(15))
        await finishQuitting()
    }

    /// The app is going: nothing is mounted from now on, and a mount that was still starting is taken down again.
    private func finishQuitting() async {
        _ = await service.commitToQuit()
        await host.shutdown()
    }

    private enum BusyAnswer { case retry, quitAnyway, stay }

    private func askAboutBusyDrives(_ drives: [DriveDevice]) -> BusyAnswer {
        let names = drives.map(\.name).joined(separator: ", ")
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = drives.count == 1 ? "\(names) is in use" : "\(drives.count) drives are in use"
        alert.informativeText = "Deckhand cannot eject \(names) while files on it are open, so it has not quit. Close the files that use "
            + (drives.count == 1 ? "it" : "them") + " and choose Retry.\n\n"
            + "Quit Anyway forces the drive off first: what the apps that use it have not saved is lost. If even that fails, the drive is left "
            + "without its server, the Mac can freeze for a while when something reads it, and a helper that Deckhand leaves behind unmounts it as soon as it can."
        alert.addButton(withTitle: "Retry")
        alert.addButton(withTitle: "Don't Quit")
        alert.addButton(withTitle: "Quit Anyway")
        NSApp.activate(ignoringOtherApps: true)
        switch alert.runModal() {
        case .alertFirstButtonReturn: return .retry
        case .alertThirdButtonReturn: return .quitAnyway
        default: return .stay
        }
    }

    private func tellStaleDrivesAreBusy(_ mountPoints: [String]) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = mountPoints.count == 1 ? "A drive from an earlier run is still mounted" : "Drives from an earlier run are still mounted"
        alert.informativeText = mountPoints.joined(separator: "\n")
            + "\n\nDeckhand could not eject "
            + (mountPoints.count == 1 ? "it" : "them") + " because files on it are open. Close those files and eject it in Finder."
        alert.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    // MARK: adb

    /// The adb server is on its usual port; when it is not running it is started with the adb of the SDK that Deckhand uses.
    private nonisolated static func adbOptions() -> AdbOptions {
        var options = AdbOptions()
        if let adb = Preferences.locateSDK()?.adbPath {
            options.startServer = { startAdbServer(adb) }
        }
        return options
    }

    private nonisolated static func startAdbServer(_ adb: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: adb)
        process.arguments = ["start-server"]
        // the server it starts must not hold a pipe of ours open
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return }
        let deadline = Date().addingTimeInterval(20)
        while process.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        if process.isRunning { process.terminate() }
    }
}
