import Foundation

/// Gives each running Android device a way to the app tools channel: the app on the device always dials `127.0.0.1:<port>`, and
/// `adb reverse` joins that to a listener of this Mac that is the device's own, so the app is known to be on that device. The reverse is
/// lost when adb restarts or the device reboots, so it is checked on every pass.
///
/// A device that is not to be forwarded (`shouldForward`) gets no reverse and no listener of its own, and the mapping that this made
/// earlier is taken away. Its apps reach Deckhand another way: an emulator dials `10.0.2.2:<port>` (the main listener), a phone dials the
/// address of this Mac.
public final class AppToolsAndroidLink: @unchecked Sendable {
    private let server: AppToolsServer
    private let runner: any ShellRunner
    private let locateSDK: @Sendable () -> AndroidSDK?
    private let shouldForward: @Sendable (Device) -> Bool
    private let isHostPortOpen: @Sendable (UInt16) -> Bool
    private let lock = NSLock()
    private var hostPorts: [String: UInt16] = [:]
    private var serials: [String: String] = [:]
    /// The devices that are not forwarded and whose old mappings were looked at.
    private var cleaned: Set<String> = []
    /// The port the app dials on the device.
    public let devicePort: UInt16

    public init(server: AppToolsServer, devicePort: UInt16, runner: any ShellRunner = ProcessShellRunner(),
                shouldForward: @escaping @Sendable (Device) -> Bool = { _ in true },
                isHostPortOpen: @escaping @Sendable (UInt16) -> Bool = AppToolsAndroidLink.accepts, locateSDK: @escaping @Sendable () -> AndroidSDK?) {
        self.server = server
        self.devicePort = devicePort
        self.runner = runner
        self.shouldForward = shouldForward
        self.isHostPortOpen = isHostPortOpen
        self.locateSDK = locateSDK
    }

    /// Whether something on this Mac accepts connections on `port`.
    public static func accepts(_ port: UInt16) -> Bool {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return true }
        defer { close(descriptor) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = UInt32(INADDR_LOOPBACK).bigEndian
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } == 0
        }
    }

    public func isReady(deviceId: String) -> Bool { lock.withLock { hostPorts[deviceId] != nil } }

    /// One pass over the devices that are running: sets up the ones that came up and are to be forwarded, and lets go of the ones that
    /// went or are not to be forwarded (any more).
    public func sync(_ devices: [Device]) async {
        let present = devices.filter { $0.platform == .android && $0.state == .running && $0.serial != nil }
        let forwarded = present.filter(shouldForward)
        for id in lock.withLock({ Array(hostPorts.keys) }) where !forwarded.contains(where: { $0.id == id }) {
            await release(id)
        }
        guard let sdk = locateSDK() else { return }
        // a device that is not forwarded may have a mapping from an earlier run of Deckhand: one that leads nowhere is taken away
        let idle = present.filter { device in !forwarded.contains(where: { $0.id == device.id }) }
        lock.withLock { cleaned = cleaned.filter { id in idle.contains { $0.id == id } } }
        for device in idle {
            guard let serial = device.serial, lock.withLock({ cleaned.insert(device.id).inserted }) else { continue }
            await removeDeadMapping(serial: serial, adb: sdk.adbPath)
        }
        for device in forwarded {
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

    /// Takes away the reverse of the app tools port when its host port is one that nothing on this Mac listens on any more (the listener of
    /// a Deckhand that has ended): a reverse to a port that is open is somebody's, and stays.
    private func removeDeadMapping(serial: String, adb: String) async {
        let list = (try? await runner.run(adb, ["-s", serial, "reverse", "--list"])) ?? ""
        for line in list.split(whereSeparator: \.isNewline) {
            guard let match = line.firstMatch(of: /tcp:(\d+)\s+tcp:(\d+)/), UInt16(match.1) == devicePort,
                  let hostPort = UInt16(match.2), !isHostPortOpen(hostPort) else { continue }
            _ = try? await runner.run(adb, ["-s", serial, "reverse", "--remove", "tcp:\(devicePort)"])
            return
        }
    }

    /// Stops the listener of the device, and takes the reverse away when it is ours: it goes to the port of that listener (a reverse
    /// of the same port that somebody else made, to a Metro or a daemon of their own, is left).
    private func release(_ deviceId: String) async {
        let (serial, hostPort) = lock.withLock { () -> (String?, UInt16?) in
            (serials.removeValue(forKey: deviceId), hostPorts.removeValue(forKey: deviceId))
        }
        server.stopListening(boundDeviceId: deviceId)
        guard let serial, let hostPort, let sdk = locateSDK() else { return }
        let list = (try? await runner.run(sdk.adbPath, ["-s", serial, "reverse", "--list"])) ?? ""
        guard list.contains("tcp:\(devicePort) tcp:\(hostPort)") else { return }
        _ = try? await runner.run(sdk.adbPath, ["-s", serial, "reverse", "--remove", "tcp:\(devicePort)"])
    }
}
