import AppKit
import DeckhandCore
import SwiftUI

/// The mirrors of the devices on the stage, one controller each. They are made when a pane first shows and forgotten
/// when the device leaves the stage.
@MainActor
final class MirrorStage {
    private var controllers: [String: MirrorController] = [:]
    /// Told what the person does at a mirror while a flow is being recorded.
    var flows: FlowRecordingViewModel?

    func controller(for device: Device, tools: DeviceToolsViewModel) -> MirrorController {
        if let controller = controllers[device.id] { return controller }
        let controller = MirrorController()
        controller.orientationProvider = { [weak tools] in tools?.orientation(of: $0) ?? .portrait }
        controller.showsTapsProvider = { [weak tools] in tools?.showsTaps(on: $0) ?? false }
        controller.onInput = { [weak self] input in
            guard let flows = self?.flows else { return }
            switch input {
            case .pointer(let phase, let point):
                let mapped: FlowRecorder.Phase = switch phase {
                case .down: .down
                case .move: .move
                case .up: .up
                }
                flows.pointer(mapped, x: point.x, y: point.y, on: device)
            case .text(let text): flows.typed(text, on: device)
            case .key(let key): flows.pressed(key, on: device)
            }
        }
        controllers[device.id] = controller
        return controller
    }

    func existing(_ id: String) -> MirrorController? { controllers[id] }

    /// Stops the mirrors of the devices that are not on the stage any more.
    func keep(_ ids: Set<String>) {
        for (id, controller) in controllers where !ids.contains(id) {
            controller.stop()
            controllers[id] = nil
        }
    }
}

/// The colour of a pane: the same on its header, its sidebar row and, later, the lines and requests of its device.
enum DeviceTint {
    static let colors: [Color] = [.cyan, .pink, .purple, .yellow]

    static func color(_ index: Int?) -> Color? {
        index.map { colors[$0 % colors.count] }
    }
}

/// What a pane needs to take part in a stage of several.
struct PaneChrome {
    var tint: Color
    var isFocused: Bool
    var onFocus: () -> Void
    var onRemove: () -> Void
}

// MARK: Stage

/// The panes of the devices on the stage, placed so that the pictures are as big as the window allows. A stage of one
/// fills its column like the window always did.
struct StageView: View {
    let devices: [Device]
    let workspace: HubWorkspace
    let mirrors: MirrorStage
    @Environment(DeviceToolsViewModel.self) private var tools

    static let headerHeight: CGFloat = 26
    /// Told the size of the stage whenever it changes, for fitting the window to it.
    var onMeasured: (CGSize) -> Void = { _ in }
    /// Files dropped on the stage, and whether a drag of files is over it. The stage takes the drop itself: a drop target inside
    /// another one is the only one that gets the drag, so the window's own (files) would never see it.
    var onFiles: ([URL]) -> Bool = { _ in false }
    var onFilesTargeted: (Bool) -> Void = { _ in }

