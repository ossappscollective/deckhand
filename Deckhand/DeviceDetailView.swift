import SwiftUI
import DeckhandCore

/// Full-panel page of the menu bar popover.
struct DeviceDetailView: View {
    let deviceId: String
    let onBack: () -> Void
    var onOpenHub: ((Device) -> Void)?

    @Environment(DeviceListViewModel.self) private var listModel

    var body: some View {
        VStack(spacing: 0) {
            if let device = listModel.device(id: deviceId) {
                HStack(spacing: 0) {
                    PanelHeader(title: device.name, subtitle: "\(device.osVersion) · \(stateLabel(device))", onBack: onBack)
                    if let onOpenHub {
                        Button { onOpenHub(device) } label: {
                            Image(systemName: "macwindow").foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Open in the Deckhand window")
                        .padding(.trailing, 14)
                    }
                }
                Divider()
                DeviceManageContent(device: device, onGone: onBack)
            } else {
                PanelHeader(title: "Device", onBack: onBack)
                Divider()
                Hint("This device no longer exists.").padding()
                Spacer()
            }
        }
    }

    private func stateLabel(_ device: Device) -> String {
        switch device.state {
        case .running: device.isWireless ? "Connected over Wi-Fi" : device.isPhysical ? "Connected" : "Running"
        case .booting: "Booting…"
        case .stopped: "Stopped"
        case .unavailable: device.statusNote ?? "Unavailable"
        }
    }
}

/// The tools of one device, shared by the popover page and the window inspector: a grid of tiles, one for each tool, with the tool
/// that is chosen under it. When the column is too short for the grid and a panel the grid gives way (to tiles without the names of
/// the groups, to one row of icons, to a menu) and the panel keeps what is left.
struct DeviceManageContent: View {
    let device: Device
    /// When the window applies the tools to several devices at once, those devices (running ones, the focused first);
    /// `device` is then only the one that names the page.
    var group: [Device]?
    let onGone: () -> Void

    @Environment(DeviceToolsViewModel.self) private var tools
    @Environment(NetworkViewModel.self) private var network
    @Environment(DesignToolsViewModel.self) private var design
    @Environment(LocationViewModel.self) private var location
    @Environment(DriveController.self) private var drive
    /// The tool that was chosen last, whatever the device: the next one that has it shows it.
    @AppStorage("toolsSelected") private var selectedRaw = ""
    /// A second tool kept open under the first (⌥-click).
    @State private var pinned: ToolSection?

    private var targets: ToolTargets { ToolTargets(devices: group.flatMap { $0.isEmpty ? nil : $0 } ?? [device]) }

    private var usable: Bool { targets.devices.contains { $0.state == .running } }

    private var isWorking: Bool { targets.devices.contains { tools.isWorking(on: $0) } }

    /// The tools this device (or this group of devices) has, in the order of the grid.
    private var available: [ToolSection] {
        var result: [ToolSection] = []
        if targets.offers(.launch(app: "")) { result.append(.apps) }
        if targets.offers(.install("")) { result.append(.install) }
        if targets.offers(.openURL("")) { result.append(.url) }
        if targets.offers(.share(.text(""), app: nil)) { result.append(.share) }
        if !targets.isGroup, device.platform == .android { result.append(.library) }
        // a phone or emulator that is off shows the tool too, with what it needs: the panel says to start the device
        if !targets.isGroup, device.platform == .android { result.append(.drive) }
        if targets.offers(.location(latitude: 0, longitude: 0)) { result.append(.location) }
        if targets.offers(.appearance(dark: true)) { result.append(.display) }
        if AccessibilityOption.allCases.contains(where: { targets.offers(.accessibility($0, enabled: true)) }) { result.append(.accessibility) }
        result.append(.network)
        if targets.devices.contains(where: { !$0.isPhysical || $0.platform == .android }) { result.append(.notifications) }
        if !targets.isGroup, !device.isPhysical || device.platform == .android { result.append(.permissions) }
        if !targets.isGroup, !device.isPhysical { result.append(.camera) }
        if !targets.isGroup, !device.isPhysical { result.append(.hardware) }
        if targets.offers(.screenshot) { result.append(.capture) }
        if !targets.isGroup, targets.offers(.screenshot) { result.append(.design) }
        // alone, a device always has its name and identifiers to copy here, whatever else it can do
        if targets.isGroup ? targets.offers(.reboot) : true { result.append(.tools) }
        if !targets.isGroup, !device.isPhysical { result.append(.device) }
        return result
    }

