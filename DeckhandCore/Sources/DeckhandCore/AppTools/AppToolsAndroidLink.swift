import Foundation

/// Gives each running Android device a way to the app tools channel: the app on the device always dials `127.0.0.1:<port>`, and
/// `adb reverse` joins that to a listener of this Mac that is the device's own, so the app is known to be on that device. (An
/// emulator that dials `10.0.2.2:<port>` reaches the main listener instead and names no device.) The reverse is lost when adb
/// restarts or the device reboots, so it is checked on every pass.
public final class AppToolsAndroidLink: @unchecked Sendable {
    private let server: AppToolsServer
    private let runner: any ShellRunner
    private let locateSDK: @Sendable () -> AndroidSDK?
    private let lock = NSLock()
    private var hostPorts: [String: UInt16] = [:]
    private var serials: [String: String] = [:]
    /// The port the app dials on the device.
    public let devicePort: UInt16

    public init(server: AppToolsServer, devicePort: UInt16, runner: any ShellRunner = ProcessShellRunner(),
                locateSDK: @escaping @Sendable () -> AndroidSDK?) {
        self.server = server
        self.devicePort = devicePort
        self.runner = runner
        self.locateSDK = locateSDK
    }

    public func isReady(deviceId: String) -> Bool { lock.withLock { hostPorts[deviceId] != nil } }

    /// One pass over the devices that are running: sets up the ones that came up and lets go of the ones that went.
    public func sync(_ devices: [Device]) async {
        let present = devices.filter { $0.platform == .android && $0.state == .running && $0.serial != nil }
        for id in lock.withLock({ Array(hostPorts.keys) }) where !present.contains(where: { $0.id == id }) {
            await release(id)
        }
        guard let sdk = locateSDK() else { return }
        for device in present {
            guard let serial = device.serial else { continue }
            do {
                try await prepare(device, serial: serial, adb: sdk.adbPath)
            } catch {
                // the device may be starting up or gone: the next pass tries again
                await release(device.id)
            }
        }
    }

    /// Lets go of every device: the listeners, and the reverses on the devices.
    public func stop() async {
        for id in lock.withLock({ Array(hostPorts.keys) }) { await release(id) }
    }

    private func prepare(_ device: Device, serial: String, adb: String) async throws {
        let reverse = "tcp:\(devicePort)"
        if !server.isListening(boundDeviceId: device.id) || !isReady(deviceId: device.id) {
            let port = try await server.listen(port: 0, boundDeviceId: device.id)
            lock.withLock {
                hostPorts[device.id] = port
                serials[device.id] = serial
            }
        }
        guard let hostPort = lock.withLock({ hostPorts[device.id] }) else { return }
        let list = (try? await runner.run(adb, ["-s", serial, "reverse", "--list"])) ?? ""
        if !list.contains("\(reverse) tcp:\(hostPort)") {
            _ = try await runner.run(adb, ["-s", serial, "reverse", reverse, "tcp:\(hostPort)"])
        }
    }

    private func release(_ deviceId: String) async {
        let (serial, known) = lock.withLock { () -> (String?, Bool) in
            let serial = serials.removeValue(forKey: deviceId)
            return (serial, hostPorts.removeValue(forKey: deviceId) != nil)
        }
        server.stopListening(boundDeviceId: deviceId)
        guard known, let serial, let sdk = locateSDK() else { return }
        _ = try? await runner.run(sdk.adbPath, ["-s", serial, "reverse", "--remove", "tcp:\(devicePort)"])
    }
}
