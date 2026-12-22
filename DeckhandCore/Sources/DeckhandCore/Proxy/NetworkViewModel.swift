import Foundation
import Observation

/// What is wrong with the network of an emulator, for the banner over it.
public enum EmulatorNetworkIssue: Equatable, Sendable {
    case broken(EmulatorNetworkHealth)
    case repairing
    /// The repair is not possible while the emulator runs, or did not work: starting it again is what is left.
    case needsRestart(String)
    /// Mobile data works and the Wi-Fi does not: not joined, or joined without an address. Joining it by name is the offer.
    case wifi(EmulatorWifiHealth)
    /// Joining did not give the Wi-Fi an address: the access point that all emulators share does not answer. The emulators have to be
    /// stopped, it quit, and the emulators started again.
    case wifiAccessPoint(String)
    /// Asking for the network again did not find it: the emulator started before the Wi-Fi access point that all emulators share
    /// (another emulator was started after it, which launched the access point) and never sees it. Starting it again joins it.
    case wifiNeverJoins(String)
}

/// Runs the capture proxy and keeps what it sees: the flows, their filter and the setup of devices.
@MainActor
@Observable
public final class NetworkViewModel {
    public enum State: Equatable, Sendable {
        case stopped
        case running(port: Int)
        case failed(String)
    }

    public private(set) var state: State = .stopped
    public private(set) var visible: [HTTPFlow] = []
    public private(set) var apps: [AppCount] = []
    public private(set) var isRoutingMac = false
    public private(set) var setupMessage: String?
    public private(set) var isWorking = false
    public private(set) var deviceState = DeviceProxyState()
    /// The devices being captured. The proxy is one for all of them; it runs while any of them is in here, and what each
    /// device sends is told apart by `matches`.
    public private(set) var captured: [String: Device] = [:]
    /// The slower network of the selected device, if any. Emulators are slowed down themselves, everything else
    /// through the proxy while it is capturing.
    public private(set) var conditions = NetworkConditions.online
    public var selectedFlowId: Int?
    public var isPaused = false
    /// What the proxy answers, blocks or slows down for the devices it inspects, in the order they are tried.
    public private(set) var rules: [NetworkRule] = []
    @ObservationIgnored let ruleSet = NetworkRuleSet()
    private static let rulesKey = "networkRules"
    @ObservationIgnored private var replayCounter = 1_000_000_000

    /// Each device keeps its own filter, like the log's.
    public var filter = HTTPFilter() {
        didSet {
            guard filter != oldValue else { return }
            if let device { savedFilters[device.id] = filter; persistFilters() }
            scheduleRefilter()
        }
    }

    /// Show only what the devices on the stage sent.
    public var limitsToDevice = true {
        didSet { if limitsToDevice != oldValue { refilterNow() } }
    }

    /// Which of the devices on the stage show.
    public var shownDevices = DeviceSelection() {
        didSet { if shownDevices != oldValue { refilterNow() } }
    }

    /// The port in use while capturing.
    public private(set) var port = 8899
    /// The port the user asked for; nil takes 8899, or a free one when that is taken.
    public var preferredPort: Int?
    /// Listen on the local network too, for iPhones and iPads that cannot use the Mac's loopback.
    public private(set) var allowsNetworkDevices = false
    public var capacity: Int

    @ObservationIgnored private var flows: [HTTPFlow] = []

    /// How many requests are kept. Nothing shows it, so it is not observed.
    var totalCount: Int { flows.count }
    @ObservationIgnored private var indexById: [Int: Int] = [:]
    @ObservationIgnored private var matcher = HTTPFilter().compiled()
    @ObservationIgnored private var appCounts: [String: Int] = [:]
    @ObservationIgnored private var server: ProxyServer?
    @ObservationIgnored private var authority: CertificateAuthority?
    @ObservationIgnored private var device: Device?
    /// The devices that were running when the list last changed, so that stopping one can be told from never having started.
    @ObservationIgnored private var seenRunning: Set<String> = []
    /// Devices whose capturing was started by Deckhand to slow them down: it ends when they are set back to full speed.
    @ObservationIgnored private var startedForSlowdown: Set<String> = []
    /// What the proxy applies to each device it inspects.
    private var proxyConditions: [String: NetworkConditions] = [:]
    /// How long the proxy answers after the Mac's setting was put back.
    private let proxyReleaseGrace: Duration
    /// The devices in the window; what they sent is what shows.
    @ObservationIgnored private var stageIds: Set<String> = []
    /// What was set on each Android emulator itself.
    private var emulatorConditions: [String: NetworkConditions] = [:]
    /// What is wrong with the network of an emulator that was found not to work, for the banner over it.
    public private(set) var emulatorIssues: [String: EmulatorNetworkIssue] = [:]
    /// Set when the first DNS server of the Mac refuses what the next one answers: the emulators that are not started by Deckhand take it.
    public private(set) var hostDNSWarning: HostDNSWarning?
    /// Emulators whose banner was closed: it stays closed until their network works, and breaks again.
    private var dismissedIssues: Set<String> = []
    /// How long Android is given to notice a repair before the network is tried again.
    @ObservationIgnored var repairSettle: Duration = .seconds(2)
    /// How long a guest's Wi-Fi is given to join its network again after it was switched off and on.
    @ObservationIgnored var wifiSettle: Duration = .seconds(6)
    /// How long a radio is given to report its new state.
    @ObservationIgnored var radioSettle: Duration = .seconds(1)
    @ObservationIgnored private var savedFilters: [String: HTTPFilter] = [:]
    @ObservationIgnored private var refilterTask: Task<Void, Never>?
    @ObservationIgnored private var configuredAndroid: [String: Device] = [:]
    @ObservationIgnored private var pendingFlows: [HTTPFlow] = []
    @ObservationIgnored private var flushScheduled = false

