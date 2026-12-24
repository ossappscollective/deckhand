import SwiftUI
import DeckhandCore

/// Device-hub style window: devices on the left, an optional live mirror in the middle, management on the right.
struct HubView: View {
    @Environment(DeviceListViewModel.self) private var list
    @Environment(DeviceToolsViewModel.self) private var tools
    @Environment(DeviceManagementViewModel.self) private var management
    @Environment(HubRouter.self) private var router
    @Environment(InstallRequestCenter.self) private var installs
    @AppStorage("hubShowsMirror") private var showMirror = true
    @AppStorage(Preferences.keepOnTopKey) private var keepOnTop = false
    @AppStorage("hubShowsInspector") private var showInspector = true
    @AppStorage("hubLogMode") private var logModeRaw = PanelMode.hidden.rawValue
    @AppStorage("hubLogHeight") private var logHeight = 280.0
    @AppStorage("hubPanelKind") private var panelKindRaw = PanelKind.logs.rawValue
    @AppStorage(Preferences.logBufferKey) private var logBuffer = 50_000
    @AppStorage(Preferences.networkPortKey) private var networkPort = 0
    @State private var logs = LogViewModel(defaults: .standard) { Preferences.locateSDK() }
    @State private var views = ViewInspectorViewModel(read: ViewsReader.read)
    @State private var appData = AppDataViewModel(service: AppDataReader.service)
    @Environment(FlowRecordingViewModel.self) private var flows
    @Environment(InspectorService.self) private var inspector
    @Environment(MCPController.self) private var mcp
    @Environment(NetworkViewModel.self) private var network
    @Environment(DriveController.self) private var drive
    /// The tool the tools column shows, chosen in the grid (or by a menu, see `openRequestedTool`).
    @AppStorage("toolsSelected") private var toolsSelected = ""
    @State private var dropTargeted = false
    /// The width the tools column gets when the window is fitted to the pictures, and where the divider was last dragged.
    @AppStorage("hubInspectorWidth") private var inspectorWidth = 400.0
    /// The width the pictures keep while the window is resized: the tools column takes the growth and gives up room first.
    /// Nil until the window is fitted or the divider dragged; the column's own width is used then.
    @State private var preferredMirror: CGFloat?
    @State private var dragStartWidth: CGFloat?
    @State private var creating: Platform?
    /// Whether the window shows the app library in place of a device.
    @State private var showingLibrary = false
    @Environment(ApkLibraryViewModel.self) private var apkLibrary
    @State private var mirrors = MirrorStage()
    /// Whether the tools column acts on the focused device or on every running device on the stage.
    @State private var toolScope = ToolScope.focused
    @State private var deleting: Device?
    @State private var deleteFailure: DeleteFailure?
    @State private var columnVisibility = NavigationSplitViewVisibility.all
    @State private var windowFit = WindowFit()
    /// While the window changes width with a panel, the mirror and the tools column keep the widths they will end with:
    /// the window's own animation uncovers or covers them, so the picture does not move or change size on the way.
    @State private var pinnedSplit: PinnedSplit?
    @State private var pinGeneration = 0

    var body: some View {
        content()
            .frame(minHeight: 360)
    }

    // The modifiers are applied in a few steps: one chain this long is more than the compiler can type-check in time.
    private func content() -> some View {
        presenting(observing(split()))
            .environment(views)
    }

