import Foundation

extension AppToolsApp {
    /// Whether this app can be the one running on `device`. An app says it is on a simulator (`udid`), or came in by the listener of
    /// an Android device; an app that says neither (an emulator that dials 10.0.2.2, a phone on Wi-Fi) fits any device of its platform.
    public func fits(_ device: Device) -> Bool {
        guard platform == device.platform.rawValue else { return false }
        if let udid, udid != device.id { return false }
        if let boundDeviceId, boundDeviceId != device.id { return false }
        // an emulator found from its process: by its AVD (the id of the device in Deckhand), or by its serial
        if avd != nil || serial != nil {
            guard avd == device.id || (serial != nil && serial == device.serial) else { return false }
        }
        return true
    }

    /// An app that names its device beats one that fits only because it names none.
    func isPinned(to device: Device) -> Bool {
        fits(device) && (udid == device.id || boundDeviceId == device.id || avd == device.id || (serial != nil && serial == device.serial))
    }

    /// The app `reference` names: its id, or a part of its name.
    func matches(_ reference: String) -> Bool {
        let lowered = reference.lowercased()
        return id.lowercased() == lowered || name.lowercased().contains(lowered)
    }
}

public enum AppToolsSelection {
    /// The one app a call goes to: of those that fit `device` (when there is one) and match `reference` (when there is one). An
    /// app pinned to the device wins over those that only fit it. Throws what the caller can act on.
    public static func choose(_ apps: [AppToolsApp], device: Device?, reference: String?, label: (AppToolsApp) -> String = { $0.name }) throws -> AppToolsApp {
        var candidates = apps
        if let reference, !reference.isEmpty {
            candidates = candidates.filter { $0.matches(reference) }
            if candidates.isEmpty { throw MCPToolError("No connected app matches “\(reference)”. app_tools lists them.") }
        }
        if let device {
            let fitting = candidates.filter { $0.fits(device) }
            if fitting.isEmpty {
                throw MCPToolError(apps.isEmpty ? noApp : "No connected app is on \(device.name). app_tools lists the apps that are connected.")
            }
            let pinned = fitting.filter { $0.isPinned(to: device) }
            candidates = pinned.isEmpty ? fitting : pinned
        }
        guard !candidates.isEmpty else { throw MCPToolError(noApp) }
        guard candidates.count == 1 else {
            throw MCPToolError("Several apps are connected; say which with “app” (a name, or an id) or “device”: "
                + candidates.map { "\(label($0)) (\($0.id))" }.joined(separator: ", "))
        }
        return candidates[0]
    }

    static let noApp = "No app with tools is connected. The app has to be a development build that connects to Deckhand "
        + "(Settings › MCP › App tools turns the channel on); app_tools says what is connected."
}