    private let runner: any ShellRunner
    private let locateSDK: @Sendable () -> AndroidSDK?
    private let makeAuthority: @Sendable () throws -> CertificateAuthority
    private let systemProxy: SystemProxy
    private let defaults: UserDefaults?
    private let debounce: Duration
    private let helperAPK: @Sendable () -> String?
    private static let filtersKey = "networkFilters"

    public init(runner: any ShellRunner = ProcessShellRunner(), capacity: Int = 5000, debounce: Duration = .milliseconds(150),
                proxyReleaseGrace: Duration = .milliseconds(1500), defaults: UserDefaults? = nil, systemProxy: SystemProxy = SystemProxy(),
                makeAuthority: @escaping @Sendable () throws -> CertificateAuthority = { try CertificateAuthority() },
                helperAPK: @escaping @Sendable () -> String? = { nil },
                locateSDK: @escaping @Sendable () -> AndroidSDK?) {
        self.runner = runner
        self.capacity = capacity
        self.debounce = debounce
        self.proxyReleaseGrace = proxyReleaseGrace
        self.defaults = defaults
        self.systemProxy = systemProxy
        self.makeAuthority = makeAuthority
        self.locateSDK = locateSDK
        self.helperAPK = helperAPK
        if let data = defaults?.data(forKey: Self.filtersKey),
           let saved = try? JSONDecoder().decode([String: HTTPFilter].self, from: data) {
            savedFilters = saved
        }
        if let data = defaults?.data(forKey: Self.rulesKey), let saved = try? JSONDecoder().decode([NetworkRule].self, from: data) {
            rules = saved
            ruleSet.rules = saved
        }
    }

    public var isRunning: Bool { if case .running = state { true } else { false } }

    /// Whether the proxy is taking in what `device` sends. Each device has its own, and keeps it while another is shown.
    public func isCapturing(_ device: Device) -> Bool { isRunning && captured[device.id] != nil }

    public var selectedFlow: HTTPFlow? {
        selectedFlowId.flatMap { id in indexById[id].map { flows[$0] } }
    }

    public var certificatePath: String? { authority?.certificatePath ?? (try? makeAuthority())?.certificatePath }

    // MARK: Capture

    /// Starts capturing `target` (the selected device when nil), starting the proxy too if no other device is using it.
    /// `routeMac` also points the macOS proxy at it, which is what makes simulators use it.
    public func start(routeMac: Bool, for target: Device? = nil) async {
        let target = target ?? device
        defer { refreshConditions() }
        if let target {
            captured[target.id] = target
            if target.state == .running { seenRunning.insert(target.id) }
        }
        if isRunning {
            // another device already runs the proxy: this one joins it
            do {
                if routeMac, !isRoutingMac {
                    try await systemProxy.enable(port: port)
                    isRoutingMac = true
                }
            } catch {
                setupMessage = ErrorMessage.friendly(error)
            }
            await attachAndroidHelpers(for: target)
            await refreshDeviceState()
            return
        }
        do {
            let authority = try makeAuthority()
            self.authority = authority
            let server = try startServer(authority: authority)
            self.server = server
            port = server.port
            state = .running(port: server.port)
            if routeMac {
                try await systemProxy.enable(port: server.port)
                isRoutingMac = true
            }
            await attachAndroidHelpers(for: target)
            await refreshDeviceState()
        } catch {
            server?.stop()
            server = nil
            captured = [:]
            state = .failed(String(describing: error))
        }
    }

    /// The preferred port, or when none was chosen 8899 and then any free port.
    private func startServer(authority: CertificateAuthority) throws -> ProxyServer {
        func attempt(port: Int) throws -> ProxyServer {
            var options = ProxyOptions()
            options.port = port
            options.allowsNetworkClients = allowsNetworkDevices
            options.inspects = ProxyOptions.inspectsMobile
            options.rules = ruleSet
            options.learnedHostsPath = NSHomeDirectory() + "/Library/Application Support/Deckhand/Proxy/pinned-hosts.json"
            let server = ProxyServer(authority: authority, options: options) { [weak self] flow in
                Task { @MainActor in self?.receive(flow) }
            }
            try server.start()
            return server
        }
        if let preferredPort, preferredPort > 0 { return try attempt(port: preferredPort) }
        do { return try attempt(port: 8899) } catch { return try attempt(port: 0) }
    }

    /// Where an iPhone or iPad on the same network points its proxy setting.
    public var networkAddress: String? { LocalNetwork.ipv4Addresses().first }

    /// Stops capturing for every device, and the proxy with it.
    public func stop() async {
        captured = [:]
        startedForSlowdown = []
        // the proxy is what slows simulators and phones down: without it there is nothing to apply, nor on its next start
        proxyConditions = [:]
        defer { refreshConditions() }
        // The Mac's setting goes back first, and the proxy goes on answering for a moment: a simulator's apps learn of the change a
        // little later, and what they send to a proxy that is already gone (an open connection, a request that was on its way) fails.
        if isRoutingMac || systemProxy.hasPendingBackup {
            try? await systemProxy.restore()
            isRoutingMac = false
            if server != nil { try? await Task.sleep(for: proxyReleaseGrace) }
        }
        server?.stop()
        server = nil
        if let authority {
            let setup = makeSetup(authority)
            await setup.detachHelpers()
            // devices that use the global proxy setting instead of the helper must not keep it
            for device in configuredAndroid.values { try? await setup.disableAndroidProxy(on: device, port: port) }
        }
        configuredAndroid = [:]
        if isRunning { state = .stopped }
    }