    var body: some View {
        GeometryReader { geometry in
            let layout = self.layout(in: geometry.size)
            let cells = Dictionary(layout.cells.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            ZStack(alignment: .topLeading) {
                Color.black
                ForEach(devices) { device in
                    let cell = cells[device.id]
                    let frame = devices.count == 1 ? CGRect(origin: .zero, size: geometry.size) : cell?.frame ?? .zero
                    MirrorPane(device: device, controller: mirrors.controller(for: device, tools: tools),
                               chrome: devices.count > 1 ? chrome(for: device) : nil)
                        .frame(width: max(frame.width, 0), height: max(frame.height, 0))
                        .offset(x: frame.minX, y: frame.minY)
                        .opacity(cell == nil && devices.count > 1 ? 0 : 1)
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height, alignment: .topLeading)
            // animate what the user does (adding, moving, choosing a layout), not what a resize does: the picture is an NSView and
            // jumps, so the focus outline, which would follow the animation, would be seen apart from it
            .animation(.snappy(duration: 0.25), value: workspace.stage.joined(separator: "|") + workspace.arrangement.rawValue)
            .dropDestination(for: StageDrop.self) { drops, point in
                let files = drops.compactMap { drop -> URL? in if case .file(let url) = drop { url } else { nil } }
                if !files.isEmpty { return onFiles(files) }
                let ids = drops.compactMap { drop -> String? in if case .pane(let id) = drop { id } else { nil } }
                return swap(ids, at: point, in: layout)
            } isTargeted: { onFilesTargeted($0) }
            .onGeometryChange(for: CGSize.self, of: { $0.size }) { onMeasured($0) }
            // not measured while it is hidden: the window must not go by a size from before
            .onDisappear { onMeasured(.zero) }
        }
        .clipped()
    }

    private func layout(in size: CGSize) -> StageLayout {
        Self.layout(of: devices, workspace: workspace, mirrors: mirrors, tools: tools, in: size)
    }

    /// What each device needs of its pane: the shape of its picture, and its strip of buttons.
    static func items(of devices: [Device], mirrors: MirrorStage, tools: DeviceToolsViewModel) -> [StageItem] {
        devices.map { device -> StageItem in
            let picture = mirrors.controller(for: device, tools: tools).displaySize
            let aspect = picture.map { $0.height > 0 ? $0.width / $0.height : StageItem.defaultAspect } ?? StageItem.defaultAspect
            let hasBar = true
            return StageItem(id: device.id, aspect: aspect, bar: hasBar ? HubView.barHeight : 0,
                             minimumWidth: hasBar ? MirrorPane.compactBarWidth(for: device) : 0)
        }
    }

    /// The header a pane has: only when several share the stage.
    static func header(forPanes count: Int) -> CGFloat { count > 1 ? headerHeight : 0 }

    static func layout(of devices: [Device], workspace: HubWorkspace, mirrors: MirrorStage, tools: DeviceToolsViewModel,
                       in size: CGSize) -> StageLayout {
        StageLayout.make(items: items(of: devices, mirrors: mirrors, tools: tools), in: size, arrangement: workspace.arrangement,
                         autoOrder: workspace.autoOrder, header: header(forPanes: devices.count))
    }

    private func chrome(for device: Device) -> PaneChrome {
        PaneChrome(tint: DeviceTint.color(workspace.tint(of: device.id)) ?? .secondary,
                   isFocused: workspace.focus == device.id,
                   onFocus: { workspace.focus(device.id) },
                   onRemove: { workspace.remove(device.id) })
    }

    /// A pane dropped on another takes its place, and that one takes the first's: the order is the one the user chose.
    private func swap(_ ids: [String], at point: CGPoint, in layout: StageLayout) -> Bool {
        var order = layout.order
        guard let id = ids.first, workspace.contains(id), let target = layout.nearestCell(to: point)?.id, target != id,
              let from = order.firstIndex(of: id), let to = order.firstIndex(of: target) else { return false }
        order.swapAt(from, to)
        workspace.arrange(order: order + workspace.stage.filter { !order.contains($0) })
        return true
    }
}

/// What can be dropped on the stage: a pane by its handle (its id), or files from Finder.
private enum StageDrop: Transferable {
    case pane(String)
    case file(URL)

    static var transferRepresentation: some TransferRepresentation {
        ProxyRepresentation(importing: { (url: URL) in StageDrop.file(url) })
        ProxyRepresentation(importing: { (id: String) in StageDrop.pane(id) })
    }
}

/// The strip over a pane when several share the window: which device it is, a handle to drag it by, and a way to close it.
private struct PaneHeader: View {
    let device: Device
    let chrome: PaneChrome

    var body: some View {
        HStack(spacing: 6) {
            RoundedRectangle(cornerRadius: 3).fill(chrome.tint).frame(width: 9, height: 9)
            PlatformBadge(device: device)
            Text(device.name).font(.system(size: 11, weight: .semibold)).lineLimit(1)
            Circle().fill(SidebarRow.color(for: device.state)).frame(width: 7, height: 7)
            Spacer(minLength: 4)
            Button(action: chrome.onRemove) {
                Image(systemName: "xmark").font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary)
                    .frame(width: 18, height: 18).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Take \(device.name) off the view")
        }
        .padding(.horizontal, 8)
        .frame(height: StageView.headerHeight)
        .background {
            // the tint goes over the opaque window colour: alone it let the black behind the pane show through
            ZStack {
                Color(nsColor: .windowBackgroundColor)
                if chrome.isFocused { Color.accentColor.opacity(0.16) }
            }
        }
        .overlay(alignment: .top) { Rectangle().fill(chrome.isFocused ? Color.accentColor : .clear).frame(height: 2) }
        .contentShape(Rectangle())
        .onTapGesture(perform: chrome.onFocus)
        .onMiddleClick(perform: chrome.onRemove)
        .draggable(device.id) {
            Text(device.name).font(.system(size: 11, weight: .semibold)).padding(6)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
        }
        .help("Drag onto another pane to swap places")
    }
}

// MARK: Pane

/// One device on the stage: its picture and the strip of buttons under it, and when several share the window a header
/// to focus, drag and close it.
struct MirrorPane: View {
    let device: Device
    let controller: MirrorController
    /// Set when the stage has several panes; a stage of one has no header, as the window always had.
    var chrome: PaneChrome?
    @Environment(DeviceToolsViewModel.self) private var tools
    @Environment(DeviceListViewModel.self) private var list
    @Environment(VirtualCameraViewModel.self) private var camera
    @Environment(NetworkViewModel.self) private var network
    @State private var toolHelp: ToolHelp?
    @AppStorage(Preferences.keepCameraReadyKey) private var keepCameraReady = false

    private var key: String { "\(device.id)|\(device.state)" }

    private static let barSpacing: CGFloat = 4

    /// What the strip of buttons needs at its narrowest, with the keys that always stay and the menu. A pane narrower than
    /// that would have the strip overflow it.
    static func compactBarWidth(for device: Device) -> CGFloat {
        let keys: CGFloat = device.platform == .android ? 5 : 4
        let divider: CGFloat = 1
        return keys * BarKey.width + keys * barSpacing + divider + 8
    }

    var body: some View {
        VStack(spacing: 0) {
            if let chrome { PaneHeader(device: device, chrome: chrome) }
            ZStack {
                Color.black
                MirrorView(controller: controller, isFocused: chrome?.isFocused ?? true, onActivate: { chrome?.onFocus() },
                           onMiddleClick: chrome.map { chrome in { chrome.onRemove() } })
                ViewHighlightOverlay(device: device, controller: controller)
                DesignOverlay(device: device, controller: controller)
                overlay
            }
            buttonBar
        }
        .contextMenu { DeviceContextMenu(device: device) }
        .overlay { if let chrome, chrome.isFocused { Rectangle().strokeBorder(Color.accentColor.opacity(0.7), lineWidth: 1).allowsHitTesting(false) } }
        .task(id: key) {
            controller.stop()
            if device.state == .running { controller.start(device) }
            camera.watchRequests(on: device)
        }
        .task(id: "\(key)|\(keepCameraReady)") {
            if keepCameraReady { await camera.keepReady(on: device) } else { await camera.releaseReady(device.id) }
        }
        .onDisappear {
            controller.stop()
            camera.stopWatching(device.id)
            Task { await camera.releaseReady(device.id) }
        }
    }

    /// What stands over the picture: a dimmed layer so that text and buttons read on any frame, the state of the mirror
    /// in the middle, and what Deckhand is doing to the device (an install, a copy) on top of that.
    @ViewBuilder
    private var overlay: some View {
        ZStack {
            state
            if let activity = tools.activity(for: device) { ActivityCard(activity: activity) }
            if let prompt = camera.prompt, prompt.deviceId == device.id {
                CameraRequestBanner(device: device, prompt: prompt)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .padding(10)
            }
            if let issue = network.bannerIssue(for: device) {
                NetworkIssueBanner(device: device, issue: issue)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .padding(10)
            }
            if let start = tools.recordingStart(of: device) {
                RecordingBadge(device: device, start: start)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    .padding(10)
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.2), value: tools.activity(for: device))
        .animation(.easeOut(duration: 0.2), value: camera.prompt)
        .animation(.easeOut(duration: 0.2), value: network.bannerIssue(for: device))
        .animation(.easeOut(duration: 0.2), value: tools.isRecording(device))
    }

    /// What is being done to the device that takes the picture away: the mirror ends or restarts with it.
    private var ending: String? {
        switch list.busyAction(for: device) {
        case .stop: "Stopping \(device.name)…"
        case .restart, .coldBoot: "Restarting \(device.name)…"
        case .erase: device.platform == .ios ? "Erasing \(device.name)…" : "Wiping \(device.name)…"
        default: nil
        }
    }

    @ViewBuilder
    private var state: some View {
        if let ending {
            scrim {
                ProgressView().controlSize(.large)
                Text(ending).font(.title3).multilineTextAlignment(.center)
            }
        } else {
            mirrorState
        }
    }

    @ViewBuilder
    private var mirrorState: some View {
        switch controller.state {
        case .idle:
            if device.state == .running {
                EmptyView()
            } else if device.state == .booting || list.busyDeviceIds.contains(device.id) {
                scrim {
                    ProgressView().controlSize(.large)
                    Text("Starting \(device.name)…").font(.title3)
                }
            } else if device.isPhysical {
                scrim { Text("Connect and unlock the device to mirror it").font(.title3).multilineTextAlignment(.center) }
            } else {
                scrim {
                    Text("Start the device to mirror it").font(.title3).multilineTextAlignment(.center)
                    VStack(spacing: 10) {
                        Button { Task { await list.perform(.startHeadless, on: device) } } label: {
                            Label("Start", systemImage: "play.fill").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .help(device.platform == .ios
                              ? "Boots the simulator without opening the Simulator app: this mirror is its only screen"
                              : "Starts the emulator without its own window: this mirror is its only screen")
                        Button { Task { await list.perform(.start, on: device) } } label: {
                            Label("Start with Window", systemImage: "macwindow").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .help(device.platform == .ios
                              ? "Opens the Simulator app as well"
                              : "Starts the emulator with its own window as well")
                    }
                    .controlSize(.large)
                    .frame(width: 220)
                    .disabled(device.state == .unavailable)
                }
            }
        case .starting:
            scrim { ProgressView().controlSize(.large) }
        case .live:
            EmptyView()
        case .failed(let message):
            scrim {
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 28)).foregroundStyle(.yellow)
                Text(message).multilineTextAlignment(.center).foregroundStyle(.secondary)
                Button { controller.start(device) } label: {
                    Label("Retry", systemImage: "arrow.clockwise").frame(minWidth: 120)
                }
                .buttonStyle(.borderedProminent).controlSize(.large)
            }
        }
    }

    private func scrim<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(spacing: 14) { content() }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black.opacity(0.6))
            .environment(\.colorScheme, .dark)
    }

