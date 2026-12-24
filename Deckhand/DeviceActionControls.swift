import SwiftUI
import DeckhandCore

/// The round start/stop button and the … menu of a device, as the popover rows and the sidebar of the window show them.
struct DeviceActionControls: View {
    @Environment(DeviceToolsViewModel.self) private var toolsModel
    @Environment(DeviceListViewModel.self) private var list
    @AppStorage(Preferences.muteAudioKey) private var muteAudio = false

    let device: Device
    /// What the round button starts a stopped device with when there is no `onStartInDeckhand`: the Deckhand window shows
    /// the mirror, so it starts headless.
    var startAction: DeviceAction = .startHeadless
    let onAction: (DeviceAction) -> Void
    /// Only the popover has a Deckhand window to open on a device it starts; elsewhere Start is already that. The round
    /// button uses it too: headless, with the mirror in the Deckhand window, is how a device starts by default.
    var onStartInDeckhand: (() -> Void)?
    var onManage: (() -> Void)?
    let onDelete: () -> Void

    var body: some View {
        HStack(spacing: 2) {
            if !device.isPhysical { primaryActionButton }
            actionMenu
        }
    }

    private var primaryActionButton: some View {
        Button {
            if device.state == .running {
                onAction(.stop)
            } else if let onStartInDeckhand {
                onStartInDeckhand()
            } else {
                onAction(startAction)
            }
        } label: {
            Image(systemName: device.state == .running ? "stop.fill" : "play.fill")
                .font(.system(size: 11))
                .frame(width: 24, height: 24)
                .background(Color.primary.opacity(0.08), in: Circle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(device.state == .running ? Color.red : Color.primary)
        .disabled(device.state == .booting)
        .help(device.state == .running ? "Stop" : onStartInDeckhand != nil ? "Start in Deckhand" : "Start")
    }

    private var actionMenu: some View {
        Menu {
            if !device.isPhysical && device.state == .stopped {
                if let onStartInDeckhand {
                    Button("Start in Deckhand", action: onStartInDeckhand)
                    Button("Start in Background") { onAction(.startHeadless) }
                } else {
                    Button("Start") { onAction(.startHeadless) }
                }
                Button("Start with \(device.platform == .ios ? "Simulator" : "Emulator") Window") { onAction(.start) }
            }
            if !device.isPhysical && device.platform == .android && device.state == .stopped {
                Button(muteAudio ? "Start with Sound" : "Start without Sound") {
                    onAction(.startWithAlternateAudio)
                }
            }
            if !device.isPhysical {
                Button("Cold Boot") { onAction(.coldBoot) }
                Button(device.platform == .ios ? "Erase" : "Wipe Data", role: .destructive) {
                    onAction(.erase)
                }
            }
            if device.state == .running {
                if !device.isPhysical { Divider() }
                if DeviceTool.screenshot.isSupported(for: device) {
                    Button("Screenshot") { runTool(.screenshot) }
                }
                if DeviceTool.startRecording.isSupported(for: device) {
                    if toolsModel.isRecording(device) {
                        Button("Stop Recording") { runTool(.stopRecording) }
                    } else {
                        Button("Start Recording") { runTool(.startRecording) }
                    }
                }
                if DeviceTool.appearance(dark: true).isSupported(for: device) {
                    Menu("Appearance") {
                        Button("Dark") { runTool(.appearance(dark: true)) }
                        Button("Light") { runTool(.appearance(dark: false)) }
                    }
                }
            }
            // Mount as Drive, Open or Eject, the Finder sidebar and the Drive tool: only a running Android device shows them
            DriveMenuItems(device: device)
            if onManage != nil || !device.isPhysical || device.isWireless { Divider() }
            if let onManage { Button("Manage…", action: onManage) }
            if device.isWireless {
                Button("Disconnect") { Task { await list.disconnect(device) } }
            }
            if !device.isPhysical {
                Button("Delete…", role: .destructive, action: onDelete)
                    .disabled(device.state != .stopped)
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Color.primary)
                .frame(width: 24, height: 24)
                .background(Color.primary.opacity(0.08), in: Circle())
        }
        // drawn by SwiftUI, not by the pop-up button of `.borderlessButton`, which keeps its own colours and ignores opacity
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
    }

    private func runTool(_ tool: DeviceTool) {
        Task { await toolsModel.perform(tool, on: device) }
    }
}