    private var groups: [(group: ToolSection.Group, sections: [ToolSection])] {
        let sections = available
        return ToolSection.Group.allCases.map { group in (group, sections.filter { $0.group == group }) }
    }

    private var selected: ToolSection? {
        if let chosen = ToolSection(rawValue: selectedRaw), available.contains(chosen) { return chosen }
        return available.first
    }

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { proxy in column(proxy.size) }
            if let message = targets.isGroup ? tools.message : tools.message(for: device) { messageBar(message) }
        }
        .onAppear { tools.reset() }
        .onChange(of: device.id) { _, _ in
            tools.reset()
            pinned = nil
        }
    }

    private func column(_ size: CGSize) -> some View {
        let padding: CGFloat = 10
        let inner = CGSize(width: size.width - padding * 2, height: size.height - padding * 2)
        let hasHint = device.state == .unavailable || !usable
        let mode = ToolsLayout.mode(availableHeight: Double(inner.height) - (hasHint ? 28 : 0), width: Double(inner.width),
                                    groupSizes: groups.map(\.sections.count))
        return VStack(alignment: .leading, spacing: 8) {
            if device.state == .unavailable {
                Hint(device.statusNote ?? "This device is not available.").padding(.horizontal, 6)
            } else if !usable {
                Hint("Start the device to use these tools.").padding(.horizontal, 6)
            }
            ToolsPicker(mode: mode, groups: groups, width: inner.width, device: device, selected: selected, pinned: pinned,
                        badge: badge, choose: choose)
            ScrollView {
                VStack(spacing: 8) {
                    if let selected { panel(selected, closable: false) }
                    if let pinned, pinned != selected, available.contains(pinned) { panel(pinned, closable: true) }
                    if targets.isGroup {
                        Hint("The app list, Permissions, APK Library, Drive, Camera, Face ID, Design and the device's own settings are for one device: switch to Focused for those.")
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 6)
                    }
                }
            }
        }
        .padding(padding)
        .frame(width: size.width, height: size.height, alignment: .top)
    }

    private func choose(_ section: ToolSection, pin: Bool) {
        if pin, section != selected {
            pinned = pinned == section ? nil : section
        } else if !pin {
            selectedRaw = section.rawValue
            if pinned == section { pinned = nil }
        }
    }

    private func badge(_ section: ToolSection) -> ToolBadge? {
        switch section {
        case .capture: targets.devices.contains { tools.isRecording($0) } ? .recording : nil
        case .network: targets.devices.contains { network.isCapturing($0) } ? .active : nil
        case .design: !targets.isGroup && (!design.settings(for: device).isDefault || design.isActive(on: device)) ? .active : nil
        case .location: location.playback == .playing ? .active : nil
        case .drive: !targets.isGroup && drive.isShown(on: device) ? .active : nil
        default: nil
        }
    }

    /// A tool as a card: its name, and what it has.
    private func panel(_ section: ToolSection, closable: Bool) -> some View {
        let gated = !section.worksWithoutDevice
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Label(section.title(for: device), systemImage: section.symbol).font(.system(size: 12, weight: .semibold))
                Spacer(minLength: 0)
                if closable {
                    Button { pinned = nil } label: { Image(systemName: "xmark").font(.system(size: 9, weight: .semibold)) }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .help("Close this tool")
                }
            }
            content(section)
                .disabled(gated && (!usable || isWorking))
                .opacity(gated && !usable ? 0.5 : 1)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.separator, lineWidth: 1))
    }

    @ViewBuilder
    private func content(_ section: ToolSection) -> some View {
        switch section {
        case .apps: if targets.isGroup { GroupAppsView(targets: targets) } else { AppsListView(device: device) }
        case .install: InstallAppView(targets: targets)
        case .url: OpenURLView(targets: targets)
        case .share: ShareToAppView(targets: targets)
        case .library: ApkLibrarySection(device: device, usable: usable)
        case .drive: DriveToolView(device: device)
        case .location: LocationToolView(targets: targets.devices, model: location)
        case .display: DisplayToolsView(targets: targets)
        case .accessibility: AccessibilityToolsView(targets: targets)
        case .network: NetworkToolsView(targets: targets)
        case .notifications: if targets.isGroup { GroupNotificationsView(targets: targets) } else { NotificationsView(device: device) }
        case .permissions: PermissionsView(device: device)
        case .camera: if device.platform == .android { AndroidCameraView(device: device) } else { CameraToolsView(device: device) }
        case .hardware: HardwareView(device: device)
        case .capture: CaptureToolsView(targets: targets)
        case .design: DesignToolsView(device: device)
        case .tools: if targets.isGroup { GroupSystemToolsView(targets: targets) } else { SystemToolsView(device: device) }
        case .device: ManageDeviceView(device: device, onGone: onGone)
        }
    }

    private func messageBar(_ message: DeviceToolsViewModel.Message) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: message.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .foregroundStyle(message.isError ? Color.red : Color.green)
            Text(message.text).font(.system(size: 11)).lineLimit(3)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let tool = message.missingTool { InstallToolButton(tool: tool, title: "How to install") }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.quaternary)
    }
}

