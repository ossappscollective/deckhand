import Darwin
import Foundation
import Observation

/// What is armed in which simulator, so that quitting can put the simulators back.
final class ArmedInspector: @unchecked Sendable {
    static let shared = ArmedInspector()

    private let lock = NSLock()
    private var entries: [String: (dylib: String, injection: SimulatorInjection)] = [:]

    func set(_ udid: String, _ dylib: String, _ injection: SimulatorInjection) { lock.withLock { entries[udid] = (dylib, injection) } }
    func clear(_ udid: String) { lock.withLock { entries[udid] = nil } }

    func disarmAll() {
        unlink(InspectorServer.defaultPath)
        let all = lock.withLock { entries }
        for (udid, entry) in all {
            try? entry.injection.disarm(entry.dylib, on: udid)
            try? entry.injection.setEnvironment(InspectorService.socketVariable, to: nil, on: udid)
            clear(udid)
        }
    }
}

/// The view inspector of iOS simulators: a library loaded into the apps of a simulator, which tells Deckhand about their views
/// and changes them. It sees what accessibility cannot: every view with its class, and its properties.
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
    private let injection: SimulatorInjection
    private let runner: any ShellRunner

    public init(server: InspectorServer = InspectorServer(), dylib: InspectorDylib = InspectorDylib(),
                injection: SimulatorInjection = SimulatorInjection(), runner: any ShellRunner = ProcessShellRunner()) {
        self.server = server
        self.dylib = dylib
        self.injection = injection
        self.runner = runner
        server.onChange = { [weak self] in Task { @MainActor in self?.refreshApps() } }
    }

    /// Whether this build of Deckhand has the library to load.
    public var isAvailable: Bool { dylib.isAvailable }

    public func isArmed(_ device: Device) -> Bool { armed.contains(device.id) }

    /// The app in front of a simulator that has the library, if any.
    public func app(on device: Device) -> InspectorApp? { apps[device.id]?.first }

    // MARK: Arming

    /// Makes the apps that start in this simulator from now on load the library. Apps that are open must start again.
    public func enable(_ device: Device) async {
        guard device.platform == .ios, !device.isPhysical, device.state == .running, !armed.contains(device.id) else { return }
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
            ArmedInspector.shared.set(udid, library, injection)
            error = nil
            refreshApps()
        } catch {
            self.error = ErrorMessage.friendly(error)
        }
    }

    /// Takes the library out of the simulator again. Apps that have it keep it until they quit.
    public func disable(_ deviceId: String) async {
        guard armed.contains(deviceId) else { return }
        if let library = try? dylib.install() {
            try? await Task.detached { [injection] in
                try injection.disarm(library, on: deviceId)
                try injection.setEnvironment(Self.socketVariable, to: nil, on: deviceId)
            }.value
        }
        armed.remove(deviceId)
        ArmedInspector.shared.clear(deviceId)
        if armed.isEmpty { server.stop() }
        refreshApps()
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
