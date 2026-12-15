import Darwin
import Foundation
import Observation

private struct SharingError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// Sharing between Android devices and iOS simulators and this Mac: what you share to Deckhand on a device arrives here (text on the clipboard, a
/// file in a folder), and the device's file picker shows the folders you chose. The helper app on each device does its part and
/// reaches `DeviceBridgeServer` through `adb reverse`; this keeps the devices that are up ready for it: the helper installed, the
/// socket listening, the `adb reverse` in place (it is lost when adb restarts or the device reboots, so it is checked again). An iOS
/// simulator needs only the share app installed: its extensions find Deckhand's one socket through a file that says where it is.
@MainActor
@Observable
public final class DeviceSharing {
    /// Something a device shared, for the settings to say what came last.
    public struct Received: Equatable, Sendable {
        public var deviceName: String
        public var summary: String
        public var date: Date
        /// Where a file was saved on this Mac.
        public var path: String?
        /// A text, as far as the first 100 000 characters.
        public var text: String?
    }

    public private(set) var readyDeviceIds: Set<String> = []
    public private(set) var error: String?
    public private(set) var lastReceived: Received?
    /// The last things devices shared, newest first.
    public private(set) var history: [Received] = []

    private let server: DeviceBridgeServer
    private let runner: any ShellRunner
    private let locateSDK: @Sendable () -> AndroidSDK?
    private let helperAPK: @Sendable () -> String?
    private let devices: @MainActor () -> [Device]
    private let isEnabled: @Sendable () -> Bool
    private let socketDirectory: String
    private let interval: Duration
    private let makeToken: @Sendable () -> String
    private let iosApp: IOSShareApp
    private let configPath: String
    private var task: Task<Void, Never>?
    private var failures: [String: (message: String, at: ContinuousClock.Instant)] = [:]
    private var knownDevices: [String: Device] = [:]

    public init(server: DeviceBridgeServer, runner: any ShellRunner = ProcessShellRunner(),
                locateSDK: @escaping @Sendable () -> AndroidSDK?, helperAPK: @escaping @Sendable () -> String?,
                devices: @escaping @MainActor () -> [Device], isEnabled: @escaping @Sendable () -> Bool,
                socketDirectory: String = "/tmp", interval: Duration = .seconds(6),
                makeToken: @escaping @Sendable () -> String = { UUID().uuidString }, iosApp: IOSShareApp = IOSShareApp(),
                configPath: String = NSHomeDirectory() + "/Library/Application Support/Deckhand/Sharing/ios.json") {
        self.iosApp = iosApp
        self.configPath = configPath
        self.server = server
        self.runner = runner
        self.locateSDK = locateSDK
        self.helperAPK = helperAPK
        self.devices = devices
        self.isEnabled = isEnabled
        self.socketDirectory = socketDirectory
        self.interval = interval
        self.makeToken = makeToken
        server.onReceive = { [weak self] share, deviceId in
            Task { @MainActor in self?.note(share, from: deviceId) }
        }
    }

    /// Starts keeping the devices ready; it follows the setting, so turning it off ends it for every device.
    public func start() {
        guard task == nil else { return }
        task = Task { [weak self] in
            while !Task.isCancelled {
                await self?.sync()
                try? await Task.sleep(for: self?.interval ?? .seconds(6))
            }
        }
    }

    public func stop() {
        task?.cancel()
        task = nil
        stopSimulatorListener()
        for id in readyDeviceIds { teardown(id) }
    }

    /// The socket the extensions of every simulator connect to.
    func simulatorSocketPath() -> String { "\(socketDirectory)/deckhand-bridge-\(getuid())-ios.sock" }

    private static let simulatorsId = "ios-simulators"

