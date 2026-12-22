public enum Platform: String, Sendable, CaseIterable {
    case ios
    case android
}

public enum DeviceState: Sendable, Equatable {
    case stopped
    case booting
    case running
    /// Physical device that is attached but not usable yet (unauthorized, offline, unpaired).
    case unavailable
}

public enum DeviceAction: Sendable {
    case start
    /// Android only: starts with the opposite of the global "mute audio" option. Plain start on iOS.
    case startWithAlternateAudio
    /// Starts without the device's own window, so the mirror in Deckhand is the only screen: `-no-window` on Android,
    /// and on iOS the Simulator app is not opened.
    case startHeadless
    case stop
    /// Stops the device and starts it again from its saved state, in the mode it ran in: a device without a window comes back without one.
    case restart
    case coldBoot
    case erase
}

public struct Device: Identifiable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let platform: Platform
    public let osVersion: String
    public let state: DeviceState
    public let serial: String?
    public let isPhysical: Bool
    /// Why a physical device is `.unavailable`, ready to show to the user.
    public let statusNote: String?

    public init(id: String, name: String, platform: Platform, osVersion: String, state: DeviceState,
                serial: String? = nil, isPhysical: Bool = false, statusNote: String? = nil) {
        self.id = id
        self.name = name
        self.platform = platform
        self.osVersion = osVersion
        self.state = state
        self.serial = serial
        self.isPhysical = isPhysical
        self.statusNote = statusNote
    }

    /// An Android phone that adb reaches over Wi-Fi (`192.168.1.5:5555`, or a name from wireless debugging's pairing),
    /// which can be disconnected from here.
    public var isWireless: Bool {
        guard platform == .android, isPhysical, let serial else { return false }
        return serial.contains(":") || serial.hasPrefix("adb-")
    }

    public func withState(_ newState: DeviceState) -> Device {
        Device(id: id, name: name, platform: platform, osVersion: osVersion, state: newState, serial: serial,
               isPhysical: isPhysical, statusNote: statusNote)
    }
}
