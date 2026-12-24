import AppKit
import Foundation
import Observation

/// Opens things in Finder. The app's is `NSWorkspace`; a test supplies its own.
@MainActor
public protocol DriveFinderOpening {
    func open(_ url: URL)
    /// Shows `url` selected in its folder.
    func reveal(_ url: URL)
}

@MainActor
public struct WorkspaceFinder: DriveFinderOpening {
    public init() {}

    public func open(_ url: URL) { NSWorkspace.shared.open(url) }
    public func reveal(_ url: URL) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
}

/// What the views show of the drives and Finder locations, and what the buttons do.
///
/// Call `start()` once: it follows the service's status for as long as the model lives. The intents never throw; what went wrong is in
/// the device's `DriveStatus` (`driveNotice`, `deviceNotice`, `finderError`).
@MainActor
@Observable
public final class DriveViewModel {
    public private(set) var statuses: [String: DriveStatus] = [:]
    /// Used from the next mount on. Saved when it changes.
    public var settings: DriveSettings {
        didSet {
            guard settings != oldValue else { return }
            saveSettings(settings)
        }
    }

    @ObservationIgnored private let service: DriveMountService
    @ObservationIgnored private let finder: any DriveFinderOpening
    @ObservationIgnored private let saveSettings: (DriveSettings) -> Void
    @ObservationIgnored private let pollInterval: Duration
    @ObservationIgnored private var listener: Task<Void, Never>?
    @ObservationIgnored private var poller: Task<Void, Never>?

    /// - Parameters:
    ///   - settings: what is stored (see `DriveSettingsStore`); `saveSettings` is called with each change.
    ///   - pollInterval: how often the pending writes of mounted drives are looked at (never when `.zero`).
    public init(service: DriveMountService, settings: DriveSettings = DriveSettingsStore().load(),
                finder: any DriveFinderOpening = WorkspaceFinder(), pollInterval: Duration = .seconds(1),
                saveSettings: @escaping (DriveSettings) -> Void = { DriveSettingsStore().save($0) }) {
        self.service = service
        self.settings = settings
        self.finder = finder
        self.pollInterval = pollInterval
        self.saveSettings = saveSettings
    }

    /// Starts following the service, for as long as the model lives. Safe to call more than once.
    public func start() {
        guard listener == nil else { return }
        let events = service.events()
        listener = Task { [weak self] in
            for await event in events {
                guard let self else { return }
                self.statuses[event.serial] = event.status
            }
        }
        guard pollInterval > .zero else { return }
        let service = service, interval = pollInterval
        poller = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard let self else { return }
                if self.statuses.values.contains(where: { $0.drive.isMounted }) { await service.refreshPendingWrites() }
            }
        }
    }

    public func status(for device: Device) -> DriveStatus {
        statuses[DriveDevice(device).serial] ?? DriveStatus()
    }

    public func status(forSerial serial: String) -> DriveStatus {
        statuses[serial] ?? DriveStatus()
    }

    /// Whether a device can be a drive or a Finder location at all (an Android device that is up).
    public func isSupported(_ device: Device) -> Bool { DriveDevice.isAvailable(device) }

    // MARK: Intents

    public func mount(_ device: Device) async {
        await service.mount(DriveDevice(device))
    }

    public func unmount(_ device: Device) async {
        await service.unmount(serial: DriveDevice(device).serial)
    }

    public func unmount(serial: String) async {
        await service.unmount(serial: serial)
    }

    /// Shows the device in Finder as a location, or removes it. When it cannot be shown, `finderError` says why.
    public func setFinderLocation(_ enabled: Bool, for device: Device) async {
        await service.setFinderLocation(enabled: enabled, for: DriveDevice(device))
    }

    /// Opens the drive in Finder, or the Finder location when there is no drive.
    public func openInFinder(serial: String) async {
        let status = statuses[serial] ?? DriveStatus()
        if status.drive.isMounted, let mountPoint = status.mountPoint {
            finder.open(mountPoint)
        } else if status.finderLocation, let url = await service.finderLocationURL(serial: serial) {
            finder.open(url)
        }
    }

    /// Shows the mount point of the drive selected in its folder.
    public func revealMountPoint(serial: String) {
        guard let mountPoint = statuses[serial]?.mountPoint else { return }
        finder.reveal(mountPoint)
    }

    /// Call with each list of devices that was read (see `DriveMountService.reconcile`).
    public func devicesChanged(_ devices: [Device]) async {
        await service.reconcile(devices: devices)
    }
}
