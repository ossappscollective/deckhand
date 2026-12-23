import Foundation

/// The MCP face of Deckhand: its devices and tools, offered to an AI that drives them. It shares the app's own models, so
/// what an agent starts, captures or installs is what the window shows, and the other way round.
public struct DeckhandMCP: Sendable {
    let devices: DeviceListViewModel
    let tools: DeviceToolsViewModel
    let network: NetworkViewModel
    let camera: VirtualCameraViewModel
    let apkLibrary: ApkLibraryViewModel
    let inspector: InspectorService
    let runner: any ShellRunner
    let locateSDK: @Sendable () -> AndroidSDK?
    let screen: DeviceScreen
    let input: DeviceInput
    let logs: LogSnapshot
    let appData: AppDataService
    let services: DeviceServices
    let flows: FlowRecordingViewModel
    let hierarchy: AndroidHierarchy?
    let location: LocationViewModel?
    let sharing: DeviceSharing?
    let cameraStore: AndroidCameraStore
    let sharedFolders: @Sendable () -> [URL]
    let inApp: AppToolsServer?

    public init(devices: DeviceListViewModel, tools: DeviceToolsViewModel, network: NetworkViewModel,
                camera: VirtualCameraViewModel, apkLibrary: ApkLibraryViewModel, inspector: InspectorService,
                flows: FlowRecordingViewModel, hierarchy: AndroidHierarchy? = nil, location: LocationViewModel? = nil,
                sharing: DeviceSharing? = nil, cameraStore: AndroidCameraStore = AndroidCameraStore(), sharedFolders: @escaping @Sendable () -> [URL] = { [] }, inApp: AppToolsServer? = nil,
                runner: any ShellRunner = ProcessShellRunner(), streamer: any ByteStreaming = ProcessByteStreamer(),
                locateBaguette: @escaping @Sendable () -> String? = { SimulatorInputSession.locate() },
                locateSDK: @escaping @Sendable () -> AndroidSDK?) {
        self.devices = devices
        self.tools = tools
        self.network = network
        self.camera = camera
        self.apkLibrary = apkLibrary
        self.inspector = inspector
        self.runner = runner
        self.locateSDK = locateSDK
        screen = DeviceScreen(runner: runner, streamer: streamer, locateBaguette: locateBaguette, reader: hierarchy, locateSDK: locateSDK)
        input = DeviceInput(runner: runner, screen: screen, locateBaguette: locateBaguette, locateSDK: locateSDK)
        logs = LogSnapshot(runner: runner, locateSDK: locateSDK)
        appData = AppDataService(runner: runner, streamer: streamer, locateSDK: locateSDK)
        services = DeviceServices(runner: runner, locateSDK: locateSDK)
        self.flows = flows
        self.hierarchy = hierarchy
        self.location = location
        self.sharing = sharing
        self.cameraStore = cameraStore
        self.sharedFolders = sharedFolders
        self.inApp = inApp
        let (screen, input, services) = (screen, input, services)
        let callApp = inApp.map { server in
            { @Sendable (device: Device, tool: String, args: [JSONValue]) async throws -> JSONValue? in
                try await Self.callAppTool(on: server, device: device, tool: tool, args: args)
            }
        }
        Task { @MainActor in
            flows.attach(screen: screen, input: input, reader: hierarchy, launch: { app, device in
                await tools.perform(.launch(app: app), on: device)
                if let message = await tools.message(for: device), message.isError { throw MCPToolError(message.text) }
            }, callApp: callApp, foreground: { await services.foregroundApp(on: $0) })
        }
    }

    public static let instructions = """
        Deckhand drives iOS Simulators, Android emulators and attached phones on this Mac.

        Start with list_devices; every other tool takes a device from it (id, serial or name). Boot one with device_start.
        Run simulators and emulators headless: device_start opens no window by default (mode "headless"), so nothing takes the
        focus of the person at the Mac, who can still watch the device in Deckhand's own window. Ask for mode "window" only when
        the person wants to see it in the Simulator app or the emulator's window.
        To work on the screen: screenshot shows it, ui_tree lists what is on it with the pixel position of each element,
        tap_element taps one by its label (tap, swipe, type_text and press_key take pixel coordinates of the screenshot).
        Look again after each action: screens change. get_logs reads the device log, and network_start with
        network_requests records the HTTP(S) traffic of a device, with bodies.
        """

