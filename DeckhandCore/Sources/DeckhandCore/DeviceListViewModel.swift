import Foundation
import Observation

@MainActor
@Observable
public final class DeviceListViewModel {
    public private(set) var iosDevices: [Device] = []
    public private(set) var androidDevices: [Device] = []
    public private(set) var iosError: String?
    public private(set) var androidError: String?
    public private(set) var physicalDevices: [Device] = []
    public private(set) var physicalError: String?
    public private(set) var busyDeviceIds: Set<String> = []
    private var busyActions: [String: DeviceAction] = [:]

    /// What is being done to `device` now, for a progress over its screen.
    public func busyAction(for device: Device) -> DeviceAction? { busyActions[device.id] }
    public private(set) var rowErrors: [String: String] = [:]

    /// Simulators and emulators that are up. Attached phones are always "running", so they do not count.
    public var runningDevices: [Device] { (iosDevices + androidDevices).filter { $0.state == .running } }
    public var bootingDevices: [Device] { (iosDevices + androidDevices).filter { $0.state == .booting } }

    private let simulatorService: SimulatorService
    private let runner: any ShellRunner
    private let locateSDK: @Sendable () -> AndroidSDK?
    private let launchOptions: @Sendable () -> AndroidLaunchOptions
    private let cameraSetup: @Sendable (String) -> AndroidCameraSetup
    private let showPhysicalDevices: @Sendable () -> Bool
    private let locateBaguette: @Sendable () -> String?
    private let physicalIOSInterval: Duration
    private var physicalIOSCache: (at: ContinuousClock.Instant, devices: [Device])?
    private let bootTimeout: Duration
    private let now: @Sendable () -> ContinuousClock.Instant
    private var bootDeadlines: [String: ContinuousClock.Instant] = [:]
    private let listDeadline: Duration
    private let actionDeadline: Duration
    /// The reload that is running, and the one waiting for it. A third caller joins the waiting one, so a slow
    /// reload never piles up a queue of them.
    private var reloading: Task<Void, Never>?
    private var reloadWaiting: Task<Void, Never>?

    public init(runner: any ShellRunner = ProcessShellRunner(),
                bootTimeout: Duration = .seconds(60),
                now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
                launchOptions: @escaping @Sendable () -> AndroidLaunchOptions = { AndroidLaunchOptions() },
                cameraSetup: @escaping @Sendable (String) -> AndroidCameraSetup = { _ in AndroidCameraSetup() },
                showPhysicalDevices: @escaping @Sendable () -> Bool = { false },
                locateBaguette: @escaping @Sendable () -> String? = { nil },
                physicalIOSInterval: Duration = .seconds(15),
                listDeadline: Duration = .seconds(20),
                actionDeadline: Duration = .seconds(120),
                locateSDK: @escaping @Sendable () -> AndroidSDK?) {
        self.runner = runner
        self.simulatorService = SimulatorService(runner: runner)
        self.bootTimeout = bootTimeout
        self.now = now
        self.launchOptions = launchOptions
        self.cameraSetup = cameraSetup
        self.showPhysicalDevices = showPhysicalDevices
        self.locateBaguette = locateBaguette
        self.physicalIOSInterval = physicalIOSInterval
        self.listDeadline = listDeadline
        self.actionDeadline = actionDeadline
        self.locateSDK = locateSDK
    }

    public func device(id: String) -> Device? {
        (iosDevices + androidDevices + physicalDevices).first { $0.id == id }
    }

    /// Reads the device lists again. A reload that is already running began before this call, so one more follows it.
    public func refresh() async {
        if let reloadWaiting { return await reloadWaiting.value }
        guard let running = reloading else { return await startReload().value }
        let next = Task { @MainActor in
            await running.value
            self.reloadWaiting = nil
            await self.startReload().value
        }
        reloadWaiting = next
        await next.value
    }

    private func startReload() -> Task<Void, Never> {
        let task = Task { @MainActor in
            await self.reload()
            self.reloading = nil
        }
        reloading = task
        return task
    }

