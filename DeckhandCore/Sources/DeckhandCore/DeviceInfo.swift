import Foundation

/// What is worth knowing, and copying, about a device: its name and identifier first, then what the device says of itself.
public struct DeviceInfo: Equatable, Sendable {
    public struct Entry: Equatable, Sendable, Identifiable {
        public let label: String
        public let value: String
        public var id: String { label }

        public init(_ label: String, _ value: String) {
            self.label = label
            self.value = value
        }
    }

    public var entries: [Entry]

    public init(entries: [Entry]) {
        self.entries = entries
    }

    public func value(of label: String) -> String? { entries.first { $0.label == label }?.value }

    /// One `Label: value` line for each entry, as it is pasted into a report.
    public var text: String { entries.map { "\($0.label): \($0.value)" }.joined(separator: "\n") }
}

/// Reads the information of a device. What the list of devices already knows comes first and needs nothing; what a running device
/// tells (`getprop` and `wm` of an Android one, `simctl list` for a simulator) is added when it answers.
public struct DeviceInfoReader: Sendable {
    private let runner: any ShellRunner
    private let locateSDK: @Sendable () -> AndroidSDK?

    public init(runner: any ShellRunner = ProcessShellRunner(), locateSDK: @escaping @Sendable () -> AndroidSDK?) {
        self.runner = runner
        self.locateSDK = locateSDK
    }

    /// What every device has, without asking it anything.
    public static func basics(of device: Device) -> [DeviceInfo.Entry] {
        var entries = [DeviceInfo.Entry("Name", device.name), DeviceInfo.Entry("Kind", kind(of: device))]
        if device.platform == .android, let serial = device.serial {
            entries.append(.init("Serial", serial))
            if !device.isPhysical, let port = consolePort(ofSerial: serial) { entries.append(.init("Console port", port)) }
        }
        entries.append(.init(device.platform == .ios ? "UDID" : "ID", device.id))
        entries.append(.init("System", device.osVersion))
        return entries
    }

    public static func kind(of device: Device) -> String {
        switch (device.platform, device.isPhysical) {
        case (.android, true): "Android phone"
        case (.android, false): "Android emulator"
        case (.ios, true): "iPhone or iPad"
        case (.ios, false): "iOS simulator"
        }
    }

    public func read(_ device: Device) async -> DeviceInfo {
        var entries = Self.basics(of: device)
        switch (device.platform, device.isPhysical) {
        case (.android, _):
            if device.state == .running, let sdk = locateSDK(), let serial = device.serial,
               let output = try? await runner.run(sdk.adbPath, ["-s", serial, "shell", Self.androidScript]) {
                entries += Self.androidEntries(fromProperties: output)
            }
        case (.ios, false):
            if let output = try? await runner.run("/usr/bin/xcrun", ["simctl", "list", "devices", "--json"]) {
                entries += Self.simulatorEntries(fromList: output, udid: device.id)
            }
        case (.ios, true):
            break
        }
        return DeviceInfo(entries: entries)
    }

    // MARK: Android

    static let androidProperties = ["ro.product.manufacturer", "ro.product.model", "ro.build.version.release", "ro.build.version.sdk",
                                    "ro.build.version.security_patch", "ro.product.cpu.abi", "ro.boot.qemu.avd_name", "ro.build.type",
                                    "ro.build.fingerprint"]

    /// One `adb shell` for everything: the properties, then the size and density of the screen as `wm` says them.
    static var androidScript: String {
        "for p in \(androidProperties.joined(separator: " ")); do echo \"$p=$(getprop $p)\"; done; "
            + "echo \"wm_size=$(wm size | tail -n 1)\"; echo \"wm_density=$(wm density | tail -n 1)\""
    }

    static func androidEntries(fromProperties output: String) -> [DeviceInfo.Entry] {
        var values: [String: String] = [:]
        for line in output.split(whereSeparator: \.isNewline) {
            guard let equals = line.firstIndex(of: "=") else { continue }
            let value = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            if !value.isEmpty { values[String(line[..<equals])] = value }
        }
        var entries: [DeviceInfo.Entry] = []
        let model = [values["ro.product.manufacturer"], values["ro.product.model"]].compactMap { $0 }.joined(separator: " ")
        if !model.isEmpty { entries.append(.init("Model", model)) }
        if let release = values["ro.build.version.release"] {
            entries.append(.init("Android", release + (values["ro.build.version.sdk"].map { " (API \($0))" } ?? "")))
        }
        if let patch = values["ro.build.version.security_patch"] { entries.append(.init("Security patch", patch)) }
        if let abi = values["ro.product.cpu.abi"] { entries.append(.init("CPU", abi)) }
        if let size = screenSize(fromWM: values["wm_size"]) {
            let density = values["wm_density"].flatMap { $0.split(separator: ":").last }.map { $0.trimmingCharacters(in: .whitespaces) }
            entries.append(.init("Screen", size + (density.map { ", \($0) dpi" } ?? "")))
        }
        if let avd = values["ro.boot.qemu.avd_name"] { entries.append(.init("AVD", avd)) }
        if let type = values["ro.build.type"] { entries.append(.init("Build type", type)) }
        if let fingerprint = values["ro.build.fingerprint"] { entries.append(.init("Build", fingerprint)) }
        return entries
    }

    /// `Physical size: 1080x2400` (or `Override size: …`, which is what the screen is now) as `1080×2400`.
    static func screenSize(fromWM line: String?) -> String? {
        guard let line, let match = line.firstMatch(of: /(\d+)\s*x\s*(\d+)/) else { return nil }
        return "\(match.1)×\(match.2)"
    }

    /// The port of an emulator's console, which its serial (`emulator-5554`) carries.
    static func consolePort(ofSerial serial: String) -> String? {
        serial.hasPrefix("emulator-") ? String(serial.dropFirst("emulator-".count)) : nil
    }

    // MARK: Simulator

    static func simulatorEntries(fromList json: String, udid: String) -> [DeviceInfo.Entry] {
        guard let data = json.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let runtimes = root["devices"] as? [String: [[String: Any]]] else { return [] }
        for (runtime, devices) in runtimes {
            guard let entry = devices.first(where: { ($0["udid"] as? String) == udid }) else { continue }
            var entries: [DeviceInfo.Entry] = []
            if let type = (entry["deviceTypeIdentifier"] as? String)?.split(separator: ".").last {
                entries.append(.init("Device type", type.replacingOccurrences(of: "-", with: " ")))
            }
            if let version = runtime.split(separator: ".").last { entries.append(.init("Runtime", runtimeName(String(version)))) }
            if let path = entry["dataPath"] as? String { entries.append(.init("Data folder", path)) }
            if let booted = entry["lastBootedAt"] as? String { entries.append(.init("Last booted", booted)) }
            return entries
        }
        return []
    }

    /// `iOS-27-0` as `iOS 27.0`.
    static func runtimeName(_ identifier: String) -> String {
        let parts = identifier.split(separator: "-").map(String.init)
        guard parts.count >= 2 else { return identifier }
        return parts[0] + " " + parts.dropFirst().joined(separator: ".")
    }
}
