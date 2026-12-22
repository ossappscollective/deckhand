import Foundation

public enum DeviceCtlParser {
    private struct Root: Decodable {
        struct Result: Decodable { let devices: [Entry] }
        let result: Result
    }

    private struct Entry: Decodable {
        struct Connection: Decodable { let pairingState: String?; let state: String? }
        struct Hardware: Decodable {
            let reality: String?
            /// What Xcode 27.3's `devicectl` calls `reality` (the column is "Fidelity"), with `reality` left out of the JSON.
            let fidelity: String?
            let udid: String?
            let marketingName: String?
            let platform: String?
        }
        struct State: Decodable { let name: String? }
        struct Version: Decodable { let stringValue: String? }
        struct Software: Decodable { let osVersionNumber: Version? }
        struct Properties: Decodable {
            let connection: Connection?
            let hardware: Hardware?
            let software: Software?
            let state: State?
        }
        let identifier: String
        let properties: Properties?
    }

    static let unreachableNote = "Not reachable — unlock the phone, check the cable and tap Trust if it asks"

    /// Physical iPhones and iPads from `devicectl list devices`. Simulators are skipped.
    public static func parseDevices(json: String) throws -> [Device] {
        try JSONDecoder().decode(Root.self, from: Data(json.utf8)).result.devices.compactMap { entry in
            guard let hardware = entry.properties?.hardware, (hardware.fidelity ?? hardware.reality) == "physical",
                  hardware.platform == "iOS" || hardware.platform == "iPadOS" else { return nil }
            let paired = entry.properties?.connection?.pairingState == "paired"
            // paired, but CoreDevice cannot reach it: locked, asleep, or the cable or trust is broken
            let reachable = entry.properties?.connection?.state != "unavailable"
            let name = entry.properties?.state?.name ?? hardware.marketingName ?? "iOS device"
            let version = entry.properties?.software?.osVersionNumber?.stringValue
            return Device(id: hardware.udid ?? entry.identifier, name: name, platform: .ios,
                          osVersion: version.map { "iOS \($0)" } ?? "iOS", state: paired && reachable ? .running : .unavailable,
                          isPhysical: true,
                          statusNote: !paired ? "Not paired — trust this computer on the device"
                              : reachable ? nil : unreachableNote)
        }
        .sorted { $0.name < $1.name }
    }

    /// Baguette lists Android phones too, by their adb serial: `192.168.1.5:5555` or `adb-<serial>-x7Yz._adb-tls-connect._tcp`.
    private static func isAdbSerial(_ id: String) -> Bool { id.contains(":") || id.hasPrefix("adb-") }

    /// Physical iPhones and iPads from `baguette list` (one JSON object a line). Baguette reads them from CoreDevice itself,
    /// so it can see a phone that `devicectl` does not list (an Xcode that is not the one `xcode-select` names, say).
    public static func parseBaguetteDevices(_ output: String) -> [Device] {
        struct Line: Decodable {
            let udid: String
            let name: String?
            let state: String?
            let reality: String?
            let model: String?
        }
        return output.split(whereSeparator: \.isNewline).compactMap { line -> Device? in
            guard let entry = try? JSONDecoder().decode(Line.self, from: Data(line.utf8)), entry.reality == "physical",
                  !isAdbSerial(entry.udid) else { return nil }
            let reachable = entry.state != "unavailable"
            return Device(id: entry.udid, name: entry.name ?? entry.model ?? "iOS device", platform: .ios, osVersion: "iOS",
                          state: reachable ? .running : .unavailable, isPhysical: true,
                          statusNote: reachable ? nil : unreachableNote)
        }
        .sorted { $0.name < $1.name }
    }

    private struct AppsRoot: Decodable {
        struct Result: Decodable {
            struct App: Decodable {
                let bundleIdentifier: String
                let name: String?
                let defaultApp: Bool?
                let hidden: Bool?
            }
            let apps: [App]
        }
        let result: Result
    }

    private struct AppURLsRoot: Decodable {
        struct Result: Decodable {
            struct App: Decodable { let bundleIdentifier: String; let url: String? }
            let apps: [App]
        }
        let result: Result
    }