    private func reload() async {
        async let ios = loadIOS()
        async let android = loadAndroid()
        async let physical = loadPhysical()
        let iosResult = await ios
        let androidResult = await android
        (physicalDevices, physicalError) = await physical
        pruneBootDeadlines(presentIds: Set(iosResult.0.map(\.id)).union(androidResult.0.map(\.id)))
        (iosDevices, iosError) = (overlayBooting(iosResult.0), iosResult.1)
        (androidDevices, androidError) = (overlayBooting(androidResult.0), androidResult.1)
    }

    public func perform(_ action: DeviceAction, on device: Device) async {
        busyDeviceIds.insert(device.id)
        busyActions[device.id] = action
        rowErrors[device.id] = nil
        do {
            try await withDeadline(actionDeadline, "\(device.name)") { try await self.execute(action, on: device) }
            if expectsBoot(action, device) {
                bootDeadlines[device.id] = now() + bootTimeout
            } else {
                bootDeadlines[device.id] = nil
            }
        } catch {
            rowErrors[device.id] = friendlyMessage(error)
        }
        // the list is up to date before the device stops being busy, so a stopped device is not shown as running for a moment
        await refresh()
        busyDeviceIds.remove(device.id)
        busyActions[device.id] = nil
    }

    private func loadPhysical() async -> ([Device], String?) {
        guard showPhysicalDevices() else { return ([], nil) }
        let service = PhysicalDeviceService(runner: runner)
        let deadline = listDeadline
        var devices: [Device] = []
        var errors: [String] = []

        if let sdk = locateSDK() {
            do {
                devices += try await withDeadline(deadline, "adb devices") { try await service.listAndroid(sdk: sdk) }
            } catch {
                errors.append(friendlyMessage(error))
                devices += physicalDevices.filter { $0.platform == .android }
            }
        }
        if let cache = physicalIOSCache, now() < cache.at + physicalIOSInterval {
            devices += cache.devices
        } else {
            var ios: [Device] = []
            var failed = false
            do {
                ios = try await withDeadline(deadline, "devicectl") { try await service.listIOS() }
            } catch {
                errors.append(friendlyMessage(error))
                ios = physicalIOSCache?.devices ?? []
                failed = true
            }
            // a phone Baguette sees and devicectl does not still gets touched and mirrored through Baguette
            if let baguette = locateBaguette() {
                let known = Set(ios.map(\.id)).union(devices.map(\.id))
                let seen = (try? await withDeadline(deadline, "baguette list") { await service.listIOSWithBaguette(baguette) }) ?? []
                ios += seen.filter { !known.contains($0.id) }
            }
            if !failed { physicalIOSCache = (now(), ios) }
            devices += ios
        }
        return (devices, errors.first)
    }

    private func loadIOS() async -> ([Device], String?) {
        let service = simulatorService
        do {
            return (try await withDeadline(listDeadline, "simctl") { try await service.listDevices() }, nil)
        } catch {
            return (iosDevices, friendlyMessage(error))
        }
    }

    private func loadAndroid() async -> ([Device], String?) {
        guard let sdk = locateSDK(), let service = emulatorService() else {
            return ([], AndroidSDK.notFound)
        }
        do {
            return (try await withDeadline(listDeadline, "adb") { try await service.listDevices() }, nil)
        } catch {
            // adb alone (no emulator installed) is a setup for phones: there are no virtual devices, and that is not an error
            if !sdk.hasEmulator { return ([], nil) }
            return (androidDevices, friendlyMessage(error))
        }
    }