    /// Stops capturing `device` only. The proxy goes on while another device uses it, and stops with the last one.
    public func stopCapture(_ device: Device) async {
        guard captured[device.id] != nil else { return }
        captured[device.id] = nil
        startedForSlowdown.remove(device.id)
        proxyConditions[device.id] = nil
        guard !captured.isEmpty else { await stop(); return }
        defer { refreshConditions() }
        if let authority {
            let setup = makeSetup(authority)
            if device.platform == .android {
                await setup.detachHelpers(serial: device.serial)
                if let configured = configuredAndroid.removeValue(forKey: device.id) {
                    try? await setup.disableAndroidProxy(on: configured, port: port)
                }
                server?.closePort(forDevice: device.id)
            }
        }
        // the Mac's proxy setting is only for simulators
        let simulatorsLeft = captured.values.contains { $0.platform == .ios && !$0.isPhysical }
        if device.platform == .ios, !device.isPhysical, !simulatorsLeft, isRoutingMac {
            try? await systemProxy.restore()
            isRoutingMac = false
        }
        await refreshDeviceState()
    }

    /// Called whenever the device list changes: a device's capturing ends with the device, and the proxy with the last one.
    public func deviceListChanged(_ devices: [Device]) async {
        // an emulator forgets its network settings when it stops
        let running = Set(devices.filter { $0.state == .running }.map(\.id))
        emulatorConditions = emulatorConditions.filter { running.contains($0.key) }
        emulatorIssues = emulatorIssues.filter { running.contains($0.key) }
        dismissedIssues.formIntersection(running)
        conditions = device.map(conditions(for:)) ?? .online
        let stopped = captured.values.filter { seenRunning.contains($0.id) && !running.contains($0.id) }
        seenRunning = running
        guard isRunning, !stopped.isEmpty else { return }
        for device in stopped { await stopCapture(device) }
        if let selected = device, stopped.contains(where: { $0.id == selected.id }) {
            setupMessage = "\(selected.name) stopped, so capturing stopped too."
        }
    }

    /// Whether `device` is slowed down by its emulator rather than by the proxy.
    public func slowsEmulator(_ device: Device) -> Bool { device.platform == .android && !device.isPhysical }

    /// What slows `device` down now, if anything.
    public func conditions(for device: Device) -> NetworkConditions {
        if slowsEmulator(device) { return emulatorConditions[device.id] ?? .online }
        // the proxy slows down the devices it captures, and no others
        return isCapturing(device) ? proxyConditions[device.id] ?? .online : .online
    }

    private func refreshConditions() {
        conditions = device.map(conditions(for:)) ?? .online
    }

    /// Slows the network of `device` down, or lifts it with `.online`.
    public func setConditions(_ new: NetworkConditions, for device: Device) async {
        if slowsEmulator(device) {
            guard let sdk = locateSDK() else { setupMessage = AndroidSDK.notFound; return }
            do {
                try await EmulatorTools(runner: runner, sdk: sdk).setNetwork(device, new)
                emulatorConditions[device.id] = new
            } catch {
                setupMessage = ErrorMessage.friendly(error)
                return
            }
        } else {
            // simulators and phones are slowed down by the proxy, so it must be capturing them: that is started here
            if new.isLimited, !isCapturing(device) {
                guard await startForSlowdown(device) else { return }
            }
            proxyConditions[device.id] = new
            applyToProxy(new, for: device)
            // capturing that only the slowdown asked for ends with it
            if !new.isLimited, startedForSlowdown.remove(device.id) != nil { await stopCapture(device) }
        }
        if device.id == self.device?.id { refreshConditions() }
    }

    /// Gives the proxy a device's conditions. A phone is not told apart by a device id (only by its address), so what it
    /// gets is the proxy's general setting.
    private func applyToProxy(_ conditions: NetworkConditions, for device: Device) {
        if device.platform == .ios, device.isPhysical {
            server?.conditions = conditions
        } else {
            server?.setConditions(conditions, forDevice: device.id)
        }
    }

    /// Starts capturing `device` because it is to be slowed down, and says so. False when it could not be started.
    private func startForSlowdown(_ device: Device) async -> Bool {
        if device.platform == .ios, !device.isPhysical {
            await start(routeMac: true, for: device)
        } else {
            // physical devices must be pointed at the proxy
            await setUp(device)
        }
        guard isCapturing(device) else {
            setupMessage = setupMessage ?? "Could not start capturing \(device.name), which slowing it down needs."
            return false
        }
        startedForSlowdown.insert(device.id)
        if setupMessage == nil {
            setupMessage = "Capturing started for \(device.name): the slowdown goes through Deckhand's proxy. "
                + "It stops when you set the network back to No Limit."
        }
        return true
    }

    /// The selected device, for the panel.
    public var slowsEmulator: Bool { device.map(slowsEmulator) ?? false }

    public func setConditions(_ new: NetworkConditions) async {
        guard let device else { return }
        await setConditions(new, for: device)
    }

    /// What to show over `device` about its network: nothing while it works, or once the person closed the banner.
    public func bannerIssue(for device: Device) -> EmulatorNetworkIssue? {
        guard let issue = emulatorIssues[device.id] else { return nil }
        return issue != .repairing && dismissedIssues.contains(device.id) ? nil : issue
    }

    public func dismissEmulatorIssue(_ device: Device) {
        dismissedIssues.insert(device.id)
    }

    /// Tries a name from inside `device`, an emulator, and records what is wrong with it. A Mac that has just woken needs a
    /// moment to have its network back, so `confirmAfter` looks a second time before calling the network broken. Returns
    /// nil when it could not be told (the device is no emulator, is not running, or was cut on purpose).
    @discardableResult
    public func checkEmulatorNetwork(_ device: Device, confirmAfter: Duration? = nil) async -> EmulatorNetworkHealth? {
        guard slowsEmulator(device), device.state == .running, emulatorIssues[device.id] != .repairing,
              emulatorConditions[device.id]?.offline != true, let sdk = locateSDK() else { return nil }
        let tools = EmulatorTools(runner: runner, sdk: sdk)
        var health = try? await tools.networkHealth(device)
        var wifi = await tools.wifiHealth(device)
        if let confirmAfter, (health.map { $0 != .healthy } ?? false) || wifi?.isProblem == true {
            try? await Task.sleep(for: confirmAfter)
            health = try? await tools.networkHealth(device)
            wifi = await tools.wifiHealth(device)
        }
        guard let health else { return nil }
        record(health, wifi: wifi, for: device)
        return health
    }

