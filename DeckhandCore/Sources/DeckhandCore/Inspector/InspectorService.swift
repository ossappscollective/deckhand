import Darwin
import Foundation
import Observation

/// What is armed where, so that quitting can put the simulators and devices back.
final class ArmedInspector: @unchecked Sendable {
    static let shared = ArmedInspector()

    private let lock = NSLock()
    private var cleanups: [String: @Sendable () -> Void] = [:]

    func set(_ id: String, cleanup: @escaping @Sendable () -> Void) { lock.withLock { cleanups[id] = cleanup } }
    func clear(_ id: String) { lock.withLock { cleanups[id] = nil } }

    func disarmAll() {
        unlink(InspectorServer.defaultPath)
        let all = lock.withLock { cleanups }
        for (id, cleanup) in all {
            cleanup()
            clear(id)
        }
    }
}

/// The view inspector: a library inside the apps of an iOS simulator (loaded when they start), or inside a debuggable Android app
/// (attached while it runs), which tells Deckhand about their views and changes them. It sees what accessibility and the
/// device's dumps cannot: every view with its class and text, and its properties.
@MainActor
@Observable
public final class InspectorService {
    public nonisolated static let socketVariable = "DECKHAND_INSPECTOR_SOCKET"

    /// The connected apps of each simulator, by id; the one in front first.
    public private(set) var apps: [String: [InspectorApp]] = [:]
    /// The simulators the library is armed in: an app that starts there from now on loads it.
    public private(set) var armed: Set<String> = []
    public private(set) var error: String?

    private let server: InspectorServer
    private let dylib: InspectorDylib
    private let android: AndroidInspector
    private let injection: SimulatorInjection
    private let runner: any ShellRunner
    private var armedDevices: [String: Device] = [:]
    private let socketDirectory: String

    public init(server: InspectorServer = InspectorServer(), dylib: InspectorDylib = InspectorDylib(),
                android: AndroidInspector = AndroidInspector(locateSDK: { nil }),
                injection: SimulatorInjection = SimulatorInjection(), runner: any ShellRunner = ProcessShellRunner(),
                socketDirectory: String = "/tmp") {
        self.socketDirectory = socketDirectory
        self.server = server
        self.dylib = dylib
        self.android = android
        self.injection = injection
        self.runner = runner
        server.onChange = { [weak self] in Task { @MainActor in self?.refreshApps() } }
    }

    /// Whether this build of Deckhand has the inspector for this kind of device.
    public func isAvailable(for device: Device) -> Bool { device.platform == .ios ? dylib.isAvailable : android.isAvailable }

    public func isArmed(_ device: Device) -> Bool { armed.contains(device.id) }

    /// The app in front of a device that has the inspector, if any.
    public func app(on device: Device) -> InspectorApp? { apps[device.id]?.first }