    /// The strip under the picture: navigation, power and rotation stay; what is only occasionally needed is in the menu.
    private var buttonBar: some View {
        ViewThatFits(in: .horizontal) {
            buttons(volume: true, compact: false)
            buttons(volume: false, compact: false)
            buttons(volume: false, compact: true)
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity)
        .frame(height: HubView.barHeight)
        .background(.bar)
        .disabled(controller.state != .live && device.platform == .android)
    }

    private func buttons(volume: Bool, compact: Bool) -> some View {
        HStack(spacing: Self.barSpacing) {
            if device.platform == .android {
                key(.back, "chevron.left", "Back")
                key(.home, "circle", "Home")
                key(.appSwitch, "square", "Overview")
                if volume {
                    Divider().frame(height: 20)
                    key(.volumeDown, "speaker.wave.1", "Volume down")
                    key(.volumeUp, "speaker.wave.3", "Volume up")
                }
                key(.power, "power", "Power")
            } else if controller.supportsInput, device.isPhysical {
                // a phone takes touches only: its buttons are swipes from its edges
                BarKey(symbol: "circle", help: "Home: swipe up from the bottom edge") { controller.perform(.home) }
                BarKey(symbol: "square.on.square", help: "App Switcher: swipe up from the bottom edge and hold") { controller.perform(.appSwitcher) }
                if volume {
                    Divider().frame(height: 20)
                    BarKey(symbol: "bell", help: "Notifications: swipe down from the top left") { controller.perform(.notifications) }
                    BarKey(symbol: "switch.2", help: "Control Center: swipe down from the top right") { controller.perform(.controlCenter) }
                }
            } else if controller.supportsInput {
                simulatorKey(.home, "circle", "Home")
                simulatorKey(.appSwitcher, "square.on.square", "App Switcher")
                simulatorKey(.lock, "power", "Lock")
                if volume {
                    Divider().frame(height: 20)
                    simulatorKey(.volumeDown, "speaker.wave.1", "Volume down")
                    simulatorKey(.volumeUp, "speaker.wave.3", "Volume up")
                }
            } else if let tool = controller.missingTool {
                if volume { Text("View only.").font(.system(size: 11)) }
                InstallToolButton(tool: tool, title: "Touch and keys: install \(tool.displayName)")
            } else if let notice = controller.inputNotice, volume {
                Text(notice).font(.system(size: 11))
            }
            Divider().frame(height: 20)
            if !compact {
                if DeviceTool.rotate.isSupported(for: device) {
                    BarKey(symbol: "rotate.right", help: "Rotate") { Task { await tools.perform(.rotate, on: device) } }
                }
                BarKey(symbol: "camera", help: "Screenshot") { Task { await tools.perform(.screenshot, on: device) } }
            }
            moreMenu(compact: compact)
        }
        .fixedSize()
    }

