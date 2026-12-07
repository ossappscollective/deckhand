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
        case .running: device.isPhysical ? "Connected" : "Running"
        case .booting: "Booting…"
        case .stopped: "Stopped"
        case .unavailable: device.statusNote ?? "Unavailable"
        }
    }
}

/// The management sections for one device, shared by the popover page and the window inspector.
struct DeviceManageContent: View {
    let device: Device
    /// When the window applies the tools to several devices at once, those devices (running ones, the focused first);
    /// `device` is then only the one that names the page.
    var group: [Device]?
    let onGone: () -> Void

    @Environment(DeviceToolsViewModel.self) private var tools
    @State private var expanded: Set<Section> = []

    enum Section: Hashable {
        case apps, library, install, url, location, display, network, capture, design, camera, notifications, permissions, hardware, tools, device
    }

    private var targets: ToolTargets { ToolTargets(devices: group.flatMap { $0.isEmpty ? nil : $0 } ?? [device]) }

    private var usable: Bool { targets.devices.contains { $0.state == .running } }

    private var isWorking: Bool { targets.devices.contains { tools.isWorking(on: $0) } }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 8) {
                    if device.state == .unavailable {
                        Hint(device.statusNote ?? "This device is not available.")
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 6)
                    } else if !usable {
                        Hint("Start the device to use these tools.")
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 6)
                    }
                    if !targets.isGroup, device.platform == .android {
                        CardSection(title: "APK Library", systemImage: "shippingbox", isExpanded: binding(.library)) {
                            ApkLibrarySection(device: device, usable: usable)
                        }
                    }
                    runningSections
                    if targets.isGroup {
                        Hint("Apps, APK Library, Camera, Tools and the device's own settings are for one device: switch to Focused for those.")
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 6)
                    } else if !device.isPhysical {
                        CardSection(title: "Device", systemImage: "iphone", isExpanded: binding(.device)) {
                            ManageDeviceView(device: device, onGone: onGone)
                        }
                    }
                }
                .padding(10)
            }
            if let message = targets.isGroup ? tools.message : tools.message(for: device) { messageBar(message) }
        }
        .onAppear { tools.reset() }
        .onChange(of: device.id) { _, _ in
            tools.reset()
            expanded = []
        }
    }

    @ViewBuilder
    private var runningSections: some View {
        Group {
            if !targets.isGroup, targets.offers(.launch(app: "")) {
                CardSection(title: "Apps", systemImage: "square.grid.2x2", isExpanded: binding(.apps)) {
                    AppsListView(device: device)
                }
            }
            if targets.offers(.install("")) {
                CardSection(title: "Install App", systemImage: "square.and.arrow.down", isExpanded: binding(.install)) {
                    InstallAppView(targets: targets)
                }
            }
            if targets.offers(.openURL("")) {
                CardSection(title: "Open URL", systemImage: "link", isExpanded: binding(.url)) {
                    OpenURLView(targets: targets)
                }
            }
            if targets.offers(.location(latitude: 0, longitude: 0)) {
                CardSection(title: "Location", systemImage: "location", isExpanded: binding(.location)) {
                    LocationView(targets: targets)
                }
            }
            if targets.offers(.appearance(dark: true)) {
                CardSection(title: "Display & Developer", systemImage: "paintbrush", isExpanded: binding(.display)) {
                    DisplayToolsView(targets: targets)
                }
            }
            CardSection(title: "Network", systemImage: "gauge.with.dots.needle.33percent", isExpanded: binding(.network)) {
                NetworkToolsView(targets: targets)
            }
            if targets.offers(.screenshot) {
                CardSection(title: "Capture", systemImage: "camera", isExpanded: binding(.capture)) {
                    CaptureToolsView(targets: targets)
                }
            }
            if !targets.isGroup, targets.offers(.screenshot) {
                CardSection(title: "Design", systemImage: "ruler", isExpanded: binding(.design)) {
                    DesignToolsView(device: device)
                }
            }
            if !targets.isGroup, device.platform == .ios && !device.isPhysical {
                CardSection(title: "Camera", systemImage: "video", isExpanded: binding(.camera)) {
                    CameraToolsView(device: device)
                }
            }
            if !targets.isGroup, !device.isPhysical || device.platform == .android {
                CardSection(title: "Notifications", systemImage: "bell", isExpanded: binding(.notifications)) {
                    NotificationsView(device: device)
                }
                CardSection(title: "Permissions & Language", systemImage: "hand.raised", isExpanded: binding(.permissions)) {
                    PermissionsView(device: device)
                }
            }
            if !targets.isGroup, !device.isPhysical {
                CardSection(title: device.platform == .ios ? "Face ID & Touch ID" : "Emulator", systemImage: "cpu", isExpanded: binding(.hardware)) {
                    HardwareView(device: device)
                }
            }
            if !targets.isGroup, targets.offers(.logs, .shell, .revealStorage, .scrcpy, .reboot) {
                CardSection(title: "Tools", systemImage: "terminal", isExpanded: binding(.tools)) {
                    SystemToolsView(device: device)
                }
            }
        }
        .disabled(!usable || isWorking)
        .opacity(usable ? 1 : 0.5)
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

    private func binding(_ section: Section) -> Binding<Bool> {
        Binding(
            get: { expanded.contains(section) },
            set: { if $0 { expanded.insert(section) } else { expanded.remove(section) } })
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
        return tools.apps.filter {
            $0.name.localizedCaseInsensitiveContains(filter) || $0.id.localizedCaseInsensitiveContains(filter)
        }
    }

    private func reload() {
        Task { await tools.loadApps(for: device, includeSystem: includeSystem) }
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
                if device.platform == .android {
                    Button("Clear Data") { run(.clearData(app: app.id)) }
                } else {
                    Button("Show Data Folder") { run(.revealAppData(app: app.id)) }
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
}

private struct InstallAppView: View {
    let targets: ToolTargets
    @Environment(DeviceToolsViewModel.self) private var tools
    @State private var source = ""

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

private struct LocationView: View {
    let targets: ToolTargets
    @Environment(DeviceToolsViewModel.self) private var tools
    @State private var latitude = ""
    @State private var longitude = ""

    private var coordinate: (Double, Double)? {
        guard let lat = Double(latitude.replacingOccurrences(of: ",", with: ".")),
              let lon = Double(longitude.replacingOccurrences(of: ",", with: ".")),
              (-90...90).contains(lat), (-180...180).contains(lon) else { return nil }
        return (lat, lon)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                TextField("Latitude", text: $latitude).textFieldStyle(.roundedBorder).controlSize(.small)
                TextField("Longitude", text: $longitude).textFieldStyle(.roundedBorder).controlSize(.small)
            }
            HStack {
                ToolButton(title: "Set Location", systemImage: "location.fill") {
                    guard let (lat, lon) = coordinate else { return }
                    Task { await tools.perform(.location(latitude: lat, longitude: lon), on: targets.devices) }
                }
                .disabled(coordinate == nil)
                if targets.includes(.ios) {
                    ToolButton(title: "Clear") { Task { await tools.perform(.clearLocation, on: targets.devices) } }
                }
            }
        }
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
                row("Status bar") {
                    ToolButton(title: "Clean 9:41") { run(.statusBar(clean: true)) }
                    ToolButton(title: "Reset") { run(.statusBar(clean: false)) }
                }
            }
            if targets.includes(.android) {
                if targets.offers(.rotate) {
                    row("Orientation") {
                        ToolButton(title: "Rotate", systemImage: "rotate.right") { run(.rotate) }
                    }
                }
                row("Animations") {
                    ToolButton(title: "Off") { run(.animations(enabled: false)) }
                    ToolButton(title: "On") { run(.animations(enabled: true)) }
                }
                row("Show taps") {
                    ToolButton(title: "On") { run(.showTaps(enabled: true)) }
                    ToolButton(title: "Off") { run(.showTaps(enabled: false)) }
                }
            }
        }
    }

    private func row(_ title: String, @ViewBuilder buttons: () -> some View) -> some View {
        HStack {
            Text(title).font(.system(size: 11)).foregroundStyle(.secondary).frame(width: 74, alignment: .leading)
            buttons()
            Spacer(minLength: 0)
        }
    }

    private func run(_ tool: DeviceTool) {
        Task { await tools.perform(tool, on: targets.devices) }
    }
}

/// Slows the network of the device down: the same presets as the Network panel.
private struct NetworkToolsView: View {
    let targets: ToolTargets
    @Environment(NetworkViewModel.self) private var network
    @State private var latency = ""
    @State private var down = ""
    @State private var up = ""

    private var device: Device { targets.primary }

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
            + "(capturing you started yourself stays). Apps that ignore the system proxy are not slowed. Offline fails every connection."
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
            if device.platform == .android {
                HStack {
                    ToolButton(title: "scrcpy", systemImage: "rectangle.on.rectangle") { run(.scrcpy) }
                    ToolButton(title: "Reboot", systemImage: "arrow.triangle.2.circlepath") { run(.reboot) }
                }
            }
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