    /// Where Deckhand listens for the apps of an Android device: `adb reverse` joins the device's abstract socket to it.
    func androidSocketPath(for device: Device) -> String {
        let name = String(device.id.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" ? $0 : "_" })
        return "\(socketDirectory)/deckhand-inspector-\(getuid())-\(name).sock"
    }

    // MARK: Arming

    /// iOS simulator: makes the apps that start there from now on load the library, which an app that is open must start again
    /// to have. Android: starts listening for the apps of the device; one is given the inspector with `attachAndroid`.
    public func enable(_ device: Device) async {
        guard device.state == .running, !armed.contains(device.id) else { return }
        if device.platform == .android { return enableAndroid(device) }
        guard !device.isPhysical else { return }
        do {
            let library = try dylib.install()
            try server.start()
            let udid = device.id
            let path = server.path
            try await Task.detached { [injection] in
                try injection.arm(library, on: udid)
                try injection.setEnvironment(Self.socketVariable, to: path, on: udid)
            }.value
            armed.insert(udid)
            armedDevices[udid] = device
            ArmedInspector.shared.set(udid) { [injection] in
                try? injection.disarm(library, on: udid)
                try? injection.setEnvironment(Self.socketVariable, to: nil, on: udid)
            }
            error = nil
            refreshApps()
        } catch {
            self.error = ErrorMessage.friendly(error)
        }
    }

    private func enableAndroid(_ device: Device) {
        let path = androidSocketPath(for: device)
        do {
            try server.listen(path: path, deviceId: device.id)
            armed.insert(device.id)
            armedDevices[device.id] = device
            let adb = android.adbPath
            let serial = device.serial
            ArmedInspector.shared.set(device.id) {
                unlink(path)
                if let adb, let serial { AndroidInspector.removeReverseNow(adb: adb, serial: serial) }
            }
            error = nil
        } catch {
            self.error = ErrorMessage.friendly(error)
        }
    }

    /// Takes the inspector out of the simulator again, or stops listening for the device. Apps that have it keep it until they
    /// quit.
    public func disable(_ deviceId: String) async {
        guard armed.contains(deviceId) else { return }
        let device = armedDevices[deviceId]
        if device?.platform == .android {
            server.stopListening(deviceId: deviceId)
            if let device {
                await android.detach(from: device)
                unlink(androidSocketPath(for: device))
            }
        } else if let library = try? dylib.install() {
            try? await Task.detached { [injection] in
                try injection.disarm(library, on: deviceId)
                try injection.setEnvironment(Self.socketVariable, to: nil, on: deviceId)
            }.value
        }
        armed.remove(deviceId)
        armedDevices[deviceId] = nil
        ArmedInspector.shared.clear(deviceId)
        // the socket for simulators is for them only
        if !armedDevices.values.contains(where: { $0.platform == .ios }) { server.stopListening(path: server.path) }
        refreshApps()
    }

    /// Gives a debuggable Android app the inspector, and waits for it to connect.
    public func attachAndroid(_ device: Device, package: String) async throws {
        await enable(device)
        guard armed.contains(device.id) else { throw InspectorError.app(error ?? "Could not start listening for \(device.name)") }
        if apps[device.id]?.contains(where: { $0.bundleId == package }) == true { return }
        try await android.attach(package: package, on: device, socketPath: androidSocketPath(for: device))
        for _ in 0..<40 {
            refreshApps()
            if apps[device.id]?.contains(where: { $0.bundleId == package }) == true { return }
            try await Task.sleep(for: .milliseconds(150))
        }
        throw AndroidInspectorError.failed("\(package) did not start the inspector. Its log (adb logcat -s DeckhandInspector) says why.")
    }

    /// For quitting: removes the library from every simulator without waiting on a run loop.
    public nonisolated static func disarmForQuit() {
        ArmedInspector.shared.disarmAll()
    }

    private func refreshApps() {
        // an app may connect before the arming has finished, and Deckhand may start after the app: list what is connected
        var fresh: [String: [InspectorApp]] = [:]
        for udid in Set(server.allApps().map(\.udid)) { fresh[udid] = server.apps(udid: udid) }
        if fresh != apps { apps = fresh }
    }

    // MARK: Reading and changing

    public func tree(for device: Device) async throws -> ViewTree {
        let answer = try await server.request(udid: device.id, op: "tree")
        guard let tree = InspectorTreeParser.parse(answer, app: app(on: device)?.name) else {
            throw InspectorError.app("The app described no views")
        }
        return tree
    }

    /// Starts the app in front again, so that it loads the library. The app is found by its process when the tree says which (a
    /// name is not enough: it is localized, and two apps may share it), and otherwise by the name accessibility gave.
    public func relaunchForeground(of tree: ViewTree?, on device: Device) async throws {
        let tools = SimulatorTools(runner: runner)
        if let pid = tree?.processId {
            let listing = try await runner.run("/usr/bin/xcrun", ["simctl", "spawn", device.id, "launchctl", "list"])
            if let bundleId = SimulatorProcesses.bundleId(ofProcess: pid, in: listing) {
                try await tools.relaunch(device, app: bundleId)
                return
            }
        }
        guard let name = tree?.app, !name.isEmpty else { throw InspectorError.app("There is no app in front to start again") }
        let apps = try await tools.listApps(device, includeSystem: true)
        guard let app = apps.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
            throw InspectorError.app("Could not tell which app “\(name)” is: start it from the Apps list")
        }
        try await tools.relaunch(device, app: app.id)
    }
}

/// The processes of a simulator, from `launchctl list`: `PID  Status  UIKitApplication:com.example.app[1a2b][rb-legacy]`.
enum SimulatorProcesses {
    static func bundleId(ofProcess pid: Int, in listing: String) -> String? {
        for line in listing.split(whereSeparator: \.isNewline) {
            let columns = line.split(whereSeparator: { $0 == "\t" || $0 == " " }).map(String.init)
            guard columns.count >= 3, Int(columns[0]) == pid, columns[2].hasPrefix("UIKitApplication:") else { continue }
            let label = columns[2].dropFirst("UIKitApplication:".count)
            return label.prefix { $0 != "[" }.description
        }
        return nil
    }
}

extension InspectorService: ViewEditing {
    public func properties(of node: ViewNode, on device: Device) async throws -> [ViewProperty] {
        try await properties(ref: try Self.ref(of: node), on: device)
    }

    public func set(_ key: String, to value: JSONValue, on node: ViewNode, device: Device) async throws -> [ViewProperty] {
        try await set(key, to: value, ref: try Self.ref(of: node), on: device)
    }

    public func reset(_ node: ViewNode?, on device: Device) async throws {
        try await reset(ref: node?.ref, on: device)
    }

    private static func ref(of node: ViewNode) throws -> String {
        guard let ref = node.ref else { throw InspectorError.app("This view cannot be changed: the inspector did not report it") }
        return ref
    }

    /// By the address a view had in the last tree.
    public func properties(ref: String, on device: Device) async throws -> [ViewProperty] {
        ViewProperty.parse(try await server.request(udid: device.id, op: "props", ["ref": .string(ref)]))
    }

    public func set(_ key: String, to value: JSONValue, ref: String, on device: Device) async throws -> [ViewProperty] {
        ViewProperty.parse(try await server.request(udid: device.id, op: "set",
                                                    ["ref": .string(ref), "key": .string(key), "value": value]))
    }

    public func reset(ref: String?, on device: Device) async throws {
        guard let ref else {
            // everything that was changed, in every app that has the library
            try await server.requestAll(udid: device.id, op: "reset")
            return
        }
        _ = try await server.request(udid: device.id, op: "reset", ["ref": .string(ref)])
    }
}