    public func makeServer(version: String, gate: (any MCPGate)? = nil) -> MCPServer {
        var all: [MCPTool] = []
        all += deviceTools()
        all += screenTools()
        all += waitTools()
        all += viewTools()
        all += appTools()
        all += appDataTools()
        all += serviceTools()
        all += flowTools()
        all += designTools()
        all += environmentTools()
        all += locationTools()
        all += logTools()
        all += networkTools()
        all += cameraTools()
        all += apkTools()
        all += sharingTools()
        all += inAppTools()
        all += scriptFlowTools()
        return MCPServer(name: "deckhand", version: version, instructions: Self.instructions, tools: all, gate: gate)
    }

    /// Ends what the tools keep open between calls.
    public func shutdown() {
        input.stop()
        hierarchy?.stopAll()
    }

    // MARK: Resolving a device

    @MainActor
    func allDevices() -> [Device] {
        devices.iosDevices + devices.androidDevices + devices.physicalDevices
    }

    /// The device an argument names, from the list as it is now. A device that is not running is refused unless
    /// `running` is off (to start it).
    @MainActor
    func device(_ arguments: MCPArguments, running: Bool = true) async throws -> Device {
        let reference = try arguments.optionalString("device")?.trimmingCharacters(in: .whitespaces)
        if allDevices().isEmpty { await devices.refresh() }
        var found = try match(reference)
        // the list may be a few seconds old: look again before refusing a device that was just started
        if running, found.state != .running {
            await devices.refresh()
            found = try match(reference)
        }
        guard !running || found.state == .running else {
            let hint = found.isPhysical ? (found.statusNote ?? "It is not usable") : "Start it with device_start"
            throw MCPToolError("\(found.name) is not running. \(hint).")
        }
        return found
    }

    @MainActor
    private func match(_ reference: String?) throws -> Device {
        let all = allDevices()
        guard let reference, !reference.isEmpty else {
            let running = all.filter { $0.state == .running }
            if running.count == 1 { return running[0] }
            throw MCPToolError(running.isEmpty
                ? "No device is running. Start one with device_start; list_devices shows what there is."
                : "Several devices are running; say which with “device”: " + running.map { "\($0.name) (\($0.id))" }.joined(separator: ", "))
        }
        let lowered = reference.lowercased()
        if let exact = all.first(where: { $0.id.lowercased() == lowered || $0.serial?.lowercased() == lowered })
            ?? all.first(where: { $0.name.lowercased() == lowered }) {
            return exact
        }
        let partial = all.filter { $0.name.lowercased().contains(lowered) }
        if partial.count == 1 { return partial[0] }
        throw MCPToolError(partial.isEmpty
            ? "No device matches “\(reference)”. list_devices shows what there is."
            : "“\(reference)” matches several devices: " + partial.map { "\($0.name) (\($0.id))" }.joined(separator: ", "))
    }

    /// Runs a tool of the app's own and turns what it said into a result.
    @MainActor
    func perform(_ tool: DeviceTool, on device: Device, ok: String) async throws -> MCPToolResult {
        guard tool.isSupported(for: device) else {
            throw MCPToolError("Not available for \(device.platform == .ios ? (device.isPhysical ? "an iPhone or iPad" : "an iOS simulator") : "Android devices").")
        }
        await tools.perform(tool, on: device)
        if let message = tools.message(for: device) {
            if message.isError { throw MCPToolError(message.text) }
            return .text(message.text)
        }
        return .text(ok)
    }

    static func describe(_ device: Device) -> JSONValue {
        var entry: [String: JSONValue] = [
            "id": .string(device.id), "name": .string(device.name),
            "platform": .string(device.platform.rawValue), "os": .string(device.osVersion),
            "state": .string(Self.stateName(device.state)),
            "kind": .string(device.isPhysical ? "physical" : (device.platform == .ios ? "simulator" : "emulator"))
        ]
        if let serial = device.serial { entry["serial"] = .string(serial) }
        if let note = device.statusNote { entry["note"] = .string(note) }
        return .object(entry)
    }

    static func stateName(_ state: DeviceState) -> String {
        switch state {
        case .stopped: "stopped"
        case .booting: "booting"
        case .running: "running"
        case .unavailable: "unavailable"
        }
    }

    /// A long text cut to what a model can use, saying so.
    static func clipped(_ text: String, limit: Int = 60_000) -> String {
        guard text.count > limit else { return text }
        return String(text.prefix(limit)) + "\n… cut at \(limit) characters"
    }
}