    /// What is not needed all the time: which engine draws the picture, the device's own window, a recording.
    private func moreMenu(compact: Bool) -> some View {
        Menu {
            if compact {
                if DeviceTool.rotate.isSupported(for: device) {
                    Button("Rotate") { Task { await tools.perform(.rotate, on: device) } }
                }
                Button("Screenshot") { Task { await tools.perform(.screenshot, on: device) } }
                Divider()
            }
            if let engine = controller.engine {
                Text("Mirror engine: \(engine)")
            }
            if device.platform == .android {
                if let tool = controller.missingTool {
                    Button("Faster mirror: install \(tool.displayName)…") { toolHelp = ToolHelp(tool: tool) }
                }
                if DeviceTool.scrcpy.isSupported(for: device) {
                    Button("Open scrcpy Window") { Task { await tools.perform(.scrcpy, on: device) } }
                }
                Button("Volume Down") { controller.press(AndroidInput.Key.volumeDown) }
                Button("Volume Up") { controller.press(AndroidInput.Key.volumeUp) }
                if controller.engine == "scrcpy" {
                    Divider()
                    Picker("Stream quality", selection: Binding(get: { controller.quality }, set: { controller.setQuality($0) })) {
                        ForEach(MirrorQuality.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.inline)
                }
            } else if device.isPhysical {
                if controller.phoneNeedsNewerBaguette {
                    Button("Type instantly: update Baguette…") {
                        toolHelp = ToolHelp(tool: .baguette, update: "This Baguette types on the phone by touching the keys of its on-screen keyboard, one at a time. A newer one sends the keys as a hardware keyboard does: at once, with the arrows, Tab and Escape, and no keyboard to bring up.")
                    }
                }
                if let notice = controller.inputNotice { Text(notice) }
            } else {
                Button("Open Simulator") { openSimulatorApp() }
                if let notice = controller.inputNotice { Text(notice) }
                Button("Volume Down") { controller.press(SimulatorInputSession.Button.volumeDown) }
                    .disabled(!controller.supportsInput)
                Button("Volume Up") { controller.press(SimulatorInputSession.Button.volumeUp) }
                    .disabled(!controller.supportsInput)
            }
            if DeviceTool.startRecording.isSupported(for: device) {
                Divider()
                if tools.isRecording(device) {
                    Button("Stop Recording") { Task { await tools.perform(.stopRecording, on: device) } }
                } else {
                    Button("Start Recording") { Task { await tools.perform(.startRecording, on: device) } }
                }
            }
        } label: {
            Image(systemName: "ellipsis").font(.system(size: BarKey.symbolSize, weight: .medium)).frame(width: BarKey.width, height: BarKey.height)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .help("More")
        .popover(item: $toolHelp, arrowEdge: .top) { MissingToolPopover(tool: $0.tool, update: $0.update) }
    }

    private func simulatorKey(_ button: SimulatorInputSession.Button, _ symbol: String, _ help: String) -> some View {
        BarKey(symbol: symbol, help: help) { controller.press(button) }
    }

    private func openSimulatorApp() {
        for identifier in SimulatorHost.bundleIdentifiers {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier) {
                NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
                return
            }
        }
    }

    private func key(_ key: AndroidInput.Key, _ symbol: String, _ help: String) -> some View {
        BarKey(symbol: symbol, help: help) { controller.press(key) }
    }
}