    /// Looks at the DNS servers of the Mac, to say so when the first one refuses (see `HostDNSWarning`).
    public func refreshHostDNSWarning() async {
        hostDNSWarning = await NetworkRepair.hostDNSWarning(runner: runner)
    }

    /// Asks an emulator that has no Wi-Fi to join `AndroidWifi`, and says what happened. When it still has no address the access point that
    /// all emulators share is what is stuck, which only a restart of it puts right (`quitWifiAccessPoint`).
    @discardableResult
    public func repairEmulatorWifi(_ device: Device) async -> String {
        guard slowsEmulator(device) else { return "\(device.name) is not an Android emulator." }
        guard let sdk = locateSDK() else {
            setupMessage = AndroidSDK.notFound
            return AndroidSDK.notFound
        }
        let before = emulatorIssues[device.id]
        emulatorIssues[device.id] = .repairing
        dismissedIssues.remove(device.id)
        let tools = EmulatorTools(runner: runner, sdk: sdk)
        do {
            try await tools.joinGuestWifi(device)
        } catch {
            emulatorIssues[device.id] = before
            return ErrorMessage.friendly(error)
        }
        try? await Task.sleep(for: wifiSettle)
        let after = await tools.wifiHealth(device)
        if after == .notJoined {
            let reason = "The Wi-Fi of \(device.name) cannot find its network. An emulator that started before the Wi-Fi access point of the emulators "
                + "(it is launched by the next emulator that starts) never sees it. Restarting this emulator joins it."
            emulatorIssues[device.id] = .wifiNeverJoins(reason)
            return reason
        }
        guard after == .joined else {
            let reason = "The Wi-Fi of \(device.name) joins its network and gets no address: the Wi-Fi access point that the emulators share does not answer, "
                + "usually after the Mac slept for a long time. Restarting it needs the emulators to stop and start again."
            emulatorIssues[device.id] = .wifiAccessPoint(reason)
            return reason
        }
        emulatorIssues[device.id] = nil
        return "The Wi-Fi of \(device.name) is back."
    }

    /// Quits the Wi-Fi access point that the emulators share. Stop the emulators before, and start them after: the next one that starts
    /// launches it again, with the DNS servers that answer.
    public func quitWifiAccessPoint() async {
        guard let sdk = locateSDK() else { return }
        await EmulatorTools(runner: runner, sdk: sdk).stopWifiDaemon()
    }

    /// What a running emulator says of its Wi-Fi, which the lookup of `checkEmulatorNetwork` cannot see: mobile data can work while the Wi-Fi
    /// never joined its network.
    public func emulatorWifiStatus(_ device: Device) async -> String? {
        guard slowsEmulator(device), device.state == .running, let sdk = locateSDK() else { return nil }
        return await EmulatorTools(runner: runner, sdk: sdk).wifiStatus(device)
    }

    /// Whether the device has radios to switch: any Android device that runs, an emulator or a phone.
    public func hasRadios(_ device: Device) -> Bool { device.platform == .android && device.state == .running }

    /// Which radios of a running Android device are on.
    public func radioStates(_ device: Device) async -> [AndroidRadio: Bool] {
        guard hasRadios(device), let sdk = locateSDK() else { return [:] }
        return await EmulatorTools(runner: runner, sdk: sdk).radioStates(of: device)
    }

    /// Switches a radio and says what the device reports after: the command can succeed and the radio stay as it was (an emulator
    /// without NFC, a phone that asks the user first).
    public func setRadio(_ radio: AndroidRadio, enabled: Bool, on device: Device) async throws -> [AndroidRadio: Bool] {
        guard hasRadios(device) else { throw RadioError.notRunningAndroid(device.name) }
        guard let sdk = locateSDK() else { throw RadioError.noSDK }
        let tools = EmulatorTools(runner: runner, sdk: sdk)
        try await tools.setRadio(radio, enabled: enabled, on: device)
        try? await Task.sleep(for: radioSettle)
        return await tools.radioStates(of: device)
    }

    /// `checkEmulatorNetwork` for every emulator that runs.
    public func checkEmulatorNetworks(_ devices: [Device], confirmAfter: Duration? = nil) async {
        await withTaskGroup(of: Void.self) { group in
            for device in devices where slowsEmulator(device) && device.state == .running {
                group.addTask { await self.checkEmulatorNetwork(device, confirmAfter: confirmAfter) }
            }
        }
    }

    private func record(_ health: EmulatorNetworkHealth, wifi: EmulatorWifiHealth?, for device: Device) {
        guard emulatorIssues[device.id] != .repairing else { return }
        if case .needsRestart = emulatorIssues[device.id], health != .healthy {
            // a repair that failed is still what is left to do until the network works
            return
        }
        if health != .healthy {
            emulatorIssues[device.id] = .broken(health)
        } else if let wifi, wifi.isProblem {
            // a stuck access point stays what is offered until the Wi-Fi gets an address
            switch emulatorIssues[device.id] {
            case .wifiAccessPoint, .wifiNeverJoins: return
            default: break
            }
            emulatorIssues[device.id] = .wifi(wifi)
        } else {
            emulatorIssues[device.id] = nil
            dismissedIssues.remove(device.id)
        }
    }