/// Fetches the app list only once the Apps section is opened.
private struct AppsListView: View {
    let device: Device
    @Environment(DeviceToolsViewModel.self) private var tools
    @State private var includeSystem = false
    @State private var filter = ""
    @State private var didRequest = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                TextField("Filter", text: $filter).textFieldStyle(.roundedBorder).controlSize(.small)
                Toggle("System", isOn: $includeSystem)
                    .toggleStyle(.checkbox).controlSize(.small)
                    .onChange(of: includeSystem) { _, value in
                        Task { await tools.loadApps(for: device, includeSystem: value) }
                    }
                Button { reload() } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
            }
            content
        }
        .task {
            guard !didRequest, tools.appsState == .idle else { return }
            didRequest = true
            await tools.loadApps(for: device, includeSystem: includeSystem)
        }
    }

    @ViewBuilder
    private var content: some View {
        if tools.appsState == .loading {
            ProgressView().controlSize(.small).frame(maxWidth: .infinity)
        } else if let error = tools.appsError {
            Text(error).font(.system(size: 11)).foregroundStyle(.red)
        } else if filtered.isEmpty {
            Hint("No apps found")
        } else {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(filtered) { app in
                    AppRow(device: device, app: app)
                    Divider()
                }
            }
        }
    }

    private var filtered: [InstalledApp] {
        guard !filter.isEmpty else { return tools.apps }
        return tools.apps.filter { $0.matches(filter) }
    }

    private func reload() {
        Task { await tools.loadApps(for: device, includeSystem: includeSystem) }
    }
}

/// Starts, stops or empties an app on several devices at once, by the one id they are given: the apps that have the same id on
/// both platforms work everywhere, and a device that does not know it says so.
private struct GroupAppsView: View {
    let targets: ToolTargets
    @Environment(DeviceToolsViewModel.self) private var tools
    @State private var app = ""

    private var id: String { app.trimmingCharacters(in: .whitespaces) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Package or bundle id", text: $app).textFieldStyle(.roundedBorder).controlSize(.small).onSubmit { run(.launch(app: id)) }
            HStack {
                ToolButton(title: "Launch", systemImage: "play.fill") { run(.launch(app: id)) }
                ToolButton(title: "Stop", systemImage: "stop.fill") { run(.stopApp(app: id)) }
                ToolButton(title: "Relaunch", systemImage: "arrow.clockwise") { run(.relaunch(app: id)) }
                    .help("Simulators only")
                ToolButton(title: "Clear Data", systemImage: "trash") { run(.clearData(app: id)) }
            }
            .disabled(id.isEmpty)
            Hint("The same id goes to every device. The list of installed apps is for one device: switch to Focused for it.")
        }
    }

    private func run(_ tool: DeviceTool) {
        Task { await tools.perform(tool, on: targets.devices) }
    }
}

/// What the tools of one device do that several can do at once.
private struct GroupSystemToolsView: View {
    let targets: ToolTargets
    @Environment(DeviceToolsViewModel.self) private var tools

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                ToolButton(title: "Reboot", systemImage: "arrow.triangle.2.circlepath") {
                    Task { await tools.perform(.reboot, on: targets.devices) }
                }
            }
            Hint("Logs, the shell, scrcpy and the storage folder are for one device: switch to Focused for those.")
        }
    }
}

