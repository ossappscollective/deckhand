import Foundation

/// A radio or connection of an Android device that can be switched on and off from the shell, to test an app without it.
public enum AndroidRadio: String, CaseIterable, Sendable, Identifiable {
    case wifi, data, bluetooth, nfc, airplane

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .wifi: "Wi-Fi"
        case .data: "Mobile Data"
        case .bluetooth: "Bluetooth"
        case .nfc: "NFC"
        case .airplane: "Airplane Mode"
        }
    }

    public var symbol: String {
        switch self {
        case .wifi: "wifi"
        case .data: "antenna.radiowaves.left.and.right"
        case .bluetooth: "dot.radiowaves.right"
        case .nfc: "wave.3.right"
        case .airplane: "airplane"
        }
    }

    /// What is typed in the guest's shell to switch it. Airplane mode is a state of the connectivity service, not of a radio.
    func command(enabled: Bool) -> String {
        let verb = enabled ? "enable" : "disable"
        switch self {
        case .airplane: return "cmd connectivity airplane-mode \(verb)"
        default: return "svc \(rawValue) \(verb)"
        }
    }

    /// The setting that says whether it is on, as `settings get <namespace> <key>` takes it. Airplane mode is on when its setting is.
    var setting: (namespace: String, key: String) {
        switch self {
        case .wifi: ("global", "wifi_on")
        case .data: ("global", "mobile_data")
        case .bluetooth: ("global", "bluetooth_on")
        case .nfc: ("secure", "nfc_on")
        case .airplane: ("global", "airplane_mode_on")
        }
    }

    /// One shell line that prints `<radio>=<value>` for each radio.
    static var stateScript: String {
        allCases.map { "echo \($0.rawValue)=$(settings get \($0.setting.namespace) \($0.setting.key))" }.joined(separator: "; ")
    }

    /// The radios the guest answered for: a radio it has no setting for (an emulator has no NFC) is left out.
    static func states(fromScript output: String) -> [AndroidRadio: Bool] {
        var states: [AndroidRadio: Bool] = [:]
        for line in output.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2, let radio = AndroidRadio(rawValue: parts[0]), let value = Int(parts[1]) else { continue }
            states[radio] = value != 0
        }
        return states
    }
}