    /// Brings the network of a running emulator back without restarting it, and says what happened. Names that no longer
    /// resolve are sent to the DNS server of the Mac (the emulator looks for it once, when it starts); a network that gives
    /// nothing is switched off and on again. A network that seems to work is left alone, unless `force` is set: an emulator
    /// can keep its mobile data and have no Wi-Fi, which a lookup does not show, so a forced repair also switches the guest's
    /// Wi-Fi off and on (and its radios, when the lookup shows nothing gets out) and says where the Wi-Fi ended.
    @discardableResult
    public func repairEmulatorNetwork(_ device: Device, force: Bool = false) async -> String {
        guard slowsEmulator(device) else { return "\(device.name) is not an Android emulator." }
        guard let sdk = locateSDK() else {
            setupMessage = AndroidSDK.notFound
            return AndroidSDK.notFound
        }
        let before = emulatorIssues[device.id]
        emulatorIssues[device.id] = .repairing
        dismissedIssues.remove(device.id)
        let tools = EmulatorTools(runner: runner, sdk: sdk)
        func restore() { emulatorIssues[device.id] = before }
        do {
            var note = ""
            switch try await tools.networkHealth(device) {
            case .healthy:
                guard force else {
                    emulatorIssues[device.id] = nil
                    return "The network of \(device.name) works."
                }
            case .dnsDown:
                // the Mac's own server first; one that does not answer (a network that changed again, or one the emulator
                // cannot reach) is replaced by the next, so the repair ends on a server that works
                var used: String?
                for (index, server) in await tools.dnsCandidates().enumerated() {
                    try await tools.redirectDNS(device, to: server)
                    try? await Task.sleep(for: repairSettle)
                    if try await tools.networkHealth(device) == .healthy {
                        used = index == 0 ? "" : " Its lookups go to \(server), as your Mac's own DNS did not answer it."
                        break
                    }
                }
                guard let used else { return failedRepair(of: device) }
                note = used
                if !force {
                    emulatorIssues[device.id] = nil
                    return "The network of \(device.name) is back." + used
                }
            case .unreachable:
                try await tools.resetGuestNetwork(device)
            }
            if force {
                try await tools.resetGuestWifi(device)
                try? await Task.sleep(for: wifiSettle)
                // a network that Android switched off after a failed DHCP is not joined again by the switch alone
                if await tools.wifiStatus(device)?.hasPrefix("Wifi is not connected") == true {
                    try? await tools.joinGuestWifi(device)
                    try? await Task.sleep(for: wifiSettle)
                }
            }
            try? await Task.sleep(for: repairSettle)
            guard try await tools.networkHealth(device) == .healthy else { return failedRepair(of: device) }
            emulatorIssues[device.id] = nil
            guard force else { return "The network of \(device.name) is back." }
            let status = await tools.wifiStatus(device)
            var wifi = status.map { " " + $0 + "." } ?? ""
            if status?.hasPrefix("Wifi is not connected") == true {
                let reason = "The Wi-Fi of \(device.name) cannot find its network, which switching it off and on and asking for it again did not change. "
                    + "An emulator that started before the Wi-Fi access point of the emulators never sees it. Restarting this emulator joins it."
                emulatorIssues[device.id] = .wifiNeverJoins(reason)
                wifi += " Restarting the emulator joins the Wi-Fi network again."
            }
            return "The Wi-Fi and the network of \(device.name) were switched off and on, and it has internet." + note + wifi
        } catch let error as NetworkRepairError {
            let reason = error.localizedDescription
            emulatorIssues[device.id] = .needsRestart(reason)
            return reason
        } catch {
            restore()
            return ErrorMessage.friendly(error)
        }
    }

    private func failedRepair(of device: Device) -> String {
        let reason = "The repair did not bring the network of \(device.name) back. Restarting it starts it from the network of your Mac."
        emulatorIssues[device.id] = .needsRestart(reason)
        return reason
    }

    public func dismissSetupMessage() {
        setupMessage = nil
    }

    public func clear() {
        flows = []
        indexById = [:]
        appCounts = [:]
        visible = []
        apps = []
        selectedFlowId = nil
    }

    /// Restores the macOS proxy a crashed run left switched on. Call once at launch.
    public func recoverSystemProxy() async {
        if systemProxy.hasPendingBackup { try? await systemProxy.restore() }
    }

    /// For quitting: the macOS proxy must not stay pointed at a proxy that is gone.
    public nonisolated static func restoreSystemProxyForQuit() {
        SystemProxy().restoreNow()
    }

    /// Lets the helper app on `device` (on every connected device when nil) reach the proxy; it connects its VPN when it sees it.
    private func attachAndroidHelpers(for device: Device? = nil) async {
        guard let authority else { return }
        if let device {
            guard device.platform == .android else { return }
            await makeSetup(authority).attachHelpers(port: portFor(device), serial: device.serial)
        } else {
            await makeSetup(authority).attachHelpers(port: port)
        }
    }

    /// The port a device is pointed at. Android devices reach the proxy through adb, where they all look alike, so each has
    /// a port of its own, and what comes through it is that device's. The others use the proxy's port.
    private func portFor(_ device: Device) -> Int {
        guard device.platform == .android, let server else { return port }
        return (try? server.openPort(forDevice: device.id)) ?? port
    }

    private func makeSetup(_ authority: CertificateAuthority) -> DeviceProxySetup {
        DeviceProxySetup(runner: runner, sdk: locateSDK(), authority: authority, helperAPK: helperAPK())
    }

