import Foundation

public struct EmulatorService: Sendable {
    private let runner: any ShellRunner
    private let sdk: AndroidSDK
    private let launchOptions: AndroidLaunchOptions
    private let cameraSetup: @Sendable (String) -> AndroidCameraSetup
    private let avdHome: String
    private let consoleTimeout: Duration
    private let shutdownTimeout: Duration
    private let shutdownPollInterval: Duration
    private let launchFailureWindow: Duration
    private let readFile: @Sendable (String) -> String?
    private let launchDNS: @Sendable () async -> [String]?

    public init(runner: any ShellRunner, sdk: AndroidSDK,
                launchOptions: AndroidLaunchOptions = AndroidLaunchOptions(),
                avdHome: String = NSHomeDirectory() + "/.android/avd",
                consoleTimeout: Duration = .seconds(3),
                shutdownTimeout: Duration = .seconds(30),
                shutdownPollInterval: Duration = .milliseconds(500),
                launchFailureWindow: Duration = .seconds(2),
                readFile: @escaping @Sendable (String) -> String? = { try? String(contentsOfFile: $0, encoding: .utf8) },
                cameraSetup: @escaping @Sendable (String) -> AndroidCameraSetup = { _ in AndroidCameraSetup() },
                launchDNS: @escaping @Sendable () async -> [String]? = { nil }) {
        self.runner = runner
        self.sdk = sdk
        self.launchOptions = launchOptions
        self.cameraSetup = cameraSetup
        self.launchDNS = launchDNS
        self.avdHome = avdHome
        self.consoleTimeout = consoleTimeout
        self.shutdownTimeout = shutdownTimeout
        self.shutdownPollInterval = shutdownPollInterval
        self.launchFailureWindow = launchFailureWindow
        self.readFile = readFile
    }

    public func listDevices() async throws -> [Device] {
        let names = AvdParser.parseAvdNames(try await runner.run(sdk.emulatorPath, ["-list-avds"]))
        let present = try await presentAvds()
        return names.map { name in
            let info = present[name]
            return Device(id: name, name: name, platform: .android, osVersion: osVersion(for: name),
                          state: state(for: info), serial: info?.serial)
        }
    }

    /// `muteAudio` overrides the global launch option for this start only.
    public func start(_ name: String, muteAudio: Bool? = nil, extraArguments: [String] = []) async throws {
        let typed = launchOptions.arguments(muted: muteAudio) + extraArguments
        // what the person chose for the cameras of this device, unless the launch options say otherwise
        let setup = cameraSetup(name)
        // a webcam is named by the label the emulator gives it today
        let cameraArguments = setup.arguments(typed: typed, webcams: setup.usesWebcam ? await webcams() : [])
        // the emulator takes the first DNS server of the Mac and no other: when that one refuses, give it the ones that answer
        var dnsArguments: [String] = []
        if !typed.contains("-dns-server"), let servers = await launchDNS() { dnsArguments = ["-dns-server", servers.joined(separator: ",")] }
        try await runner.launchDetached(sdk.emulatorPath, ["-avd", name] + typed + cameraArguments + dnsArguments, failureWindow: launchFailureWindow)
    }

    /// The cameras of this Mac that an emulator can use.
    public func webcams() async -> [AndroidWebcam] {
        AndroidWebcam.parse((try? await runner.run(sdk.emulatorPath, ["-webcam-list"])) ?? "")
    }

    public func stop(serial: String) async throws {
        try await runner.run(sdk.adbPath, ["-s", serial, "emu", "kill"])
    }

    /// Starts the device again from nothing. One that ran without a window comes back without one: a restart does not open what the
    /// person did not want to see.
    public func coldBoot(_ device: Device) async throws {
        try await relaunch(device, extraArguments: ["-no-snapshot-load"])
    }

    /// Stops the emulator, which saves its state, and starts it again from that state.
    public func restart(_ device: Device) async throws {
        try await relaunch(device, extraArguments: [])
    }

    private func relaunch(_ device: Device, extraArguments: [String]) async throws {
        var headless = false
        if device.serial != nil { headless = await runsWithoutWindow(device) }
        try await killIfRunning(device)
        try await start(device.name, extraArguments: extraArguments + (headless ? ["-no-window"] : []))
    }

    /// Whether the emulator of this device was started with `-no-window`, as its command line says.
    func runsWithoutWindow(_ device: Device) async -> Bool {
        let processes = (try? await runner.run("/bin/ps", ["-axo", "args="])) ?? ""
        return processes.split(whereSeparator: \.isNewline).contains { line in
            let words = line.split(separator: " ").map(String.init)
            guard let index = words.firstIndex(of: "-avd"), index + 1 < words.count, words[index + 1] == device.name else { return false }
            return words.contains("-no-window")
        }
    }

    public func wipe(_ device: Device) async throws {
        try await killIfRunning(device)
        try await start(device.name, extraArguments: ["-wipe-data"])
    }

    private func killIfRunning(_ device: Device) async throws {
        guard let serial = device.serial else { return }
        try await stop(serial: serial)
        try await waitUntilDetached(serial: serial)
    }

    private func waitUntilDetached(serial: String) async throws {
        let deadline = ContinuousClock.now + shutdownTimeout
        while ContinuousClock.now < deadline {
            guard try await isAttached(serial) else { return }
            try await Task.sleep(for: shutdownPollInterval)
        }
        throw ShellError(command: "\(sdk.adbPath) -s \(serial) emu kill",
                         exitCode: 1,
                         stderr: "Emulator did not shut down in time — try again in a moment")
    }

    private func isAttached(_ serial: String) async throws -> Bool {
        AvdParser.parseEmulatorDevices(try await runner.run(sdk.adbPath, ["devices"]))
            .contains { $0.serial == serial }
    }

    private func state(for info: (serial: String, online: Bool)?) -> DeviceState {
        guard let info else { return .stopped }
        return info.online ? .running : .booting
    }

    private func presentAvds() async throws -> [String: (serial: String, online: Bool)] {
        let entries = AvdParser.parseEmulatorDevices(try await runner.run(sdk.adbPath, ["devices"]))
        let resolved = await withTaskGroup(of: (serial: String, online: Bool, name: String?).self) { group in
            for entry in entries {
                group.addTask { (entry.serial, entry.online, await consoleAvdName(for: entry.serial)) }
            }
            return await group.reduce(into: []) { $0.append($1) }
        }
        return resolved.reduce(into: [:]) { map, entry in
            if let name = entry.name { map[name] = (entry.serial, entry.online) }
        }
    }

    private func consoleAvdName(for serial: String) async -> String? {
        await withTaskGroup(of: String?.self) { group in
            group.addTask {
                let output = try? await runner.run(sdk.adbPath, ["-s", serial, "emu", "avd", "name"])
                return output.flatMap(AvdParser.parseConsoleAvdName)
            }
            group.addTask {
                try? await Task.sleep(for: consoleTimeout)
                return nil
            }
            defer { group.cancelAll() }
            return await group.next() ?? nil
        }
    }

    private func osVersion(for name: String) -> String {
        guard let ini = readFile("\(avdHome)/\(name).avd/config.ini"),
              let api = AvdParser.parseApiLevel(configIni: ini) else { return "Android" }
        return "API \(api)"
    }
}