    private func split() -> some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            sidebar(selection: stageSelection)
                .navigationSplitViewColumnWidth(min: 200, ideal: 240, max: 320)
        } detail: {
            detail
        }
        .toolbar { toolbarItems }
        .task {
            while !Task.isCancelled {
                await list.refresh()
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    @ToolbarContentBuilder
    private var toolbarItems: some ToolbarContent {
            // beside the sidebar's own button, on the title's left, so it is there whether or not the sidebar shows
            ToolbarItemGroup(placement: .navigation) {
                Button(action: fitWindowToStage) {
                    Label("Fit Window to Devices", systemImage: "rectangle.arrowtriangle.2.inward")
                }
                .help("Resize the window to the devices on the view, so the pictures keep their size and no black margin is left")
                .disabled(!showMirror || creating != nil || stageDevices.isEmpty)
                Toggle(isOn: $keepOnTop) {
                    Label("Keep on Top", systemImage: keepOnTop ? "pin.fill" : "pin")
                }
                .toggleStyle(.button)
                .help("Keep the Deckhand window above the windows of other apps (⌥⌘P)")
            }

            ToolbarItem {
                Menu {
                    Button("New iOS Simulator…") { creating = .ios }
                    Button("New Android Emulator…") { creating = .android }
                } label: {
                    Label("New Device", systemImage: "plus")
                }
            }
            ToolbarItem { layoutMenu }
            ToolbarItem {
                Toggle(isOn: Binding(get: { showMirror }, set: { value in changePanels { showMirror = value } })) {
                    Label("Mirror", systemImage: "rectangle.on.rectangle")
                }
                .toggleStyle(.button)
                .help("Show the live screen of the selected device")
            }
            ToolbarItem {
                Toggle(isOn: Binding(get: { logMode != .hidden && showInspector && panelKind == .logs },
                                     set: { togglePanel(.logs, on: $0) })) {
                    Label("Logs", systemImage: "text.alignleft")
                }
                .toggleStyle(.button)
                .help("Show the log of the selected device")
            }
            ToolbarItem {
                Toggle(isOn: Binding(get: { logMode != .hidden && showInspector && panelKind == .network },
                                     set: { togglePanel(.network, on: $0) })) {
                    Label("Network", systemImage: "network")
                }
                .toggleStyle(.button)
                .help("Show the HTTP and HTTPS requests of the selected device")
            }
            ToolbarItem {
                Toggle(isOn: Binding(get: { logMode != .hidden && showInspector && panelKind == .views },
                                     set: { togglePanel(.views, on: $0) })) {
                    Label("Views", systemImage: "square.stack.3d.up")
                }
                .toggleStyle(.button)
                .help("Show the views of the app on the selected device")
            }
            ToolbarItem {
                Toggle(isOn: Binding(get: { logMode != .hidden && showInspector && panelKind == .data },
                                     set: { togglePanel(.data, on: $0) })) {
                    Label("Data", systemImage: "externaldrive")
                }
                .toggleStyle(.button)
                .help("Browse the files, preferences and databases of an app on the selected device")
            }
            ToolbarItem {
                Toggle(isOn: Binding(get: { logMode != .hidden && showInspector && panelKind == .ai },
                                     set: { togglePanel(.ai, on: $0) })) {
                    Label("AI", systemImage: "sparkles")
                }
                .toggleStyle(.button)
                .help("What AI assistants asked Deckhand to do, with a pause button")
            }
            ToolbarItem {
                Toggle(isOn: Binding(get: { showInspector }, set: { value in changePanels { showInspector = value } })) {
                    Label("Tools", systemImage: "sidebar.right")
                }
                .toggleStyle(.button)
                .help("Show or hide the tools panel.")
            }
    }

    /// How the devices on the stage share the window: where they go and whether they may change places.
    private var layoutMenu: some View {
        Menu {
            Picker("Arrangement", selection: Binding(get: { workspace.arrangement }, set: { workspace.arrangement = $0 })) {
                Label("Automatic", systemImage: "sparkles.rectangle.stack").tag(StageArrangement.auto)
                Label("Side by Side", systemImage: "rectangle.split.2x1").tag(StageArrangement.row)
                Label("Stacked", systemImage: "rectangle.split.1x2").tag(StageArrangement.column)
                Label("Grid", systemImage: "rectangle.split.2x2").tag(StageArrangement.grid)
            }
            .pickerStyle(.inline)
            Toggle("Reorder Automatically", isOn: Binding(get: { workspace.autoOrder }, set: { workspace.autoOrder = $0 }))
            Divider()
            Button("Show Only the Focused Device") { if let id = workspace.focus { workspace.show(id) } }
                .disabled(workspace.stage.count < 2)
        } label: {
            Label("Layout", systemImage: "rectangle.split.2x1")
        }
        .help("Several devices in the window: ⌘-click a device in the sidebar to add it. Drag a header onto another pane to swap them.")
    }

    private func observing(_ view: some View) -> some View {
        view
        .focusedSceneValue(\.hubActions, HubActions(device: selected, isRecording: selected.map { tools.isRecording($0) } ?? false,
                                                   drive: selected.flatMap { drive.isSupported($0) ? drive.status(for: $0) : nil },
                                                   perform: { perform($0) }))
        .onChange(of: router.requestedTool, initial: true) { _, tool in
            if let tool { openRequestedTool(tool) }
        }
        .onChange(of: router.selection) { _, _ in
            creating = nil
            showingLibrary = false
        }
        .background(WindowAccessor { windowFit.attach($0) })
        .onChange(of: keepOnTop, initial: true) { _, on in windowFit.keepsOnTop = on }
        // a panel shown or hidden: the window takes the width at the same time, so the picture keeps its size
        .onChange(of: columnVisibility) { old, new in sidebarChanged(from: old, to: new) }
        .animation(Self.panelAnimation, value: animatedLayout)
        .onChange(of: aspectLock, initial: true) { _, lock in
            windowFit.keepsShape = lock
            windowFit.barHeight = selected.map { $0.platform == .android || !$0.isPhysical } == true ? Self.barHeight : 0
        }
        .onAppear {
            mirrors.flows = flows
            tools.didRotate = { [mirrors] device, clockwise in mirrors.existing(device.id)?.rotated(device, clockwise: clockwise) }
            tools.onScreenshotCaptured = { ScreenshotThumbnail.shared.show(path: $0) }
        }
        .onChange(of: workspace.stage) { old, stage in
            // before the mirrors of devices that left are dropped: the pictures they had are what the others keep
            resizeWindow(forStageFrom: old, to: stage)
            mirrors.keep(Set(stage))
            // a device added later must not be hit by an action that was meant for the ones that were there
            toolScope = .focused
        }
        .onChange(of: list.iosDevices + list.androidDevices + list.physicalDevices) { _, devices in
            Task { await network.deviceListChanged(devices) }
        }
        .onChange(of: logBuffer, initial: true) { _, lines in logs.capacity = lines }
        .onChange(of: networkPort, initial: true) { _, port in network.preferredPort = port > 0 ? port : nil }
    }

    private func presenting(_ view: some View) -> some View {
        view
        // the app is a menu bar agent; while this window is open it also gets a Dock icon
        .onAppear {
            AppActivation.bringToFront()
        }
        .onDisappear {
            NSApp.setActivationPolicy(.accessory)
            logs.stop()
        }
        .sheet(item: Binding(get: { installs.pending.map(PendingInstall.init) }, set: { if $0 == nil { installs.pending = nil } })) {
            InstallRequestSheet(request: $0.request) { installs.pending = nil }
        }
        .overlay(alignment: .top) { InstallProgressBanner() }
        .confirmationDialog(deleting.map { "Delete \($0.name)?" } ?? "", isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting) { device in
            Button("Delete", role: .destructive) { delete(device) }
        } message: { _ in
            Text("This removes the device and its data. It cannot be undone.")
        }
        .sheet(item: $deleteFailure) { failed in
            OperationFailureSheet(failure: failed.failure, retry: { delete(failed.device) })
        }
    }

    private var workspace: HubWorkspace { router.workspace }

    /// The device that has the focus: what the tools, the log, the network panel and the menus act on.
    private var selected: Device? { router.selection.flatMap { list.device(id: $0) } }

    /// The devices on the stage, in the order the user gave them.
    private var stageDevices: [Device] { workspace.stage.compactMap { list.device(id: $0) } }

    /// The devices on the stage as the log and network panels list them, each in the colour of its pane.
    private var panelDevices: [PanelDevice] {
        stageDevices.map { PanelDevice(device: $0, tint: DeviceTint.color(workspace.tint(of: $0.id)) ?? .secondary) }
    }

    /// The devices the tools column acts on when it is set to all of them: the running ones, the focused first. Nil when it
    /// acts on the focused device alone.
    private var toolGroup: [Device]? {
        let running = stageDevices.filter { $0.state == .running }
        guard toolScope == .all, running.count > 1 else { return nil }
        return running.filter { $0.id == workspace.focus } + running.filter { $0.id != workspace.focus }
    }

    private var focusedMirror: MirrorController? { selected.map { mirrors.controller(for: $0, tools: tools) } }

    /// What the sidebar selects is the stage: a click shows one device alone, ⌘-click adds or takes off one.
    private var stageSelection: Binding<Set<String>> {
        Binding(get: { showingLibrary ? [Self.libraryTag] : Set(workspace.stage) }, set: { selectRow($0) })
    }

    /// The library is a row of the sidebar's list, so it highlights like a device; it shows alone, and the stage is kept
    /// behind it for when a device is chosen again.
    private static let libraryTag = "deckhand.apk-library"

    private func selectRow(_ ids: Set<String>) {
        let devices = ids.subtracting([Self.libraryTag])
        if ids.contains(Self.libraryTag), !showingLibrary || devices.isEmpty {
            showingLibrary = true
            creating = nil
            return
        }
        showingLibrary = false
        select(devices)
    }

    private func select(_ ids: Set<String>) {
        let current = Set(workspace.stage)
        guard ids != current else { return }
        guard ids.count > 1 else {
            if let id = ids.first { workspace.show(id) } else { workspace.clear() }
            return
        }
        for id in workspace.stage where !ids.contains(id) { workspace.remove(id) }
        for device in list.iosDevices + list.androidDevices + list.physicalDevices where ids.contains(device.id) && !current.contains(device.id) {
            workspace.add(device.id)
        }
    }

    // MARK: Sidebar

    private func sidebar(selection: Binding<Set<String>>) -> some View {
        List(selection: selection) {
            deviceSection("iOS Simulators", list.iosDevices, error: list.iosError)
            deviceSection("Android Emulators", list.androidDevices, error: list.androidError)
            if !list.physicalDevices.isEmpty || list.physicalError != nil {
                deviceSection("Physical Devices", list.physicalDevices, error: list.physicalError)
            }
            Section("Library") {
                LibrarySidebarRow(count: apkLibrary.entries.count)
                    .tag(Self.libraryTag)
            }
        }
        .listStyle(.sidebar)
    }

    @ViewBuilder
    private func deviceSection(_ title: String, _ devices: [Device], error: String?) -> some View {
        Section(title) {
            if let error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
            ForEach(devices) { device in
                SidebarRow(device: device, isBusy: list.busyDeviceIds.contains(device.id),
                           tint: workspace.stage.count > 1 ? DeviceTint.color(workspace.tint(of: device.id)) : nil,
                           onAction: { action in Task { await list.perform(action, on: device) } },
                           onDelete: { deleting = device })
                    .tag(device.id)
                    .onMiddleClick {
                        if workspace.contains(device.id), workspace.stage.count > 1 { workspace.remove(device.id) }
                    }
                    .contextMenu { contextMenu(for: device) }
            }
        }
    }

    @ViewBuilder
    private func contextMenu(for device: Device) -> some View {
        if workspace.contains(device.id) {
            Button("Take off the View") { workspace.remove(device.id) }.disabled(workspace.stage.count < 2)
        } else {
            Button("Add to the View") { workspace.add(device.id) }
        }
        if !device.isPhysical {
            Divider()
            if device.state == .running {
                Button("Stop") { Task { await list.perform(.stop, on: device) } }
            } else if device.state == .stopped {
                Button("Start") { Task { await list.perform(.startHeadless, on: device) } }
                Button("Start with \(device.platform == .ios ? "Simulator" : "Emulator") Window") { Task { await list.perform(.start, on: device) } }
                if device.platform == .android {
                    Button("Start without/with Sound") { Task { await list.perform(.startWithAlternateAudio, on: device) } }
                }
            }
            Divider()
            Button("Delete…", role: .destructive) { deleting = device }
                .disabled(device.state != .stopped)
        }
        DriveMenuItems(device: device)
    }

    private func delete(_ device: Device) {
        Task {
            if await management.delete(device) {
                workspace.remove(device.id)
                await list.refresh()
            } else {
                let failure = management.failure ?? OperationFailure(
                    operation: "Delete", device: device.name,
                    message: management.error ?? "\(device.name) was not deleted.", detail: management.error ?? "")
                deleteFailure = DeleteFailure(failure: failure, device: device)
            }
        }
    }

    // MARK: Detail

    @ViewBuilder
    private var detail: some View {
        if let platform = creating {
            CreateDeviceView(platform: platform, onDone: { creating = nil })
                .frame(maxWidth: 520)
                .frame(maxWidth: .infinity)
        } else if showingLibrary {
            ApkLibraryView()
        } else if let device = selected {
            GeometryReader { geometry in
                let split = splitWidths(total: geometry.size.width, height: geometry.size.height)
                HStack(spacing: 0) {
                    if showMirror {
                        StageView(devices: stageDevices, workspace: workspace, mirrors: mirrors,
                                  onMeasured: { windowFit.measured(stage: $0) },
                                  onFiles: { dropFiles($0, on: device) }, onFilesTargeted: { dropTargeted = $0 })
                            .frame(width: split.mirror)
                            // the window's own animation moves things; a second one on the width would lag behind it
                            .animation(nil, value: split.mirror)
                        if showInspector { splitHandle(total: geometry.size.width, inspector: split.inspector).transition(.opacity) }
                    }
                    if showInspector || !showMirror {
                        VStack(spacing: 0) {
                            if logMode != .full {
                                header(device)
                                Divider()
                                DeviceManageContent(device: device, group: toolGroup, onGone: { router.selection = nil })
                            }
                            if logMode != .hidden {
                                if logMode == .split {
                                    PanelResizeHandle(height: $logHeight, available: geometry.size.height)
                                }
                                Group {
                                    if panelKind == .network {
                                        NetworkPanelView(device: device, stage: panelDevices, model: network, kind: kindBinding,
                                                         isFull: logMode == .full, onFocus: { workspace.focus($0) },
                                                         onToggleFull: { setLogMode(logMode == .full ? .split : .full) },
                                                         onClose: { setLogMode(.hidden) })
                                    } else if panelKind == .ai {
                                        AIPanelView(controller: mcp, kind: kindBinding, isFull: logMode == .full,
                                                    onToggleFull: { setLogMode(logMode == .full ? .split : .full) },
                                                    onClose: { setLogMode(.hidden) })
                                    } else if panelKind == .flow {
                                        FlowPanelView(device: device, model: flows, kind: kindBinding, isFull: logMode == .full,
                                                      onToggleFull: { setLogMode(logMode == .full ? .split : .full) },
                                                      onClose: { setLogMode(.hidden) })
                                    } else if panelKind == .data {
                                        AppDataPanelView(device: device, model: appData, kind: kindBinding, isFull: logMode == .full,
                                                         onToggleFull: { setLogMode(logMode == .full ? .split : .full) },
                                                         onClose: { setLogMode(.hidden) })
                                    } else if panelKind == .views {
                                        ViewsPanelView(device: device, model: views, inspector: inspector, kind: kindBinding, isFull: logMode == .full,
                                                       onToggleFull: { setLogMode(logMode == .full ? .split : .full) },
                                                       onClose: { setLogMode(.hidden) })
                                    } else {
                                        LogPanelView(device: device, stage: panelDevices, model: logs, kind: kindBinding,
                                                     isFull: logMode == .full, onFocus: { workspace.focus($0) },
                                                     onToggleFull: { setLogMode(logMode == .full ? .split : .full) },
                                                     onClose: { setLogMode(.hidden) })
                                    }
                                }
                                    .frame(height: logMode == .split ? min(logHeight, max(geometry.size.height - 160, 120)) : nil)
                                    .frame(maxHeight: logMode == .full ? .infinity : nil)
                                    .transition(.move(edge: .bottom).combined(with: .opacity))
                            }
                        }
                        // laid out at the width it will have; while the window grows, only as much of it as there is room
                        // for shows, so nothing is ever wider than the window
                        .frame(width: split.inspector)
                        .frame(width: pinnedSplit == nil ? split.inspector
                                                         : max(0, min(split.inspector, geometry.size.width - split.mirror - 1)),
                               alignment: .leading)
                        .clipped()
                        .animation(nil, value: split.inspector)
                        .background(.background.secondary)
                        .transition(.opacity)
                    }
                }
                .frame(width: geometry.size.width, height: geometry.size.height, alignment: .leading)
                .clipped()
            }
            // narrower than this, the picture or the tools column would be pushed out of the window
            .onGeometryChange(for: CGSize.self, of: { $0.size }) { windowFit.measured(detail: $0) }
            .frame(minWidth: (showMirror ? Self.mirrorMin * (stageDevices.count > 1 ? 2 : 1) : 0)
                   + (showInspector || !showMirror ? inspectorMin : 0))
            .task(id: LogKey(devices: stageDevices.map { LogKey.Entry(id: $0.id, running: $0.state == .running) }, focus: device.id,
                             visible: logMode != .hidden && panelKind == .logs && (showInspector || !showMirror))) {
                if logMode != .hidden, panelKind == .logs, showInspector || !showMirror {
                    logs.sync(devices: stageDevices, focus: device)
                } else {
                    logs.stop()
                }
            }
            .task(id: ViewsKey(deviceId: device.id, state: device.state,
                               visible: logMode != .hidden && panelKind == .views && (showInspector || !showMirror))) {
                await followViews(device, visible: logMode != .hidden && panelKind == .views && (showInspector || !showMirror))
            }
            .overlay(alignment: .bottom) { toast(for: device, showsAlways: !(showInspector || !showMirror)) }
            .overlay(alignment: .topTrailing) {
                // over the mirror the activity has a card of its own
                if tools.isWorking(on: device), !(showMirror && tools.activity(for: device) != nil) {
                    ActivityPill(activity: tools.activity(for: device))
                }
            }
            .overlay {
                if dropTargeted {
                    RoundedRectangle(cornerRadius: 6).strokeBorder(Color.accentColor, lineWidth: 3).padding(4)
                        .allowsHitTesting(false)
                }
            }
            .dropDestination(for: URL.self) { urls, _ in dropFiles(urls, on: device) } isTargeted: { dropTargeted = $0 }
        } else {
            ContentUnavailableView("Select a device", systemImage: "iphone.gen3",
                                   description: Text("Pick a simulator, emulator or connected device on the left."))
        }
    }

    /// Files dropped on the window go to the devices the tools column acts on, when they are running.
    private func dropFiles(_ urls: [URL], on device: Device) -> Bool {
        let targets = (toolGroup ?? [device]).filter { $0.state == .running }
        let paths = urls.filter(\.isFileURL).map(\.path)
        guard !targets.isEmpty, !paths.isEmpty else { return false }
        for target in targets { Task { await tools.drop(paths, on: target) } }
        return true
    }

    /// Result of the last action, for when the tools panel that normally shows it is hidden.
    @ViewBuilder
    private func toast(for device: Device, showsAlways: Bool) -> some View {
        if showsAlways, let message = tools.message(for: device) {
            HStack(spacing: 8) {
                Text(message.text)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(4)
                    .multilineTextAlignment(.leading)
                    .foregroundStyle(message.isError ? Color.white : Color.primary)
                    .textSelection(.enabled)
                if let tool = message.missingTool { InstallToolButton(tool: tool, title: "How to install") }
            }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .frame(maxWidth: 520)
                .background(message.isError ? AnyShapeStyle(Color.red.opacity(0.92)) : AnyShapeStyle(.regularMaterial),
                            in: RoundedRectangle(cornerRadius: 14))
                .padding(.horizontal, 16)
                .padding(.bottom, 52)
                .task(id: message) {
                    try? await Task.sleep(for: .seconds(message.missingTool != nil ? 30 : message.isError ? 8 : 4))
                    if tools.message(for: device) == message { tools.dismissMessage(for: device) }
                }
        }
    }

    /// What the panels' own animation follows (the sidebar has the system's).
    private struct AnimatedLayout: Equatable {
        let mirror: Bool
        let inspector: Bool
        let logs: String
    }

    private var animatedLayout: AnimatedLayout {
        AnimatedLayout(mirror: showMirror, inspector: showInspector, logs: logModeRaw)
    }

    static let panelDuration = 0.28
    static let panelAnimation = Animation.easeInOut(duration: panelDuration)

    /// Whether a drag of a corner of the window keeps the picture's shape: only a portrait picture is in the window.
    private var aspectLock: Bool {
        guard showMirror, !showInspector, columnVisibility == .detailOnly, creating == nil, stageDevices.count == 1,
              let device = selected, device.state == .running, let mirror = focusedMirror, mirror.state == .live,
              let size = mirror.displaySize else { return false }
        return size.height > size.width
    }

    /// Changes what the window shows and gives the window the width that goes with it in the same turn, so the two
    /// animate together.
    private func changePanels(_ change: () -> Void) {
        change()
        fitWindowToPanels()
    }

    private struct PinnedSplit: Equatable {
        let mirror: CGFloat
        let inspector: CGFloat
    }

    // MARK: Fitting the window to the stage

    /// The width of the detail column that gives the stage `width`: the tools column is a share of it (but never narrower than
    /// its content), see `splitWidths`.
    private func detailWidth(forStage width: CGFloat) -> CGFloat {
        showInspector
            ? WindowSizing.detailWidth(pictureHeight: width, aspect: 1, showsInspector: true,
                                       inspectorWidth: CGFloat(inspectorWidth), inspectorMinimum: inspectorMin)
            : width
    }

    /// The size the window has when the stage has `stage`: it grows or shrinks by what the stage does, and by what the tools
    /// column and the sidebar (`sidebarChange`) take with it. `keepsHeight` leaves the height as it is.
    private func windowSize(forStage stage: CGSize, sidebarChange: CGFloat = 0, keepsHeight: Bool = false) -> CGSize? {
        guard let window = windowFit.windowSize, windowFit.detailSize.width > 0 else { return nil }
        // the stage is not measured while the mirror is hidden: it fills the height of the column
        let height = windowFit.stageSize.height > 0 ? windowFit.stageSize.height : windowFit.detailSize.height
        return CGSize(width: window.width + detailWidth(forStage: stage.width) - windowFit.detailSize.width + sidebarChange,
                      height: keepsHeight ? window.height : window.height + stage.height - height)
    }

    /// Gives the window the size at which `devices` have pictures `pictureHeight` tall and no room to spare, when the screen
    /// has room for it. With `mayShrink`, pictures too big for the screen get as tall as it allows. `pins` holds the picture and
    /// the tools column at the widths they will end with while the window changes; pictures that would end shorter than
    /// `leastPictureHeight` leave the window as it is. True when the window was resized.
    @discardableResult
    private func fitWindow(to devices: [Device], arrangement: StageArrangement, pictureHeight: CGFloat, mayShrink: Bool,
                           leastPictureHeight: CGFloat = 0, keepsHeight: Bool = false, sidebarChange: CGFloat = 0,
                           pins: Bool = false) -> Bool {
        guard showMirror, creating == nil, !devices.isEmpty, pictureHeight > 0, windowFit.isResizable,
              let largest = windowFit.largestSize else { return false }
        let items = StageView.items(of: devices, mirrors: mirrors, tools: tools)
        let fit = StageLayout.fit(items: items, arrangement: arrangement, pictureHeight: pictureHeight, mayShrink: mayShrink,
                                  header: StageView.header(forPanes: devices.count)) { stage in
            windowSize(forStage: stage, sidebarChange: sidebarChange, keepsHeight: keepsHeight)
                .map { $0.width <= largest.width && $0.height <= largest.height } ?? false
        }
        guard let fit, fit.pictureHeight >= leastPictureHeight,
              let target = windowSize(forStage: fit.size, sidebarChange: sidebarChange, keepsHeight: keepsHeight),
              windowFit.setSize(width: target.width, height: keepsHeight ? nil : target.height, duration: Self.panelDuration)
        else { return false }
        preferredMirror = fit.size.width
        if pins {
            let detail = detailWidth(forStage: fit.size.width)
            pinnedSplit = PinnedSplit(mirror: fit.size.width, inspector: showInspector ? max(detail - fit.size.width, 0) : 0)
            pinGeneration += 1
            let generation = pinGeneration
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(Self.panelDuration + 0.15))
                if pinGeneration == generation { pinnedSplit = nil }
            }
        }
        return true
    }

    /// A panel (the sidebar, the tools column, the log) shown or hidden: the window takes the width that goes with it, so the
    /// pictures keep their size and no black bars appear beside them. When the screen has no room for it the window stays and
    /// the pictures shrink instead. The height stays.
    @discardableResult
    private func fitWindowToPanels(sidebarChange: CGFloat = 0) -> Bool {
        windowFit.refreshSidebarWidth()   // the sidebar may never have been measured, if it has not changed since the window opened
        let devices = stageDevices
        guard showMirror, creating == nil, !devices.isEmpty, devices.allSatisfy({ $0.state == .running }) else { return false }
        // the pictures as they are now; with the mirror just shown there are none yet, and they would be as tall as the column
        let known = windowFit.stageSize.width > 0 && windowFit.stageSize.height > 0
        let size = known ? windowFit.stageSize : CGSize(width: 10_000, height: windowFit.detailSize.height)
        guard size.height > 0 else { return false }
        let layout = StageView.layout(of: devices, workspace: workspace, mirrors: mirrors, tools: tools, in: size)
        return fitWindow(to: devices, arrangement: known ? layout.arrangement : workspace.arrangement,
                         pictureHeight: layout.pictureHeight, mayShrink: false, keepsHeight: true,
                         sidebarChange: sidebarChange, pins: true)
    }

    /// The sidebar comes or goes: the window gets or loses its width.
    private func sidebarChanged(from old: NavigationSplitViewVisibility, to new: NavigationSplitViewVisibility) {
        func width(_ visibility: NavigationSplitViewVisibility) -> CGFloat { visibility == .detailOnly ? 0 : windowFit.sidebarWidth }
        guard fitWindowToPanels(sidebarChange: width(new) - width(old)) else { return }
        // the sidebar comes back at the width it had; once it is there, correct what was guessed
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1))
            windowFit.refreshSidebarWidth()
            fitWindowToPanels()
        }
    }

    /// The toolbar's button: the window takes the size of the pictures it shows now, so no black margin is left beside or
    /// under them.
    private func fitWindowToStage() {
        let size = windowFit.stageSize
        guard size.width > 0, size.height > 0 else { return }
        let layout = StageView.layout(of: stageDevices, workspace: workspace, mirrors: mirrors, tools: tools, in: size)
        fitWindow(to: stageDevices, arrangement: layout.arrangement, pictureHeight: layout.pictureHeight, mayShrink: true)
    }

    /// Devices added to the stage get room of their own: the window grows, so the pictures that were there keep their size,
    /// when the screen has room for it. A window as tall as the screen has no room for the header the panes get, so then the
    /// pictures give up that height (and a little more) and the window still grows in width. When even that does not fit,
    /// the window stays and the pictures shrink to share it. Devices taken off give their room back the same way, so adding
    /// and removing one again and again leaves the window as it was.
    private func resizeWindow(forStageFrom old: [String], to new: [String]) {
        guard showMirror, !old.isEmpty, !new.isEmpty, new.count != old.count,
              Set(new).isSubset(of: Set(old)) || Set(old).isSubset(of: Set(new)) else { return }
        let before = old.compactMap { list.device(id: $0) }
        let size = windowFit.stageSize
        guard before.count == old.count, size.width > 0, size.height > 0 else { return }
        let layout = StageView.layout(of: before, workspace: workspace, mirrors: mirrors, tools: tools, in: size)
        let devices = new.compactMap { list.device(id: $0) }
        guard devices.count == new.count else { return }
        guard !fitWindow(to: devices, arrangement: workspace.arrangement, pictureHeight: layout.pictureHeight, mayShrink: false),
              new.count > old.count else { return }
        fitWindow(to: devices, arrangement: workspace.arrangement, pictureHeight: layout.pictureHeight, mayShrink: true,
                  leastPictureHeight: layout.pictureHeight * Self.leastGrownHeight)
    }

    /// How much of their height the pictures may give up for the window to grow rather than stay.
    private static let leastGrownHeight: CGFloat = 0.85

    private var logMode: PanelMode { PanelMode(rawValue: logModeRaw) ?? .hidden }

    /// What the log follows: the devices on the stage, and whether each runs, which one has the focus, and whether the
    /// panel shows. A change in any restarts the task that makes the streams match.
    private struct LogKey: Equatable {
        struct Entry: Equatable {
            let id: String
            let running: Bool
        }
        let devices: [Entry]
        let focus: String
        let visible: Bool
    }

    /// The views are read while their panel is open, and only for the device in focus. An iOS simulator also gets the
    /// inspector library, which makes the apps that start there from now on tell their views and take changes.
    private func followViews(_ device: Device, visible: Bool) async {
        // a simulator, or an Android device or emulator: a real iPhone has no inspector
        let inspectable = (device.platform == .android || !device.isPhysical) && device.state == .running
        guard visible else {
            views.stop()
            for id in inspector.armed { await inspector.disable(id) }
            return
        }
        for id in inspector.armed where id != device.id { await inspector.disable(id) }
        let service = inspector
        if inspectable {
            views.editor = service
            views.preferred = { @Sendable (target: Device) async -> ViewTree? in try? await service.tree(for: target) }
        } else {
            views.editor = nil
            views.preferred = nil
        }
        views.follow(device)
        if inspectable { await inspector.enable(device) }
    }

    private struct ViewsKey: Hashable {
        let deviceId: String
        let state: DeviceState
        let visible: Bool
    }

    private var panelKind: PanelKind { PanelKind(rawValue: panelKindRaw) ?? .logs }

    private var kindBinding: Binding<PanelKind> {
        Binding(get: { panelKind }, set: { panelKindRaw = $0.rawValue })
    }

    /// The Device and Panels menus. Keys go to the mirror's input rather than to the simulator or emulator window.
    private func perform(_ command: HubCommand) {
        guard let device = selected else { return }
        let mirror = mirrors.controller(for: device, tools: tools)
        let ios = device.platform == .ios
        func run(_ tool: DeviceTool) { Task { await tools.perform(tool, on: device) } }
        func panel(_ kind: PanelKind) { togglePanel(kind, on: !(logMode != .hidden && showInspector && panelKind == kind)) }
        switch command {
        case .home: if ios { mirror.press(SimulatorInputSession.Button.home) } else { mirror.press(AndroidInput.Key.home) }
        case .appSwitcher: if ios { mirror.press(SimulatorInputSession.Button.appSwitcher) } else { mirror.press(AndroidInput.Key.appSwitch) }
        case .back: mirror.press(AndroidInput.Key.back)
        case .lock: if ios { mirror.press(SimulatorInputSession.Button.lock) } else { mirror.press(AndroidInput.Key.power) }
        case .volumeUp: if ios { mirror.press(SimulatorInputSession.Button.volumeUp) } else { mirror.press(AndroidInput.Key.volumeUp) }
        case .volumeDown: if ios { mirror.press(SimulatorInputSession.Button.volumeDown) } else { mirror.press(AndroidInput.Key.volumeDown) }
        case .screenshot: run(.screenshot)
        case .screenshotToCorner: Task { await tools.screenshotToCorner(device) }
        case .toggleRecording: run(tools.isRecording(device) ? .stopRecording : .startRecording)
        case .rotateLeft: run(.rotateLeft)
        case .rotateRight: run(.rotate)
        case .toggleDarkMode: run(.toggleAppearance)
        case .largerText: run(.textSize(larger: true))
        case .smallerText: run(.textSize(larger: false))
        case .start: Task { await list.perform(.start, on: device) }
        case .startHeadless: Task { await list.perform(.startHeadless, on: device) }
        case .stop: Task { await list.perform(.stop, on: device) }
        case .showMirror: changePanels { showMirror.toggle() }
        case .showLogs: panel(.logs)
        case .showNetwork: panel(.network)
        case .showViews: panel(.views)
        case .showData: panel(.data)
        case .showFlow: panel(.flow)
        case .showAI: panel(.ai)
        case .showTools: changePanels { showInspector.toggle() }
        case .mountDrive: Task { await drive.mount(device) }
        case .openDrive: Task { await drive.openDrive(of: device) }
        case .ejectDrive: Task { await drive.eject(device) }
        case .showDrive: openRequestedTool(.drive)
        }
    }

    /// Opens the tools column on `tool` of the device in focus: the column shows if it was hidden, and the bottom panel gives it room
    /// back if it had taken the whole column.
    private func openRequestedTool(_ tool: ToolSection) {
        router.requestedTool = nil
        creating = nil
        showingLibrary = false
        toolScope = .focused
        toolsSelected = tool.rawValue
        changePanels {
            showInspector = true
            if logMode == .full { logModeRaw = PanelMode.split.rawValue }
        }
    }

    private func togglePanel(_ kind: PanelKind, on: Bool) {
        changePanels {
            if on {
                showInspector = true
                panelKindRaw = kind.rawValue
                logModeRaw = (logMode == .hidden ? PanelMode.split : logMode).rawValue
            } else if panelKind == kind {
                logModeRaw = PanelMode.hidden.rawValue
            }
        }
    }

    private func setLogMode(_ mode: PanelMode) {
        changePanels { logModeRaw = mode.rawValue }
    }

    /// What the tools column needs: its cards fit in 340, but the logs and network tables need room for their columns.
    private var inspectorMin: CGFloat { logMode != .hidden && (showInspector || !showMirror) ? 640 : 340 }
    /// Height of the button strip under the picture; it is part of the column but not of the picture.
    static let barHeight: CGFloat = 46

    /// The mirror keeps its width and the tools column takes what the window gains or loses, down to what its content
    /// needs; after that the mirror shrinks.
    private func splitWidths(total: CGFloat, height: CGFloat) -> (mirror: CGFloat, inspector: CGFloat) {
        guard showMirror else { return (0, total) }
        if let pinnedSplit { return (pinnedSplit.mirror, pinnedSplit.inspector) }
        guard showInspector else { return (total, 0) }
        // wider than the pictures need at this height, the stage would only show black bars: the tools column gets that room
        let cells = StageView.layout(of: stageDevices, workspace: workspace, mirrors: mirrors, tools: tools,
                                     in: CGSize(width: 10_000, height: height)).cells
        let natural = (cells.map(\.frame.maxX).max() ?? 0) - (cells.map(\.frame.minX).min() ?? 0)
        let preferred = min(preferredMirror ?? total - max(CGFloat(inspectorWidth), inspectorMin),
                            natural > 0 ? natural : .infinity)
        let split = WindowSizing.split(total: total, preferredMirror: preferred, mirrorMinimum: Self.mirrorMin,
                                       inspectorMinimum: inspectorMin)
        return (split.mirror, split.inspector)
    }

    private static let mirrorMin: CGFloat = 220

    /// The edge between the mirror and the tools column: drag it to give one more room.
    private func splitHandle(total: CGFloat, inspector: CGFloat) -> some View {
        Divider()
            .overlay {
                Color.clear.frame(width: 9).contentShape(Rectangle())
                    .onHover { inside in if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() } }
                    .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                        .onChanged { value in
                            let start = dragStartWidth ?? inspector
                            dragStartWidth = start
                            let width = min(max(start - value.translation.width, inspectorMin), max(total - Self.mirrorMin, inspectorMin))
                            inspectorWidth = Double(width)
                            preferredMirror = total - width
                        }
                        .onEnded { _ in dragStartWidth = nil })
            }
    }

    private func header(_ device: Device) -> some View {
        HStack(spacing: 8) {
            if toolGroup != nil { groupTitle } else { deviceTitle(device) }
            Spacer()
            if stageDevices.count > 1 { scopePicker }
            if toolGroup == nil, !device.isPhysical, device.state == .running || device.state == .stopped {
                Button(device.state == .running ? "Stop" : "Start") {
                    // the mirror in this window is the screen, so the device needs no window of its own
                    Task { await list.perform(device.state == .running ? .stop : .startHeadless, on: device) }
                }
                .controlSize(.small)
                .disabled(list.busyDeviceIds.contains(device.id))
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func deviceTitle(_ device: Device) -> some View {
        HStack(spacing: 8) {
            Circle().fill(color(of: device)).frame(width: 9, height: 9)
            VStack(alignment: .leading, spacing: 1) {
                Text(device.name).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                Text("\(device.osVersion) · \(label(of: device))")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
    }

    /// What the tools column is about when it acts on every running device.
    private var groupTitle: some View {
        let devices = toolGroup ?? []
        return HStack(spacing: 8) {
            HStack(spacing: -3) {
                ForEach(devices) { device in
                    RoundedRectangle(cornerRadius: 3).fill(DeviceTint.color(workspace.tint(of: device.id)) ?? .secondary)
                        .frame(width: 9, height: 9)
                }
            }
            VStack(alignment: .leading, spacing: 1) {
                Text("\(devices.count) devices").font(.system(size: 14, weight: .semibold))
                Text(devices.map(\.name).joined(separator: " · "))
                    .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
            }
        }
    }

    private var scopePicker: some View {
        let running = stageDevices.filter { $0.state == .running }.count
        return Picker("", selection: $toolScope) {
            Text("Focused").tag(ToolScope.focused)
            Text("All · \(running)").tag(ToolScope.all)
        }
        .pickerStyle(.segmented).labelsHidden().fixedSize().controlSize(.small)
        .help("What the tools below act on: the focused device, or every running device in the window")
    }

    private func label(of device: Device) -> String {
        switch device.state {
        case .running: device.isWireless ? "Connected over Wi-Fi" : device.isPhysical ? "Connected" : "Running"
        case .booting: "Booting…"
        case .stopped: "Stopped"
        case .unavailable: device.statusNote ?? "Unavailable"
        }
    }

    private func color(of device: Device) -> Color {
        SidebarRow.color(for: device.state)
    }
}

/// What the tools column acts on.
private enum ToolScope: Hashable {
    case focused, all
}

private struct PendingInstall: Identifiable {
    let request: InstallRequest
    var id: URL { request.url }
}

struct SidebarRow: View {
    @Environment(NetworkViewModel.self) private var network
    let device: Device
    let isBusy: Bool
    /// The colour of the device's pane, when it is on the stage.
    var tint: Color?
    let onAction: (DeviceAction) -> Void
    let onDelete: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(Self.color(for: device.state)).frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 1) {
                Text(device.name).lineLimit(1)
                Text(device.isWireless ? "\(device.osVersion) · Wi-Fi" : device.osVersion).font(.system(size: 10)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            if let tint { RoundedRectangle(cornerRadius: 3).fill(tint).frame(width: 9, height: 9).help("On the view") }
            DriveBadge(device: device)
            if network.isCapturing(device) {
                Button { Task { await network.stopCapture(device) } } label: {
                    Image(systemName: "record.circle.fill").foregroundStyle(.red).font(.system(size: 12))
                }
                .buttonStyle(.plain)
                .help("Capturing network traffic. Click to stop.")
            }
            if isBusy {
                ProgressView().controlSize(.small)
            } else {
                // like the popover's rows: under the pointer anywhere on the row, and the space stays so nothing shifts
                DeviceActionControls(device: device, onAction: onAction, onDelete: onDelete)
                    .opacity(hovering ? 1 : 0)
            }
        }
        // the list's own padding above and below the content is not part of the content, and a pointer there would not
        // count as on the row: the row takes that room as its own padding, so the whole row is hoverable
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
        .listRowBackground(hoverBackground)
    }

    /// The same pill as the selection's: inset from the edges of the list, with the same corners.
    @ViewBuilder
    private var hoverBackground: some View {
        if hovering {
            RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.08)).padding(.horizontal, 10)
        }
    }

    static func color(for state: DeviceState) -> Color {
        switch state {
        case .running: .green
        case .booting: .orange
        case .stopped: Color(nsColor: .tertiaryLabelColor)
        case .unavailable: .red
        }
    }
}

/// The library's row in the sidebar, drawn like a device's: the same insets and the same pill under the pointer.
private struct LibrarySidebarRow: View {
    let count: Int
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "shippingbox").frame(width: 8 + 4).foregroundStyle(.secondary)
            Text("APK Library").lineLimit(1)
            Spacer(minLength: 4)
            if count > 0 { Text("\(count)").font(.system(size: 11)).foregroundStyle(.secondary) }
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
        .listRowBackground(
            Group {
                if hovering {
                    RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.08)).padding(.horizontal, 10)
                }
            })
    }
}

