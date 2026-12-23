import Foundation

/// Whether an Android device gets the `adb reverse` of the app tools port (and a listener of its own): a setting for all devices, and a
/// choice for each device that follows it, or says on or off.
public enum AppToolsForwarding {
    public enum Mode: String, CaseIterable, Sendable {
        case followGlobal = "default"
        case on
        case off
    }

    /// What names a device in the settings, stable across boots: the AVD of an emulator (its serial, `emulator-5554`, changes), the
    /// serial of a phone.
    public static func key(for device: Device) -> String {
        device.isPhysical ? (device.serial ?? device.id) : device.id
    }

    public static func effective(mode: Mode, global: Bool) -> Bool {
        switch mode {
        case .followGlobal: global
        case .on: true
        case .off: false
        }
    }

    /// The choices that are kept, by device key: a missing key follows the global setting.
    public static func mode(for device: Device, in stored: [String: String]) -> Mode {
        stored[key(for: device)].flatMap(Mode.init(rawValue:)) ?? .followGlobal
    }

    /// `stored` with the choice for a device: following the global setting is the absence of a key.
    public static func setting(_ mode: Mode, for device: Device, in stored: [String: String]) -> [String: String] {
        var result = stored
        result[key(for: device)] = mode == .followGlobal ? nil : mode.rawValue
        return result
    }
}