    /// For quitting: Android devices keep the proxy setting after the app is gone, which would cut their network.
    public func restoreAndroidForQuit() {
        guard let sdk = locateSDK() else { return }
        func adb(_ arguments: [String]) -> String {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: sdk.adbPath)
            process.arguments = arguments
            let out = Pipe()
            process.standardOutput = out
            process.standardError = FileHandle.nullDevice
            try? process.run()
            let data = out.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return String(decoding: data, as: UTF8.self)
        }
        // the helpers drop their VPN once the proxy is gone, but not before their next check
        if helperAPK() != nil {
            let serials = adb(["devices"]).split(whereSeparator: \.isNewline).dropFirst().compactMap { line -> String? in
                let parts = line.split(whereSeparator: \.isWhitespace)
                return parts.count >= 2 && parts[1] == "device" ? String(parts[0]) : nil
            }
            for serial in serials where adb(["-s", serial, "shell", "pm", "path", DeviceProxySetup.helperPackage]).contains("package:") {
                _ = adb(["-s", serial] + DeviceProxySetup.helperArguments("stop"))
                _ = adb(["-s", serial, "reverse", "--remove", "tcp:\(DeviceProxySetup.devicePort)"])
            }
        }
        for device in configuredAndroid.values {
            guard let serial = device.serial else { continue }
            _ = adb(["-s", serial, "shell", "settings", "put", "global", "http_proxy", ":0"])
        }
        configuredAndroid = [:]
    }

    // MARK: Device

    /// Shows `device` alone: a stage of one.
    public func select(_ device: Device) async {
        await setStage([device], focus: device)
    }

    /// Tells the model which devices are in the window and which has the focus. The setup state and the filter are the
    /// focused device's, and it always shows; what shows is what the devices on the stage sent.
    public func setStage(_ devices: [Device], focus: Device?) async {
        stageIds = Set(devices.map(\.id))
        for id in shownDevices.only where !stageIds.contains(id) { shownDevices.forget(id) }
        guard let focus else { refilterNow(); return }
        // the filter and the setup are the focused device's: its requests must not be the ones that are hidden
        shownDevices.reveal(focus.id, among: devices.map(\.id))
        if device?.id != focus.id {
            device = nil
            filter = savedFilters[focus.id] ?? HTTPFilter()
        }
        device = focus
        if focus.state == .running { seenRunning.insert(focus.id) }
        conditions = self.conditions(for: focus)
        setupMessage = nil
        await refreshDeviceState()
        refilterNow()
    }

    public func refreshDeviceState() async {
        guard let device, let authority else { deviceState = DeviceProxyState(); return }
        let setup = makeSetup(authority)
        var state = DeviceProxyState(certificateInstalled: setup.isCertificateInstalled(on: device))
        switch (device.platform, device.isPhysical) {
        case (.ios, false): state.proxyConfigured = isRoutingMac
        case (.android, _):
            state.proxyConfigured = await setup.isAndroidProxyEnabled(on: device, port: port)
            // the system store is what counts for most apps, and it is emptied by a restart: ask the device, not the record
            state.androidTrust = await setup.androidTrust(on: device)
            state.certificateInstalled = state.androidTrust == .system
            // a certificate in the user store cannot be seen from here, but decrypted traffic proves it works
            state = merging(state, evidence: trafficEvidence())
        case (.ios, true): state = merging(state, evidence: trafficEvidence())
        }
        deviceState = state
    }

    /// Does what the device needs: trust the certificate, and for Android point it at the proxy.
    public func setUp(_ device: Device) async {
        guard !isWorking else { return }
        isWorking = true
        setupMessage = nil
        defer { isWorking = false }
        if device.platform == .ios, device.isPhysical {
            await setUpPhone(device)
            await refreshDeviceState()
            return
        }
        // starts the proxy, or adds the device to the one that runs
        await start(routeMac: device.platform == .ios, for: device)
        guard isRunning, let authority else { return }
        let setup = makeSetup(authority)
        do {
            do {
                if try await needsCertificate(device, setup) {
                    // a certificate that has just been installed may now be trusted by the apps that rejected it
                    server?.forgetPassedThroughHosts()
                    setupMessage = try await setup.installCertificate(on: device)
                }
            } catch {
                // the proxy setting is still worth applying: plain HTTP works without the certificate
                setupMessage = ErrorMessage.friendly(error)
            }
            if device.platform == .android {
                try await setup.enableAndroidProxy(on: device, port: portFor(device))
                // only devices on the global proxy setting need undoing when capturing stops; the helper does it itself
                if helperAPK() == nil { configuredAndroid[device.id] = device }
            } else if !isRoutingMac {
                try await systemProxy.enable(port: port)
                isRoutingMac = true
            }
        } catch {
            setupMessage = ErrorMessage.friendly(error)
        }
        await refreshDeviceState()
    }

    private func needsCertificate(_ device: Device, _ setup: DeviceProxySetup) async throws -> Bool {
        guard device.platform == .android else { return !setup.isCertificateInstalled(on: device) }
        // the system store is read from the device; a user-store certificate only shows by decrypted traffic,
        // and is all a device that cannot be rooted can get
        switch await setup.androidTrust(on: device) {
        case .system: return false
        case .rootable: return true
        case .locked, nil: return !trafficEvidence().decrypted
        }
    }

    /// Phones go over the network: listen there, and say what to do on the phone.
    private func setUpPhone(_ phone: Device) async {
        if !isRunning || !allowsNetworkDevices {
            // listening on the network means a new proxy: the others go on capturing through it
            let others = captured.filter { $0.key != phone.id }
            await stop()
            allowsNetworkDevices = true
            await start(routeMac: false, for: phone)
            for (id, device) in others where isRunning { captured[id] = device }
        } else {
            captured[phone.id] = phone
        }
        guard isRunning else { return }
        let address = networkAddress.map { "\($0) port \(port)" } ?? "this Mac's address, port \(port)"
        setupMessage = "On the phone, on the same Wi-Fi: Settings › Wi-Fi › ⓘ › Configure Proxy › Manual, server and port: \(address). "
            + "Then open http://deckhand.proxy in Safari, download the certificate, install it in Settings › Profile Downloaded, "
            + "and turn it on in Settings › General › About › Certificate Trust Settings."
    }

    public func installCertificate(on device: Device) async {
        if device.platform == .ios, device.isPhysical {
            await setUp(device)
            return
        }
        guard let authority = authority ?? (try? makeAuthority()) else { return }
        self.authority = authority
        isWorking = true
        defer { isWorking = false }
        server?.forgetPassedThroughHosts()
        do {
            setupMessage = try await makeSetup(authority).installCertificate(on: device)
        } catch {
            setupMessage = ErrorMessage.friendly(error)
        }
        await refreshDeviceState()
    }

    public func stopRouting(_ device: Device) async {
        if device.platform == .ios, device.isPhysical {
            allowsNetworkDevices = false
            if isRunning {
                let others = captured.filter { $0.key != device.id }
                await stop()
                if let first = others.values.first {
                    await start(routeMac: others.values.contains { $0.platform == .ios && !$0.isPhysical }, for: first)
                    for (id, other) in others where isRunning { captured[id] = other }
                }
            }
            setupMessage = nil
            await refreshDeviceState()
            return
        }
        if device.platform == .android, let authority {
            try? await makeSetup(authority).disableAndroidProxy(on: device, port: port)
            configuredAndroid[device.id] = nil
        } else if isRoutingMac {
            try? await systemProxy.restore()
            isRoutingMac = false
        }
        await refreshDeviceState()
    }

    // MARK: Flows

    func receive(_ flow: HTTPFlow) {
        // a simulator that is not being captured may still use the Mac's proxy setting: what it sends is not wanted
        if isRunning, let id = flow.client.deviceId, captured[id] == nil { return }
        pendingFlows.append(flow)
        guard !flushScheduled else { return }
        flushScheduled = true
        // flows update several times each, so changes are applied in batches
        Task { [debounce] in
            try? await Task.sleep(for: min(debounce, .milliseconds(80)))
            flushPending()
        }
    }

    func flushPending() {
        flushScheduled = false
        let batch = pendingFlows
        pendingFlows = []
        guard !isPaused || !batch.isEmpty else { return }
        for flow in batch { apply(flow) }
        if flows.count > capacity {
            let drop = flows.count - capacity + capacity / 10
            flows.removeFirst(drop)
            indexById = Dictionary(uniqueKeysWithValues: flows.enumerated().map { ($1.id, $0) })
            appCounts = flows.reduce(into: [:]) { $0[$1.appName, default: 0] += 1 }
            refilterNow()
        }
        if device != nil, !(deviceState.proxyConfigured && deviceState.certificateInstalled) {
            let before = deviceState
            deviceState = merging(deviceState, evidence: trafficEvidence())
            // the manual steps worked: their instructions are no longer needed
            if deviceState != before, deviceState.proxyConfigured, deviceState.certificateInstalled { setupMessage = nil }
        }
        apps = appCounts.map { AppCount(name: $0.key, count: $0.value) }.sorted { $0.name < $1.name }
    }

    private func apply(_ flow: HTTPFlow) {
        if let index = indexById[flow.id] {
            flows[index] = flow
            if let position = visible.firstIndex(where: { $0.id == flow.id }) {
                if matches(flow) { visible[position] = flow } else { visible.remove(at: position) }
            } else if matches(flow) {
                insertVisible(flow)
            }
        } else {
            indexById[flow.id] = flows.count
            flows.append(flow)
            appCounts[flow.appName, default: 0] += 1
            if matches(flow) { visible.append(flow) }
        }
    }

    private func insertVisible(_ flow: HTTPFlow) {
        let position = visible.firstIndex { $0.id > flow.id } ?? visible.endIndex
        visible.insert(flow, at: position)
    }

    /// What the traffic seen so far says about the selected device, for setups that cannot be checked directly:
    /// phones and the user certificate store of Android.
    private func trafficEvidence() -> (seen: Bool, decrypted: Bool) {
        guard let device else { return (false, false) }
        let isDevice: (HTTPFlow) -> Bool
        switch (device.platform, device.isPhysical) {
        case (.ios, true): isDevice = { $0.client.remoteAddress != nil }
        case (.android, _): isDevice = { $0.client.deviceId == device.id }
        default: return (false, false)
        }
        let mine = flows.filter(isDevice)
        return (!mine.isEmpty, mine.contains { $0.isHTTPS && !$0.isTunnel && $0.status != nil })
    }

    private func merging(_ state: DeviceProxyState, evidence: (seen: Bool, decrypted: Bool)) -> DeviceProxyState {
        var state = state
        state.proxyConfigured = state.proxyConfigured || evidence.seen
        state.certificateInstalled = state.certificateInstalled || evidence.decrypted
        return state
    }

    /// The device a request came from: the one its port or its process says, or the one phone being captured. Nil when
    /// that cannot be told (a phone among several, a program on this Mac).
    public func deviceId(of flow: HTTPFlow) -> String? {
        if let id = flow.client.deviceId { return id }
        guard flow.client.remoteAddress != nil else { return nil }
        let phones = captured.values.filter { $0.platform == .ios && $0.isPhysical }
        return phones.count == 1 ? phones.first?.id : nil
    }

    private func matches(_ flow: HTTPFlow) -> Bool {
        if let owner = deviceId(of: flow) {
            guard shownDevices.shows(owner), !limitsToDevice || stageIds.contains(owner) else { return false }
        } else if limitsToDevice {
            // a phone among several cannot be told from the others: it shows while any phone is on the stage
            guard flow.client.remoteAddress != nil, shownDevices.isAll, hasPhoneOnStage else { return false }
        }
        return matcher.matches(flow)
    }

    private var hasPhoneOnStage: Bool {
        captured.values.contains { $0.platform == .ios && $0.isPhysical && stageIds.contains($0.id) }
    }

    private func scheduleRefilter() {
        refilterTask?.cancel()
        refilterTask = Task { [debounce] in
            try? await Task.sleep(for: debounce)
            guard !Task.isCancelled else { return }
            refilterNow()
        }
    }

    private func refilterNow() {
        matcher = filter.compiled()
        visible = flows.filter(matches)
    }

    private func persistFilters() {
        guard let defaults, let data = try? JSONEncoder().encode(savedFilters) else { return }
        defaults.set(data, forKey: Self.filtersKey)
    }
}