// MARK: Install links

private struct InstallRequestSheet: View {
    let request: InstallRequest
    let onClose: () -> Void

    @Environment(DeviceListViewModel.self) private var list
    @Environment(DeviceToolsViewModel.self) private var tools
    @Environment(InstallRequestCenter.self) private var installs
    @State private var chosen: Set<String>?

    private var targets: [Device] {
        request.targets(among: list.iosDevices + list.androidDevices + list.physicalDevices)
    }

    /// What is ticked: what the user ticked, or the simulators and emulators until then.
    private var selection: Set<String> {
        chosen ?? request.preselected(among: targets)
    }

    private var selected: [Device] { targets.filter { selection.contains($0.id) } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Install a build?").font(.headline)
            VStack(alignment: .leading, spacing: 2) {
                Text(request.url.host ?? "").font(.system(size: 13, weight: .medium))
                Text(request.url.absoluteString).font(.system(size: 11)).foregroundStyle(.secondary)
                    .lineLimit(3).textSelection(.enabled)
            }
            Text("A link asked Deckhand to download this file and install it. Only continue if you trust its source.")
                .font(.system(size: 11)).foregroundStyle(.secondary)
            if targets.isEmpty {
                Hint("No running device can take this build. Start a simulator, emulator or connect a device.")
            } else {
                deviceList
            }
            HStack {
                if targets.count > 2 {
                    Button("All") { chosen = Set(targets.map(\.id)) }.buttonStyle(.link)
                    Button("None") { chosen = [] }.buttonStyle(.link)
                }
                Spacer()
                Button("Cancel", action: onClose).keyboardShortcut(.cancelAction)
                Button(selected.count > 1 ? "Download & Install on \(selected.count) Devices" : "Download & Install") {
                    installs.install(request, on: selected, using: tools)
                    onClose()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(selected.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 460)
    }

    /// The devices that can take the build, each with a box.
    private var deviceList: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Install on").font(.system(size: 11)).foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(targets) { device in
                        Toggle(isOn: Binding(
                            get: { selection.contains(device.id) },
                            set: { on in
                                var next = selection
                                if on { next.insert(device.id) } else { next.remove(device.id) }
                                chosen = next
                            })) {
                            HStack(spacing: 6) {
                                Image(systemName: device.platform == .ios ? "applelogo" : "smartphone").foregroundStyle(.secondary)
                                Text("\(device.name) · \(device.osVersion)")
                                if device.isPhysical { Text("on a cable").font(.system(size: 11)).foregroundStyle(.secondary) }
                                Spacer(minLength: 0)
                            }
                        }
                        .toggleStyle(.checkbox)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: min(180, CGFloat(targets.count) * 24 + 4))
        }
    }
}

