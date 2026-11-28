import DeckhandCore

/// The devices a tool acts on: the focused device alone, or every running device on the stage.
struct ToolTargets {
    let devices: [Device]

    var isGroup: Bool { devices.count > 1 }

    /// The device a tool that cannot act on a group (an app list, a shell) is about; the focused one comes first.
    var primary: Device { devices[0] }

    /// Whether any of the devices can do one of these.
    func offers(_ candidates: DeviceTool...) -> Bool {
        devices.contains { device in candidates.contains { $0.isSupported(for: device) } }
    }

    func includes(_ platform: Platform) -> Bool { devices.contains { $0.platform == platform } }
}