    /// Where each app is on the phone, by bundle identifier.
    public static func appURLs(json: String) -> [String: String] {
        guard let root = try? JSONDecoder().decode(AppURLsRoot.self, from: Data(json.utf8)) else { return [:] }
        return Dictionary(root.result.apps.compactMap { app in app.url.map { (app.bundleIdentifier, $0) } }, uniquingKeysWith: { first, _ in first })
    }

    private struct ProcessesRoot: Decodable {
        struct Result: Decodable {
            struct Process: Decodable { let executable: String?; let processIdentifier: Int }
            let runningProcesses: [Process]
        }
        let result: Result
    }

    /// The process that is the app's own program, and not one of its extensions or the helpers inside it.
    public static func processID(ofAppAt bundleURL: String, json: String) -> Int? {
        guard let root = try? JSONDecoder().decode(ProcessesRoot.self, from: Data(json.utf8)) else { return nil }
        let prefix = bundleURL.hasSuffix("/") ? bundleURL : bundleURL + "/"
        return root.result.runningProcesses.first { process in
            guard let executable = process.executable, executable.hasPrefix(prefix) else { return false }
            return !executable.dropFirst(prefix.count).contains("/")
        }?.processIdentifier
    }

    public static func parseApps(json: String) throws -> [InstalledApp] {
        try JSONDecoder().decode(AppsRoot.self, from: Data(json.utf8)).result.apps
            .map { InstalledApp(id: $0.bundleIdentifier, name: $0.name ?? $0.bundleIdentifier,
                                isSystem: ($0.defaultApp ?? false) || ($0.hidden ?? false)) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
}

public struct PhysicalDeviceService: Sendable {
    private let runner: any ShellRunner

    public init(runner: any ShellRunner) {
        self.runner = runner
    }

    public func listAndroid(sdk: AndroidSDK) async throws -> [Device] {
        let entries = AvdParser.parsePhysicalDevices(try await runner.run(sdk.adbPath, ["devices", "-l"]))
        return await withTaskGroup(of: (Int, Device).self) { group in
            for (index, entry) in entries.enumerated() {
                group.addTask { (index, await device(for: entry, sdk: sdk)) }
            }
            return await group.reduce(into: []) { $0.append($1) }
                .sorted { $0.0 < $1.0 }.map(\.1)
        }
    }

    /// Ends the wireless-debugging connection to a phone. The phone is only forgotten here: it can connect again.
    public func disconnectAndroid(serial: String, sdk: AndroidSDK) async throws {
        try await runner.run(sdk.adbPath, ["disconnect", serial])
    }

    /// The phones Baguette lists, for the ones `devicectl` leaves out.
    public func listIOSWithBaguette(_ executable: String) async -> [Device] {
        guard let output = try? await runner.run(executable, ["list"]) else { return [] }
        return DeviceCtlParser.parseBaguetteDevices(output)
    }

    public func listIOS() async throws -> [Device] {
        try DeviceCtlParser.parseDevices(json: try await runner.run(
            "/usr/bin/xcrun",
            ["devicectl", "list", "devices", "--timeout", "15", "-j", "-", "--omit-deprecated-fields-in-json"]))
    }

    private func device(for entry: AvdParser.PhysicalAndroidDevice, sdk: AndroidSDK) async -> Device {
        let name = entry.model ?? entry.serial
        switch entry.state {
        case "device":
            let release = try? await runner.run(sdk.adbPath, ["-s", entry.serial, "shell", "getprop", "ro.build.version.release"])
            let version = release?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            return Device(id: entry.serial, name: name, platform: .android,
                          osVersion: version.map { "Android \($0)" } ?? "Android", state: .running,
                          serial: entry.serial, isPhysical: true)
        case "unauthorized":
            return Device(id: entry.serial, name: name, platform: .android, osVersion: "Android", state: .unavailable,
                          serial: entry.serial, isPhysical: true,
                          statusNote: "Unauthorized — accept the USB debugging prompt on the device")
        default:
            return Device(id: entry.serial, name: name, platform: .android, osVersion: "Android", state: .unavailable,
                          serial: entry.serial, isPhysical: true, statusNote: "Offline — reconnect the device")
        }
    }
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