/// What a build that was asked for through a link is doing, over the window: it was installed in the background, on devices that
/// may not be on the stage, so nothing else tells it.
private struct InstallProgressBanner: View {
    @Environment(InstallRequestCenter.self) private var installs

    var body: some View {
        if !installs.installing.isEmpty {
            banner(isError: false) {
                ProgressView().controlSize(.small)
                Text(installs.installing.count == 1 ? "Installing on \(installs.installing[0].name)…"
                     : "Installing on \(installs.installing.count) devices…")
            }
        } else if let outcome = installs.outcome {
            banner(isError: outcome.isError) {
                Image(systemName: outcome.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                Text(outcome.text).textSelection(.enabled).lineLimit(4)
                Button("Dismiss") { installs.dismissOutcome() }.buttonStyle(.link)
            }
            .task(id: outcome) {
                try? await Task.sleep(for: .seconds(outcome.isError ? 12 : 5))
                if installs.outcome == outcome { installs.dismissOutcome() }
            }
        }
    }

    private func banner<Content: View>(isError: Bool, @ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 8) { content() }
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(isError ? Color.white : Color.primary)
            .padding(.horizontal, 14).padding(.vertical, 9)
            .frame(maxWidth: 520)
            .background(isError ? AnyShapeStyle(Color.red.opacity(0.92)) : AnyShapeStyle(.regularMaterial),
                        in: RoundedRectangle(cornerRadius: 14))
            .padding(.top, 8)
    }
}

/// A delete that failed, with the device to try again.
private struct DeleteFailure: Identifiable {
    let failure: OperationFailure
    let device: Device
    var id: UUID { failure.id }
}