private struct AppRow: View {
    let device: Device
    let app: InstalledApp
    @Environment(DeviceToolsViewModel.self) private var tools

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(app.name).font(.system(size: 12, weight: .medium)).lineLimit(1)
                if app.name != app.id {
                    Text(app.id).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            Button { run(.launch(app: app.id)) } label: { Image(systemName: "play.fill") }
                .buttonStyle(.plain).foregroundStyle(.blue)
            Menu {
                if device.platform == .ios && !device.isPhysical {
                    Button("Relaunch") { run(.relaunch(app: app.id)) }
                }
                Button("Stop") { run(.stopApp(app: app.id)) }
                if DeviceTool.clearData(app: app.id).isSupported(for: device) {
                    Button("Clear Data") { run(.clearData(app: app.id)) }
                }
                if device.platform == .ios, !device.isPhysical {
                    Button("Show Data Folder") { run(.revealAppData(app: app.id)) }
                }
                if DeviceTool.extractApp(app: app.id, to: "").isSupported(for: device) {
                    Button(device.platform == .ios ? "Save App to Mac…" : "Save APK to Mac…") { chooseFolderAndExtract() }
                }
                Divider()
                Button("Uninstall", role: .destructive) { run(.uninstall(app: app.id)) }
            } label: {
                Image(systemName: "ellipsis").foregroundStyle(.secondary)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .frame(width: 20)
        }
        .padding(.vertical, 5)
    }

    private func run(_ tool: DeviceTool) {
        Task { await tools.perform(tool, on: device) }
    }

    /// The folder the app's file goes to; an app that comes in splits makes a folder of its own in it.
    private func chooseFolderAndExtract() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Save Here"
        panel.message = "Where should \(app.name) be saved?"
        panel.directoryURL = URL(fileURLWithPath: NSHomeDirectory() + "/Downloads")
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        run(.extractApp(app: app.id, to: folder.path))
    }
}

private struct InstallAppView: View {
    let targets: ToolTargets
    @Environment(DeviceToolsViewModel.self) private var tools
    @Environment(ApkLibraryViewModel.self) private var library
    @State private var source = ""

    /// The builds kept in the APK Library, for a group; one device has the whole list under the file picker. A simulator or an iPhone in a group skips them like any other .apk.
    private var libraryMenu: some View {
        Menu {
            ForEach(library.entries) { entry in
                Button([entry.label, entry.versionDescription].compactMap { $0 }.joined(separator: " · ")) {
                    Task { await tools.perform(.install(library.filePath(of: entry)), on: targets.devices) }
                }
            }
        } label: {
            Label("From Library", systemImage: "shippingbox")
        }
        .controlSize(.small)
        .fixedSize()
    }

    private var extensions: [String] {
        Array(Set(targets.devices.flatMap { device -> [String] in
            guard device.platform == .ios else { return ["apk", "apkm", "xapk", "aab", "apks"] }
            return device.isPhysical ? ["ipa", "app", "gz", "zip"] : ["app", "gz", "zip"]
        }))
    }