    func socketPath(for device: Device) -> String {
        let name = String(device.id.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" ? $0 : "_" })
        return "\(socketDirectory)/deckhand-bridge-\(getuid())-\(name).sock"
    }

    /// One pass: sets up the devices that came up, and lets go of those that went away or when the setting is off.
    public func sync() async {
        guard isEnabled() else {
            for id in readyDeviceIds { await release(id) }
            stopSimulatorListener()
            error = nil
            return
        }
        let running = devices().filter { $0.state == .running }
        let simulators = running.filter { $0.platform == .ios && !$0.isPhysical }
        let present = running.filter { $0.platform == .android && $0.serial != nil } + simulators
        for id in readyDeviceIds where !present.contains(where: { $0.id == id }) { teardown(id) }
        if simulators.isEmpty { stopSimulatorListener() }
        failures = failures.filter { id, _ in present.contains { $0.id == id } }
        let sdk = locateSDK()
        for device in present {
            if let failure = failures[device.id], ContinuousClock.now - failure.at < .seconds(60) { continue }
            do {
                if device.platform == .ios {
                    try await prepareSimulator(device)
                } else if let sdk {
                    try await prepare(device, sdk: sdk)
                } else {
                    throw SharingError("Android SDK not found — set path in Settings")
                }
                failures[device.id] = nil
            } catch {
                failures[device.id] = (ErrorMessage.friendly(error), .now)
            }
        }
        error = failures.values.map(\.message).first
    }

    private func prepareSimulator(_ device: Device) async throws {
        if readyDeviceIds.contains(device.id), server.isListening(deviceId: Self.simulatorsId) { return }
        try startSimulatorListener()
        try await iosApp.install(on: device.id)
        knownDevices[device.id] = device
        readyDeviceIds.insert(device.id)
    }

    private func startSimulatorListener() throws {
        guard !server.isListening(deviceId: Self.simulatorsId) else { return }
        let path = simulatorSocketPath()
        let token = makeToken()
        try server.listen(path: path, deviceId: Self.simulatorsId, token: token, namesDevice: true)
        // where the extensions in the simulators find the socket: the file is the only thing they need from Deckhand
        let config = try JSONSerialization.data(withJSONObject: ["socket": path, "token": token])
        let configPath = configPath
        do {
            try FileManager.default.createDirectory(atPath: (configPath as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try config.write(to: URL(fileURLWithPath: configPath), options: .atomic)
            chmod(configPath, 0o600)
        } catch {
            server.stopListening(deviceId: Self.simulatorsId)
            throw error
        }
        ArmedInspector.shared.set("bridge-ios") {
            unlink(path)
            unlink(configPath)
        }
    }

    private func stopSimulatorListener() {
        guard server.isListening(deviceId: Self.simulatorsId) else { return }
        server.stopListening(deviceId: Self.simulatorsId)
        try? FileManager.default.removeItem(atPath: configPath)
        ArmedInspector.shared.clear("bridge-ios")
        for id in readyDeviceIds where knownDevices[id]?.platform == .ios { teardown(id) }
    }

    private func prepare(_ device: Device, sdk: AndroidSDK) async throws {
        guard let serial = device.serial else { return }
        let adb = sdk.adbPath
        let reverse = "localabstract:\(DeviceBridgeServer.socketName)"
        let path = socketPath(for: device)
        if readyDeviceIds.contains(device.id), server.isListening(deviceId: device.id) {
            // adb forgets a reverse when it restarts, and the device when it reboots
            let list = (try? await runner.run(adb, ["-s", serial, "reverse", "--list"])) ?? ""
            if !list.contains(reverse) { _ = try await runner.run(adb, ["-s", serial, "reverse", reverse, "localfilesystem:\(path)"]) }
            return
        }
        guard let apk = helperAPK() else { throw SharingError("This build of Deckhand has no helper app for Android") }
        try await AndroidHelper(runner: runner, adbPath: adb, apk: apk).installIfNeeded(serial: serial)
        let token = makeToken()
        try server.listen(path: path, deviceId: device.id, token: token)
        do {
            _ = try await runner.run(adb, ["-s", serial, "reverse", reverse, "localfilesystem:\(path)"])
            _ = try await runner.run(adb, ["-s", serial] + Self.configureArguments(token: token))
        } catch {
            server.stopListening(deviceId: device.id)
            throw error
        }
        knownDevices[device.id] = device
        readyDeviceIds.insert(device.id)
        ArmedInspector.shared.set("bridge-\(device.id)") {
            unlink(path)
            DeviceSharing.removeReverseNow(adb: adb, serial: serial)
        }
    }

    /// Gives the helper the token that proves a request comes from the app and not from another app of the device. Only adb can
    /// send it (the receiver asks for the `DUMP` permission).
    static func configureArguments(token: String) -> [String] {
        ["shell", "am", "broadcast", "-n", "\(AndroidHelper.package)/.ConfigureReceiver", "-a", "com.deckhand.helper.CONFIGURE",
         "--es", "token", token]
    }

    /// The device is gone or sharing is off: stop listening and take the reverse away.
    private func release(_ id: String) async {
        if let device = knownDevices[id], device.platform == .android, let serial = device.serial, let adb = locateSDK()?.adbPath {
            _ = try? await runner.run(adb, ["-s", serial, "reverse", "--remove", "localabstract:\(DeviceBridgeServer.socketName)"])
        }
        teardown(id)
    }

    private func teardown(_ id: String) {
        server.stopListening(deviceId: id)
        ArmedInspector.shared.clear("bridge-\(id)")
        knownDevices[id] = nil
        readyDeviceIds.remove(id)
    }

    private func note(_ share: ReceivedShare, from deviceId: String) {
        let summary: String
        var received = Received(deviceName: knownDevices[deviceId]?.name ?? "a device", summary: "", date: .now)
        switch share {
        case .text(let text):
            summary = "text (\(text.count) characters)"
            received.text = String(text.prefix(100_000))
        case .file(let url):
            summary = url.lastPathComponent
            received.path = url.path
        }
        received.summary = summary
        lastReceived = received
        history = Array(([received] + history).prefix(20))
    }

    /// For quitting, when nothing can be awaited.
    nonisolated static func removeReverseNow(adb: String, serial: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: adb)
        process.arguments = ["-s", serial, "reverse", "--remove", "localabstract:\(DeviceBridgeServer.socketName)"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
        process.waitUntilExit()
    }
}
