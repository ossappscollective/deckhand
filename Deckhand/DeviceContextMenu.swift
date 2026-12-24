import DeckhandCore
import SwiftUI

/// What a right click on the picture of a device offers: copying what names it, and the actions that are used most.
struct DeviceContextMenu: View {
    let device: Device
    @Environment(DeviceToolsViewModel.self) private var tools
    @Environment(DeviceListViewModel.self) private var list
    @Environment(AppToolsController.self) private var appTools

    private var running: Bool { device.state == .running }

    var body: some View {
        Button("Copy Name") { Clipboard.copy(device.name) }
        if device.platform == .android, let serial = device.serial {
            Button("Copy Serial") { Clipboard.copy(serial) }
        } else if device.platform == .ios {
            Button("Copy UDID") { Clipboard.copy(device.id) }
        }
        Button("Copy Device Info") {
            Task { Clipboard.copy(await DeviceInfoReader(locateSDK: { Preferences.locateSDK() }).read(device).text) }
        }
        if device.platform == .android {
            Menu("App Tools") {
                let current = appTools.forwarding(for: device)
                Section("Forward the port with adb reverse") {
                    ForEach(AppToolsForwarding.Mode.allCases, id: \.self) { mode in
                        Button {
                            appTools.setForwarding(mode, for: device)
                        } label: {
                            Text((mode == current ? "✓ " : "") + Self.title(of: mode, global: appTools.forwardsToAndroid))
                        }
                    }
                }
            }
        }
        if running {
            Divider()
            if DeviceTool.screenshot.isSupported(for: device) {
                Button("Screenshot") { run(.screenshot) }
            }
            if DeviceTool.startRecording.isSupported(for: device) {
                if tools.isRecording(device) {
                    Button("Stop Recording") { run(.stopRecording) }
                } else {
                    Button("Start Recording") { run(.startRecording) }
                }
            }
            if DeviceTool.rotate.isSupported(for: device) {
                Menu("Rotate") {
                    Button("Left") { run(.rotateLeft) }
                    Button("Right") { run(.rotate) }
                }
            }
        }
        if !device.isPhysical, device.state != .booting {
            Divider()
            if running {
                Button("Restart") { Task { await list.perform(.restart, on: device) } }
                Button("Cold Boot") { Task { await list.perform(.coldBoot, on: device) } }
                Button("Stop") { Task { await list.perform(.stop, on: device) } }
            }
        } else if running, DeviceTool.reboot.isSupported(for: device) {
            Divider()
            Button("Reboot") { run(.reboot) }
        }
        DriveMenuItems(device: device)
        if device.isWireless {
            if !running { Divider() }
            Button("Disconnect") { Task { await list.disconnect(device) } }
        }
    }

    private static func title(of mode: AppToolsForwarding.Mode, global: Bool) -> String {
        switch mode {
        case .followGlobal: "Default (\(global ? "on" : "off"), as in Settings)"
        case .on: "On"
        case .off: "Off"
        }
    }

    private func run(_ tool: DeviceTool) {
        Task { await tools.perform(tool, on: device) }
    }
}