    private var hint: String {
        if targets.isGroup {
            return "Each device takes the builds that fit it (.apk on Android, .app or .tar.gz on a simulator, .ipa on an iPhone); the others are skipped."
        }
        let device = targets.primary
        guard device.platform == .ios else { return "An .apk, an .apkm or .xapk bundle, an .apks set, or an .aab (.apks and .aab need bundletool: brew install bundletool)." }
        return device.isPhysical ? "A signed .ipa or .app, or a .tar.gz / .zip containing one."
                                 : "A .app, or a .tar.gz / .zip containing one (EAS and Expo builds work)."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Hint(hint)
            HStack {
                ToolButton(title: "Choose File…", systemImage: "doc") {
                    FilePicker.chooseFile(extensions: extensions) { path in
                        Task { await tools.perform(.install(path), on: targets.devices) }
                    }
                }
                if targets.isGroup, targets.includes(.android), !library.entries.isEmpty {
                    libraryMenu
                }
            }
            if !targets.isGroup, targets.primary.platform == .android {
                Divider()
                Text("APK Library").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                ApkLibrarySection(device: targets.primary, usable: targets.primary.state == .running)
            }
            HStack {
                TextField("or paste a URL", text: $source)
                    .textFieldStyle(.roundedBorder).controlSize(.small)
                    .onSubmit(install)
                ToolButton(title: "Install", action: install)
                    .disabled(source.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
    }

    private func install() {
        let value = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        Task { await tools.perform(.install(value), on: targets.devices) }
    }
}

private struct OpenURLView: View {
    let targets: ToolTargets
    @Environment(DeviceToolsViewModel.self) private var tools
    @State private var url = ""

    var body: some View {
        HStack {
            TextField("https:// or app://", text: $url)
                .textFieldStyle(.roundedBorder).controlSize(.small)
                .onSubmit(open)
            ToolButton(title: "Open", action: open)
                .disabled(url.trimmingCharacters(in: .whitespaces).isEmpty)
        }
    }

    private func open() {
        let value = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        Task { await tools.perform(.openURL(value), on: targets.devices) }
    }
}

private struct DisplayToolsView: View {
    let targets: ToolTargets
    @Environment(DeviceToolsViewModel.self) private var tools

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            row("Appearance") {
                ToolButton(title: "Dark", systemImage: "moon.fill") { run(.appearance(dark: true)) }
                ToolButton(title: "Light", systemImage: "sun.max.fill") { run(.appearance(dark: false)) }
            }
            if targets.offers(.statusBar(clean: true)) {
                row("Status bar", only: .ios) {
                    ToolButton(title: "Clean 9:41") { run(.statusBar(clean: true)) }
                    ToolButton(title: "Reset") { run(.statusBar(clean: false)) }
                }
            }
            if targets.offers(.rotate) {
                row("Orientation") {
                    ToolButton(title: "Rotate", systemImage: "rotate.right") { run(.rotate) }
                }
            }
            if targets.includes(.android) {
                row("Animations", only: .android) {
                    ToolButton(title: "Off") { run(.animations(enabled: false)) }
                    ToolButton(title: "On") { run(.animations(enabled: true)) }
                }
            }
            if targets.offers(.softKeyboard(show: true)) {
                row("Keyboard") {
                    ToolButton(title: "Show", systemImage: "keyboard") { run(.softKeyboard(show: true)) }
                    ToolButton(title: "Default") { run(.softKeyboard(show: false)) }
                }
                Text("Show puts the on-screen keyboard up when a field has the focus, as on a phone with no keyboard attached: an emulator or simulator hides it while it has a hardware keyboard (Android also when a test tool left its own input method). A field that has the focus already needs a tap.")
                    .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if targets.offers(.showTaps(enabled: true)) {
                row("Show taps") {
                    ToolButton(title: "On") { run(.showTaps(enabled: true)) }
                    ToolButton(title: "Off") { run(.showTaps(enabled: false)) }
                }
                Text("A dot under the pointer in the mirror, for recordings of the screen. Android also shows the touches of a finger on the device itself.")
                    .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// A row of buttons; `only` marks what just one of the platforms has.
    private func row(_ title: String, only: Platform? = nil, @ViewBuilder buttons: () -> some View) -> some View {
        HStack {
            HStack(spacing: 3) {
                Text(title).font(.system(size: 11)).foregroundStyle(.secondary)
                if let only { PlatformMark(platform: only, size: 9) }
            }
            .frame(width: 74, alignment: .leading)
            buttons()
            Spacer(minLength: 0)
        }
    }

    private func run(_ tool: DeviceTool) {
        Task { await tools.perform(tool, on: targets.devices) }
    }
}

/// The accessibility settings a person can switch on, for checking an app against them: one switch for each that the devices have.
private struct AccessibilityToolsView: View {
    let targets: ToolTargets
    @Environment(DeviceToolsViewModel.self) private var tools
    /// What is on, as the first running device says.
    @State private var on: Set<AccessibilityOption> = []
    @State private var loaded = false

    private var reader: Device? { targets.devices.first { $0.state == .running } }

    private var options: [AccessibilityOption] {
        AccessibilityOption.allCases.filter { targets.offers(.accessibility($0, enabled: true)) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(options) { option in
                Toggle(isOn: Binding(get: { on.contains(option) }, set: { set(option, $0) })) {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(option.title).font(.system(size: 12))
                        Text(option.detail(on: reader?.platform ?? targets.primary.platform))
                            .font(.system(size: 10)).foregroundStyle(.secondary)
                    }
                }
                .toggleStyle(.switch)
                .controlSize(.small)
                .disabled(!loaded || reader == nil)
            }
            if targets.includes(.ios) {
                Text("An iOS app that is running reads these when it starts: start it again to see a change.")
                    .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if targets.devices.contains(where: { $0.platform == .ios && $0.isPhysical }) {
                Text("An iPhone or iPad on a cable has no accessibility settings to switch from here.")
                    .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .task(id: reader?.id) { await load() }
    }

    private func load() async {
        guard let reader else { loaded = false; return }
        on = await tools.accessibility(of: reader)
        loaded = true
    }

    private func set(_ option: AccessibilityOption, _ enabled: Bool) {
        if enabled { on.insert(option) } else { on.remove(option) }
        let devices = targets.devices
        Task {
            await tools.perform(.accessibility(option, enabled: enabled), on: devices)
            await load()
        }
    }
}

/// Slows the network of the device down: the same presets as the Network panel.
private struct NetworkToolsView: View {
    let targets: ToolTargets
    @Environment(NetworkViewModel.self) private var network
    @State private var latency = ""
    @State private var down = ""
    @State private var up = ""
    @State private var isWorking = false
    @State private var connectionNote: String?

    private var device: Device { targets.primary }

    /// The emulators among the targets that run: the only devices that lose their internet this way.
    private var emulators: [Device] { targets.devices.filter { network.slowsEmulator($0) && $0.state == .running } }

    /// What the devices have, or Mixed when they do not agree.
    private var current: NetworkConditions {
        let all = targets.devices.map { network.conditions(for: $0) }
        return all.dropFirst().allSatisfy { $0 == all[0] } ? all[0] : NetworkConditions(name: "Mixed")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Network").font(.system(size: 11)).foregroundStyle(.secondary).frame(width: 74, alignment: .leading)
                Picker("", selection: Binding(get: { current.name }, set: choose)) {
                    ForEach(NetworkConditions.presets) { Text($0.name).tag($0.name) }
                    if !NetworkConditions.presets.contains(where: { $0.name == current.name }) { Text(current.name).tag(current.name) }
                }
                .labelsHidden().frame(maxWidth: 190)
                Spacer(minLength: 0)
            }
            Text(current.isLimited ? current.summary : "The network runs at full speed.")
                .font(.system(size: 11)).foregroundStyle(current.isLimited ? Color.orange : Color.secondary)
            HStack(spacing: 6) {
                field("ms", $latency)
                field("kbps down", $down)
                field("kbps up", $up)
                Button("Apply") {
                    let custom = NetworkConditions(name: "Custom", latencyMs: Int(latency) ?? 0, downKbps: Int(down) ?? 0, upKbps: Int(up) ?? 0)
                    set(custom)
                }
                .controlSize(.small)
            }
            Text(explanation)
                .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if targets.devices.contains(where: { !network.slowsEmulator($0) }), let message = network.setupMessage {
                Text(message).font(.system(size: 11)).foregroundStyle(.blue).fixedSize(horizontal: false, vertical: true)
            }
            if !radioDevices.isEmpty { radios }
            if !emulators.isEmpty { connection }
        }
    }

    /// The Android devices among the targets that run: the ones that have radios to switch.
    private var radioDevices: [Device] { targets.devices.filter { network.hasRadios($0) } }

    private var radios: some View {
        VStack(alignment: .leading, spacing: 4) {
            Divider()
            Text("Connections").font(.system(size: 11)).foregroundStyle(.secondary)
            RadiosView(devices: radioDevices)
        }
    }

    /// An emulator that lost its internet (after the Mac slept, usually) is repaired here, without a restart.
    private var connection: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Internet").font(.system(size: 11)).foregroundStyle(.secondary).frame(width: 74, alignment: .leading)
                Button("Check") { run(repairing: false) }.controlSize(.small)
                Button("Repair") { run(repairing: true) }.controlSize(.small)
                Button("Force Repair") { run(repairing: true, force: true) }.controlSize(.small)
                    .help("Switches the Wi-Fi of the emulator off and on even when the internet seems to work: mobile data can work while the Wi-Fi never joined its network")
                if isWorking { ProgressView().controlSize(.small) }
                Spacer(minLength: 0)
            }
            .disabled(isWorking)
            if let warning = network.hostDNSWarning {
                Label(warning.summary, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 11)).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            Text(connectionNote ?? "After the Mac slept, an emulator can lose its DNS: apps cannot load and nothing says why. "
                 + "Repair points it at your Mac's DNS again, without a restart. Force Repair also switches its Wi-Fi off and on, "
                 + "when the Wi-Fi will not connect although mobile data works.")
                .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .task { await network.refreshHostDNSWarning() }
    }

    private func run(repairing: Bool, force: Bool = false) {
        isWorking = true
        connectionNote = nil
        Task {
            await network.refreshHostDNSWarning()
            var lines: [String] = []
            for emulator in emulators {
                if repairing {
                    lines.append(await network.repairEmulatorNetwork(emulator, force: force))
                } else {
                    let health = Self.describe(await network.checkEmulatorNetwork(emulator), of: emulator)
                    lines.append(health + (await network.emulatorWifiStatus(emulator).map { " \($0)." } ?? ""))
                }
            }
            connectionNote = lines.joined(separator: "\n")
            isWorking = false
        }
    }

    private static func describe(_ health: EmulatorNetworkHealth?, of device: Device) -> String {
        switch health {
        case .healthy: "The network of \(device.name) works."
        case .dnsDown: "\(device.name) cannot resolve names. Repair puts that right."
        case .unreachable: "Nothing gets out of \(device.name). Repair turns its network off and on again."
        case nil: "Could not tell for \(device.name): it may be offline on purpose."
        }
    }

    private var explanation: String {
        if targets.isGroup {
            return "Each device is slowed on its own: emulators by the emulator, the others through Deckhand's proxy, which starts capturing them. "
                + "No Limit puts them all back."
        }
        if network.slowsEmulator(device) {
            return "The emulator slows down all of its traffic, with or without capturing. Offline turns airplane mode on."
        }
        let how = "It goes through Deckhand's proxy: choosing a speed starts capturing this device by itself, and No Limit stops it again "
            + "(capturing you started yourself stays). Only what uses the system proxy is slowed: HTTP/3 (QUIC), the networking of a game or "
            + "map engine, and raw sockets go round it. Offline fails every connection."
        return network.isCapturing(device) ? "Capturing is on for this device, which is what applies the slowdown. " + how : how
    }

    private func field(_ title: String, _ value: Binding<String>) -> some View {
        TextField(title, text: value).textFieldStyle(.roundedBorder).controlSize(.small).multilineTextAlignment(.trailing)
    }

    private func choose(_ name: String) {
        guard let preset = NetworkConditions.presets.first(where: { $0.name == name }) else { return }
        set(preset)
    }

    /// One after the other: they share the proxy, and each may have to start capturing first.
    private func set(_ conditions: NetworkConditions) {
        Task { for device in targets.devices { await network.setConditions(conditions, for: device) } }
    }
}

private struct CaptureToolsView: View {
    let targets: ToolTargets
    @Environment(DeviceToolsViewModel.self) private var tools

    private var recording: [Device] { targets.devices.filter { tools.isRecording($0) } }
    private var notRecording: [Device] { targets.devices.filter { !tools.isRecording($0) && DeviceTool.startRecording.isSupported(for: $0) } }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                ToolButton(title: "Screenshot", systemImage: "camera") { run(.screenshot, on: targets.devices) }
                if !notRecording.isEmpty {
                    ToolButton(title: "Record", systemImage: "record.circle") { run(.startRecording, on: notRecording) }
                }
                if !recording.isEmpty {
                    ToolButton(title: "Stop Recording", systemImage: "stop.circle.fill") { run(.stopRecording, on: recording) }
                }
                if let device = targets.devices.first {
                    ToolButton(title: "Video to GIF…", systemImage: "photo.on.rectangle") { chooseVideo(for: device) }
                }
            }
            Hint("Saved to \(Preferences.captureDirectory). Change it in Settings.")
        }
    }

    private func run(_ tool: DeviceTool, on devices: [Device]) {
        Task { await tools.perform(tool, on: devices) }
    }

    /// A GIF of a video that is on this Mac: a recording of Deckhand's or any other.
    private func chooseVideo(for device: Device) {
        FilePicker.chooseFile(extensions: ["mp4", "mov", "webm", "m4v"]) { path in
            Task { await tools.makeGIF(of: path, on: device) }
        }
    }
}

