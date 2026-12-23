import Foundation
import DeckhandCore

nonisolated enum Preferences {
    static let sdkPathKey = "androidSdkPath"
    static let muteAudioKey = "androidMuteAudio"
    static let hostGraphicsKey = "androidHostGraphics"
    static let extraArgumentsKey = "androidExtraArguments"
    static let captureDirectoryKey = "captureDirectory"
    static let recordingFormatKey = "recordingFormat"
    static let makeGIFKey = "makeGIFWithRecordings"
    static let showPhysicalDevicesKey = "showPhysicalDevices"
    static let keepOnTopKey = "keepWindowOnTop"
    static let syncClipboardKey = "syncClipboard"
    static let keepCameraReadyKey = "keepCameraReady"
    static let logBufferKey = "logBufferLines"
    static let networkPortKey = "networkPort"
    static let terminalAppKey = "terminalApp"
    static let terminalCustomAppKey = "terminalCustomApp"
    static let menuBarIndicatorKey = "menuBarIndicator"
    static let deviceClickKey = "deviceClickOpens"
    static let routingServerKey = "locationRoutingServer"
    static let shareWithMacKey = "shareWithMac"
    static let shareDirectoryKey = "shareDirectory"
    static let sharedFoldersKey = "sharedFolders"
    static let mcpEnabledKey = "mcpEnabled"
    static let mcpPortKey = "mcpPort"
    static let mcpTokenKey = "mcpToken"
    static let mcpReadOnlyKey = "mcpReadOnly"
    static let mcpAllowDestructiveKey = "mcpAllowDestructive"
    static let appToolsEnabledKey = "appToolsEnabled"
    static let appToolsPortKey = "appToolsPort"
    static let appToolsTokenKey = "appToolsToken"
    static let appToolsForwardKey = "appToolsForwardAdb"
    static let appToolsDeviceForwardingKey = "appToolsDeviceForwarding"

    static func registerDefaults() {
        UserDefaults.standard.register(defaults: [showPhysicalDevicesKey: true, syncClipboardKey: true, hostGraphicsKey: true, logBufferKey: 50_000,
                                                    mcpPortKey: 8765, mcpAllowDestructiveKey: true, shareWithMacKey: true,
                                                    appToolsPortKey: 8099])
    }

    static var showPhysicalDevices: Bool { UserDefaults.standard.bool(forKey: showPhysicalDevicesKey) }

    static var syncClipboard: Bool { UserDefaults.standard.bool(forKey: syncClipboardKey) }

    static var androidLaunchOptions: AndroidLaunchOptions {
        let defaults = UserDefaults.standard
        return AndroidLaunchOptions(muteAudio: defaults.bool(forKey: muteAudioKey),
                                    hostGraphics: defaults.bool(forKey: hostGraphicsKey),
                                    extraArguments: defaults.string(forKey: extraArgumentsKey) ?? "")
    }

    static var shareWithMac: Bool { UserDefaults.standard.bool(forKey: shareWithMacKey) }

    /// Where a file shared from a device is saved: Downloads unless another folder is set.
    static var shareDirectory: URL {
        let stored = UserDefaults.standard.string(forKey: shareDirectoryKey) ?? ""
        let path = stored.isEmpty ? NSHomeDirectory() + "/Downloads" : (stored as NSString).expandingTildeInPath
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    /// The Mac folders that devices can read in their file picker.
    static var sharedFolders: [String] {
        get { UserDefaults.standard.stringArray(forKey: sharedFoldersKey) ?? [] }
        set { UserDefaults.standard.set(newValue, forKey: sharedFoldersKey) }
    }

    static var makesGIF: Bool { UserDefaults.standard.bool(forKey: makeGIFKey) }

    static var recordingFormat: RecordingFormat {
        RecordingFormat(rawValue: UserDefaults.standard.string(forKey: recordingFormatKey) ?? "") ?? .mp4VeryFast
    }

    static var captureDirectory: String {
        let stored = UserDefaults.standard.string(forKey: captureDirectoryKey) ?? ""
        return stored.isEmpty ? NSHomeDirectory() + "/Desktop" : (stored as NSString).expandingTildeInPath
    }

    static var terminalApp: TerminalApp {
        let defaults = UserDefaults.standard
        return TerminalApp(id: defaults.string(forKey: terminalAppKey) ?? "terminal",
                           customName: defaults.string(forKey: terminalCustomAppKey) ?? "")
    }

    /// The Valhalla server that finds routes for the Location tool: the community one unless another is set.
    static var routingServer: URL {
        let stored = (UserDefaults.standard.string(forKey: routingServerKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stored.isEmpty, let url = URL(string: stored), url.scheme?.hasPrefix("http") == true else { return Routing.publicServer }
        return url
    }

    static func locateSDK() -> AndroidSDK? {
        SDKLocator(override: UserDefaults.standard.string(forKey: sdkPathKey)).locate()
    }
}

/// What the menu bar icon says about running simulators and emulators.
enum MenuBarIndicator: String, CaseIterable {
    case iconAndCount
    case icon
    case never

    var title: String {
        switch self {
        case .iconAndCount: "Icon and number"
        case .icon: "Icon only"
        case .never: "Never"
        }
    }
}

/// Where a device opens when you click it in the menu bar popover; a double-click does the other one.
enum DeviceOpenMode: String, CaseIterable {
    /// Without a window of its own, in the Deckhand window.
    case deckhand
    /// With the Simulator app's or the emulator's own window.
    case window

    var other: DeviceOpenMode { self == .deckhand ? .window : .deckhand }

    var title: String {
        switch self {
        case .deckhand: "The Deckhand window"
        case .window: "The simulator or emulator window"
        }
    }
}
