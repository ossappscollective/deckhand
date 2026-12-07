import Foundation

/// How hard the scrcpy stream of an Android device is pushed: a lighter stream reaches a phone on Wi-Fi sooner.
public enum MirrorQuality: String, CaseIterable, Sendable {
    case automatic
    case high
    case balanced
    case fast

    public struct Profile: Equatable, Sendable {
        public let maxSize: Int
        public let bitRate: Int
        public let maxFps: Int
    }

    public var title: String {
        switch self {
        case .automatic: "Automatic"
        case .high: "High quality"
        case .balanced: "Balanced"
        case .fast: "Fast (lowest delay)"
        }
    }

    /// A device on Wi-Fi has an `ip:port` serial; USB, emulators and mDNS-less serials do not.
    public static func isWireless(serial: String) -> Bool {
        serial.contains(":") && !serial.hasPrefix("emulator-")
    }

    public func profile(serial: String) -> Profile {
        switch self {
        case .automatic: Self.isWireless(serial: serial) ? MirrorQuality.balanced.profile(serial: serial) : MirrorQuality.high.profile(serial: serial)
        case .high: Profile(maxSize: 1600, bitRate: 12_000_000, maxFps: 60)
        case .balanced: Profile(maxSize: 1024, bitRate: 6_000_000, maxFps: 60)
        case .fast: Profile(maxSize: 800, bitRate: 3_000_000, maxFps: 30)
        }
    }
}