private struct SystemToolsView: View {
    let device: Device
    @Environment(DeviceToolsViewModel.self) private var tools
    @Environment(DeviceListViewModel.self) private var list

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                if DeviceTool.logs.isSupported(for: device) {
                    ToolButton(title: "Logs", systemImage: "text.alignleft") { run(.logs) }
                }
                if device.platform == .android {
                    ToolButton(title: "Shell", systemImage: "apple.terminal") { run(.shell) }
                }
                if DeviceTool.revealStorage.isSupported(for: device) {
                    ToolButton(title: "Show in Finder", systemImage: "folder") { run(.revealStorage) }
                }
            }
            HStack {
                if device.platform == .android {
                    ToolButton(title: "scrcpy", systemImage: "rectangle.on.rectangle") { run(.scrcpy) }
                }
                if !device.isPhysical, device.state == .running {
                    ToolButton(title: "Restart", systemImage: "arrow.clockwise") { Task { await list.perform(.restart, on: device) } }
                        .help("Stops the \(device.platform == .ios ? "simulator" : "emulator") and starts it again from its saved state")
                }
                if DeviceTool.reboot.isSupported(for: device) {
                    ToolButton(title: "Reboot", systemImage: "arrow.triangle.2.circlepath") { run(.reboot) }
                }
            }
            if DeviceTool.keepAwake(enabled: true, minutes: nil).isSupported(for: device) {
                let holding = tools.isKeepingAwake(device)
                HStack {
                    ToolButton(title: holding ? "Let it lock" : "Keep awake", systemImage: holding ? "lock" : "sun.max") {
                        run(.keepAwake(enabled: !holding, minutes: nil))
                    }
                    .help("Presses Shift on the phone every few seconds so it does not lock. Settings › Physical devices sets how often and for how long.")
                    if let until = tools.keepingAwakeUntil(device) {
                        Text("until \(until.formatted(date: .omitted, time: .shortened))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            Divider()
            DeviceInfoView(device: device)
        }
    }

    private func run(_ tool: DeviceTool) {
        Task { await tools.perform(tool, on: device) }
    }
}

private struct ManageDeviceView: View {
    let device: Device
    let onGone: () -> Void
    @Environment(DeviceListViewModel.self) private var listModel
    @Environment(DeviceManagementViewModel.self) private var management
    @State private var newName = ""
    @State private var confirmingDelete = false
    @State private var hardware: AvdHardwareOptions?

    private var stopped: Bool { device.state == .stopped }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            DeviceInfoView(device: device)
            if !device.isPhysical, device.state == .running {
                ToolButton(title: "Restart", systemImage: "arrow.clockwise") { Task { await listModel.perform(.restart, on: device) } }
                    .help("Stops the \(device.platform == .ios ? "simulator" : "emulator") and starts it again from its saved state")
            }
            Divider()
            if !stopped { Hint("Stop the device to rename, clone or delete it.") }
            HStack {
                TextField("New name", text: $newName).textFieldStyle(.roundedBorder).controlSize(.small)
                ToolButton(title: "Rename") { apply { await management.rename(device, to: newName) } }
                if device.platform == .ios {
                    ToolButton(title: "Clone") { applyStaying { await management.clone(device, name: newName) } }
                }
            }
            .disabled(!stopped || newName.trimmingCharacters(in: .whitespaces).isEmpty)
            if device.platform == .android {
                hardwareEditor
            }
            if let error = management.error {
                Text(error).font(.system(size: 11)).foregroundStyle(.red)
            }
            if confirmingDelete {
                HStack {
                    Text("Delete \(device.name)?").font(.system(size: 11))
                    ToolButton(title: "Delete", role: .destructive) { apply { await management.delete(device) } }
                    ToolButton(title: "Cancel") { confirmingDelete = false }
                }
            } else {
                ToolButton(title: "Delete…", systemImage: "trash", role: .destructive) { confirmingDelete = true }
                    .disabled(!stopped)
            }
        }
        .disabled(management.isWorking)
        .onAppear { management.dismissError() }
    }

    @ViewBuilder
    private var hardwareEditor: some View {
        if hardware != nil {
            Divider()
            AvdOptionsForm(options: Binding(get: { hardware ?? AvdHardwareOptions() }, set: { hardware = $0 }))
            HStack {
                ToolButton(title: "Save Hardware") {
                    guard let options = hardware else { return }
                    Task {
                        if await management.updateHardware(of: device, to: options) { hardware = nil }
                    }
                }
                ToolButton(title: "Cancel") { hardware = nil }
            }
            Divider()
        } else {
            ToolButton(title: "Edit Hardware…", systemImage: "cpu") {
                hardware = management.hardwareOptions(of: device) ?? AvdHardwareOptions()
            }
            .disabled(!stopped)
        }
    }

    private func apply(_ work: @escaping () async -> Bool) {
        Task {
            if await work() {
                await listModel.refresh()
                onGone()
            }
        }
    }

    private func applyStaying(_ work: @escaping () async -> Bool) {
        Task {
            if await work() {
                newName = ""
                await listModel.refresh()
            }
        }
    }
}