extension NetworkViewModel {
    /// What was captured, oldest first, with the filter given here and none of the panel's: for a reader that is not the
    /// panel. `deviceId` keeps what one device sent; nil is every device.
    public func capturedFlows(matching filter: HTTPFilter = HTTPFilter(hidesTunnels: false), deviceId: String? = nil) -> [HTTPFlow] {
        flushPending()
        let matcher = filter.compiled()
        return flows.filter { flow in
            (deviceId == nil || self.deviceId(of: flow) == deviceId) && matcher.matches(flow)
        }
    }

    public func capturedFlow(id: Int) -> HTTPFlow? {
        flushPending()
        return indexById[id].map { flows[$0] }
    }
}

// MARK: Rules and repeating a request

extension NetworkViewModel {
    public func addRule(_ rule: NetworkRule) {
        rules.append(rule)
        commitRules()
    }

    public func updateRule(_ rule: NetworkRule) {
        guard let index = rules.firstIndex(where: { $0.id == rule.id }) else { return }
        rules[index] = rule
        commitRules()
    }

    public func removeRule(id: UUID) {
        rules.removeAll { $0.id == id }
        commitRules()
    }

    public func removeAllRules() {
        rules = []
        commitRules()
    }

    /// How many requests a rule has answered or changed since the app started.
    public func hits(of rule: NetworkRule) -> Int { ruleSet.hits(of: rule.id) }