    /// Ends the Wi-Fi connection of an Android phone; a phone on a cable has none to end.
    public func disconnect(_ device: Device) async {
        busyDeviceIds.insert(device.id)
        rowErrors[device.id] = nil
        do {
            guard device.isWireless, let serial = device.serial else {
                throw ShellError(command: "adb disconnect", exitCode: 1, stderr: "\(device.name) is not connected over Wi-Fi")
            }
            guard let sdk = locateSDK() else {
                throw ShellError(command: "adb disconnect", exitCode: 1, stderr: AndroidSDK.notFound)
            }
            try await withDeadline(actionDeadline, "disconnect \(device.name)") {
                try await PhysicalDeviceService(runner: self.runner).disconnectAndroid(serial: serial, sdk: sdk)
            }
        } catch {
            rowErrors[device.id] = friendlyMessage(error)
        }
        await refresh()
        busyDeviceIds.remove(device.id)
    }

    private func execute(_ action: DeviceAction, on device: Device) async throws {
        guard !device.isPhysical else {
            throw ShellError(command: "device", exitCode: 1, stderr: "Physical devices can't be started or stopped from here")
        }
        switch device.platform {
        case .ios: try await executeIOS(action, on: device)
        case .android: try await executeAndroid(action, on: device)
        }
    }

    private func executeIOS(_ action: DeviceAction, on device: Device) async throws {
        switch action {
        case .start, .startWithAlternateAudio: try await simulatorService.boot(device.id)
        case .startHeadless: try await simulatorService.boot(device.id, showsWindow: false)
        case .stop: try await simulatorService.shutdown(device.id)
        case .restart: try await simulatorService.restart(device)
        case .coldBoot: try await simulatorService.coldBoot(device)
        case .erase: try await simulatorService.erase(device)
        }
    }

    private func executeAndroid(_ action: DeviceAction, on device: Device) async throws {
        guard let service = emulatorService() else {
            throw ShellError(command: "android", exitCode: 1, stderr: AndroidSDK.notFound)
        }
        switch action {
        case .start: try await service.start(device.name)
        case .startWithAlternateAudio: try await service.start(device.name, muteAudio: !launchOptions().muteAudio)
        case .startHeadless: try await service.start(device.name, extraArguments: ["-no-window"])
        case .stop: try await service.stop(serial: try serial(of: device))
        case .restart: try await service.restart(device)
        case .coldBoot: try await service.coldBoot(device)
        case .erase: try await service.wipe(device)
        }
    }

    private func serial(of device: Device) throws -> String {
        guard let serial = device.serial else {
            throw ShellError(command: "adb emu kill", exitCode: 1,
                             stderr: "\(device.name) is not running")
        }
        return serial
    }

    private func expectsBoot(_ action: DeviceAction, _ device: Device) -> Bool {
        switch action {
        case .start, .startWithAlternateAudio, .startHeadless, .restart, .coldBoot: true
        case .erase: device.platform == .android
        case .stop: false
        }
    }

    private func pruneBootDeadlines(presentIds: Set<String>) {
        let currentTime = now()
        bootDeadlines = bootDeadlines.filter { id, deadline in
            presentIds.contains(id) && currentTime < deadline
        }
    }

    private func overlayBooting(_ devices: [Device]) -> [Device] {
        devices.map { device in
            guard bootDeadlines[device.id] != nil else { return device }
            guard device.state == .stopped else {
                bootDeadlines[device.id] = nil
                return device
            }
            return device.withState(.booting)
        }
    }

    /// Whether an emulator runs without a window, so that starting it again does not open one.
    public func runsWithoutWindow(_ emulator: Device) async -> Bool {
        guard emulator.platform == .android, let service = emulatorService() else { return false }
        return await service.runsWithoutWindow(emulator)
    }

    private func emulatorService() -> EmulatorService? {
        locateSDK().map { EmulatorService(runner: runner, sdk: $0, launchOptions: launchOptions(), cameraSetup: cameraSetup,
                        launchDNS: { [runner] in await NetworkRepair.launchDNSServers(runner: runner) }) }
    }

    private func friendlyMessage(_ error: Error) -> String {
        guard let shellError = error as? ShellError else { return error.localizedDescription }
        return shellError.stderr.isEmpty ? "Command failed (exit \(shellError.exitCode))" : shellError.stderr
    }
}