    private func commitRules() {
        ruleSet.rules = rules
        if let defaults, let data = try? JSONEncoder().encode(rules) { defaults.set(data, forKey: Self.rulesKey) }
    }

    /// Sends a request again, as it was or with changes, and records the answer in the list. It goes from this Mac, not
    /// through the proxy, and does not follow redirects: what is shown is the answer to this request.
    @discardableResult
    public func repeatRequest(_ original: HTTPFlow, method: String? = nil, url: String? = nil, headers: [HTTPHeader]? = nil,
                              body: Data? = nil) async -> HTTPFlow {
        let address = url ?? original.urlString
        var flow = HTTPFlow(id: nextReplayId(), startedAt: Date(), client: replayClient(for: original), scheme: "https", host: "",
                            port: 443, method: (method ?? original.method).uppercased(), path: "/")
        guard let target = URL(string: address), let host = target.host else {
            flow.state = .failed
            flow.error = "“\(address)” is not an address"
            receive(flow)
            return flow
        }
        let scheme = target.scheme ?? "https"
        flow.scheme = scheme
        flow.host = host
        flow.port = target.port ?? (scheme == "https" ? 443 : 80)
        flow.path = (target.path.isEmpty ? "/" : target.path) + (target.query.map { "?" + $0 } ?? "")

        var request = URLRequest(url: target, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
        request.httpMethod = flow.method
        // headers about the connection and the length belong to the connection that is made now
        let skipped: Set<String> = ["host", "content-length", "connection", "proxy-connection", "proxy-authorization", "transfer-encoding",
                                    "accept-encoding"]
        flow.requestHeaders = (headers ?? original.requestHeaders).filter { !skipped.contains($0.name.lowercased()) }
        for header in flow.requestHeaders { request.addValue(header.value, forHTTPHeaderField: header.name) }
        let sent = body ?? (original.isRequestBodyTruncated ? Data() : FlowFormatter.requestBody(of: original))
        if !sent.isEmpty, !["GET", "HEAD"].contains(flow.method) { request.httpBody = sent }
        flow.requestBody = request.httpBody ?? Data()
        flow.requestBodySize = flow.requestBody.count

        let configuration = URLSessionConfiguration.ephemeral
        // not the Mac's proxy: with a simulator captured that is this one, and a repeat would go through itself
        configuration.connectionProxyDictionary = [:]
        configuration.httpShouldSetCookies = false
        let session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        flow.requestSentAt = Date()
        do {
            let (data, response) = try await session.data(for: request)
            let http = response as? HTTPURLResponse
            flow.firstByteAt = Date()
            flow.status = http?.statusCode
            flow.reason = http.map { MockResponse.reason($0.statusCode) }
            flow.responseHeaders = (http?.allHeaderFields ?? [:]).compactMap { key, value in
                (key as? String).map { HTTPHeader($0, String(describing: value)) }
            }.sorted { $0.name < $1.name }
            flow.responseBody = data.prefix(flow.bodyLimit).isEmpty ? Data() : Data(data.prefix(flow.bodyLimit))
            flow.responseBodySize = data.count
            flow.state = .complete
        } catch {
            flow.state = .failed
            flow.error = error.localizedDescription
        }
        flow.finishedAt = Date()
        receive(flow)
        return flow
    }

    private func nextReplayId() -> Int {
        replayCounter += 1
        return replayCounter
    }

    /// A repeat belongs to the device of the request when that device is being captured: otherwise the list would not show it.
    private func replayClient(for original: HTTPFlow) -> ClientInfo {
        let owner = deviceId(of: original)
        return ClientInfo(app: "Deckhand (repeat)", deviceId: owner.flatMap { captured[$0] != nil ? $0 : nil })
    }
}

private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

public enum RadioError: Error, LocalizedError, Equatable {
    case notRunningAndroid(String)
    case noSDK

    public var errorDescription: String? {
        switch self {
        case .notRunningAndroid(let name): "\(name) is not a running Android device: only those have radios to switch."
        case .noSDK: AndroidSDK.notFound
        }
    }
}
