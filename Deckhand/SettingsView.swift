import SwiftUI
import DeckhandCore

struct SettingsView: View {
    @AppStorage(Preferences.sdkPathKey) private var androidSdkPath = ""
    @AppStorage("mcpClient") private var clientRaw = MCPClient.claudeCode.rawValue
    @AppStorage(Preferences.muteAudioKey) private var muteAudio = false
    @AppStorage(Preferences.hostGraphicsKey) private var hostGraphics = true
    @AppStorage(Preferences.extraArgumentsKey) private var extraArguments = ""
    @AppStorage(Preferences.captureDirectoryKey) private var captureDirectory = ""
    @AppStorage(Preferences.recordingFormatKey) private var recordingFormat = RecordingFormat.mp4VeryFast.rawValue
    @AppStorage(Preferences.makeGIFKey) private var makesGIF = false
    @AppStorage(Preferences.terminalAppKey) private var terminalId = "terminal"
    @AppStorage(Preferences.terminalCustomAppKey) private var terminalCustomName = ""
    @AppStorage(Preferences.menuBarIndicatorKey) private var menuBarIndicator = MenuBarIndicator.iconAndCount
    @AppStorage(Preferences.deviceClickKey) private var deviceClick = DeviceOpenMode.deckhand
    @AppStorage(Preferences.showPhysicalDevicesKey) private var showPhysicalDevices = true
    @AppStorage(PhoneKeyboardSetting.defaultsKey) private var phoneKeyboard = PhoneKeyboardSetting.automatic.rawValue
    @AppStorage(KeepAwakeSetting.intervalKey) private var keepAwakeInterval = KeepAwakeSetting.defaultInterval
    @AppStorage(KeepAwakeSetting.minutesKey) private var keepAwakeMinutes = KeepAwakeSetting.defaultMinutes
    @AppStorage(Preferences.syncClipboardKey) private var syncClipboard = true
    @AppStorage(Preferences.keepCameraReadyKey) private var keepCameraReady = false
    @AppStorage(Preferences.logBufferKey) private var logBuffer = 50_000
    @AppStorage(Preferences.networkPortKey) private var networkPort = 0
    @AppStorage(Preferences.routingServerKey) private var routingServer = ""
    @AppStorage(Preferences.shareWithMacKey) private var shareWithMac = true
    @AppStorage(Preferences.shareDirectoryKey) private var shareDirectory = ""
    @State private var sharedFolders = Preferences.sharedFolders
    @Environment(MCPController.self) private var mcp
    @Environment(DeviceSharing.self) private var sharing
    @Environment(AppToolsController.self) private var appTools
    @Environment(CommandLineToolController.self) private var commandLine
    @State private var launchModel = LaunchAtLoginModel()
    @State private var linkHandler = LinkHandlerModel()

    var body: some View {
        TabView {
            tab("General", "gearshape") {
            Section {
                Toggle("Launch at login", isOn: Binding(
                    get: { launchModel.isEnabled },
                    set: { launchModel.set($0) }
                ))
                if let message = launchModel.errorMessage {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }

            Section("Menu bar") {
                Picker("Show running simulators and emulators", selection: $menuBarIndicator) {
                    ForEach(MenuBarIndicator.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                Picker("Clicking a device in the popover opens", selection: $deviceClick) {
                    ForEach(DeviceOpenMode.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                Text("A stopped device is started the same way: without a window of its own for Deckhand, with it for the other. A double-click does the other one. The icon gets radio waves while a device is running; right-click it for a menu with the window, Settings, About and Quit.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Physical devices") {
                Toggle("Show connected iPhones, iPads and Android phones", isOn: $showPhysicalDevices)
                Text("Uses adb and devicectl. Turn off to only list simulators and emulators.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Picker("Keyboard layout of iPhones", selection: $phoneKeyboard) {
                    ForEach(PhoneKeyboardSetting.allCases) { Text($0.title).tag($0.rawValue) }
                }
                Text("An iPhone reads the keys Deckhand types with the layout of its hardware keyboard (Settings, General, Keyboard, Hardware Keyboard), which follows its region: a French phone reads w as z. Automatic follows this Mac's region. Takes effect the next time the phone's mirror or an assistant starts typing.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Stepper(value: $keepAwakeInterval, in: 5...300, step: 5) {
                    Text("Keep awake presses Shift every \(keepAwakeInterval) seconds")
                }
                Stepper(value: $keepAwakeMinutes, in: 1...1440, step: 5) {
                    Text("and holds for \(keepAwakeMinutes) minutes at most")
                }
                Text("Keep awake (the Tools card of an iPhone, and the MCP tool keep_awake) presses Shift on the phone so it does not lock: it types nothing and counts as someone being there. Press more often than the phone's Auto-Lock delay (30 seconds at the shortest). The hold ends on its own, so a forgotten one does not keep the phone lit. It cannot unlock a phone that has locked already.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Terminal") {
                Picker("Open Shell and Logs in", selection: $terminalId) {
                    ForEach(TerminalApp.presets, id: \.id) { app in
                        Text(app.isInstalled ? app.title : "\(app.title) (not installed)").tag(app.id)
                    }
                    Text("Other…").tag("custom")
                }
                if terminalId == "custom" {
                    TextField("Application name", text: $terminalCustomName, prompt: Text("Hyper"))
                }
                Text(terminalId == "custom"
                     ? "Any terminal that opens a .command file when given to `open -a`."
                     : "Used by the Shell and Logs actions.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Screenshots & recordings") {
                HStack {
                    TextField("Save to", text: $captureDirectory, prompt: Text("~/Desktop"))
                    Button("Choose…") {
                        FilePicker.chooseDirectory { captureDirectory = $0 }
                    }
                }
                Picker("Android video", selection: $recordingFormat) {
                    ForEach(RecordingFormat.allCases) { format in Text(format.title).tag(format.rawValue) }
                }
                Text(VideoConverter.locate() == nil
                     ? "An emulator records WebM files that are about twenty times bigger than MP4. Install ffmpeg to get MP4: brew install ffmpeg."
                     : "An emulator records WebM files that are about twenty times bigger than MP4: Deckhand converts one when you stop (about two seconds for a minute) and removes the WebM.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Toggle("Also save a GIF of each recording", isOn: $makesGIF)
                Text("A GIF is 320 pixels wide at 10 frames a second, made with ffmpeg next to the video. The tools column has Video to GIF… for a video you already have.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            }
            tab("Android", "smartphone") {
            Section("Android") {
                TextField("SDK Path", text: $androidSdkPath,
                          prompt: Text("/Users/you/Library/Android/sdk"))
                Text("Leave empty to auto-detect from $ANDROID_HOME, $ANDROID_SDK_ROOT, ~/Library/Android/sdk, or the adb on your PATH (Homebrew's too). Phones only need platform-tools/adb; emulators also need the emulator.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Emulator launch") {
                Toggle("Start without sound", isOn: $muteAudio)
                Text("Adds -no-audio. Each device's menu then offers Start with Sound for a single launch.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Toggle("Draw with the Mac's GPU", isOn: $hostGraphics)
                Text("Adds -gpu host. Without it an emulator started without a window (Start) draws on the CPU, which is slow. It overrides the Graphics option of each emulator; turn it off to keep theirs.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("Extra arguments", text: $extraArguments, prompt: Text("-gpu host -no-boot-anim"))
                Text("Passed to every emulator start, cold boot and wipe. Quote values containing spaces.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            }
            tab("Logs", "text.alignleft") {
                Section("Log panel") {
                    Picker("Lines kept per device", selection: $logBuffer) {
                        ForEach([5_000, 10_000, 25_000, 50_000, 100_000, 250_000, 500_000], id: \.self) {
                            Text($0.formatted()).tag($0)
                        }
                    }
                    Text("The oldest lines are dropped once the log is full. A larger buffer keeps more history and uses more memory (roughly 200 bytes a line); a simulator can produce well over a thousand lines a second.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            tab("Network", "network") {
                Section("Proxy") {
                    TextField("Port", value: $networkPort, format: .number.grouping(.never), prompt: Text("Automatic"))
                        .frame(maxWidth: 220)
                    Text("Leave empty or 0 for automatic: port 8899, or a free port when that one is taken. A port you choose is used as is and capturing fails if it is busy. It applies the next time capturing starts.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            tab("Location", "location") {
                Section("Routes") {
                    TextField("Routing server", text: $routingServer, prompt: Text(Routing.publicServer.absoluteString))
                    Text("Routes drawn on the map are found with Valhalla on OpenStreetMap roads. The default is the community server, which is shared: it asks for light use and may refuse a burst of requests. Set the address of your own Valhalla server (https://host:8002) for heavy use or offline work. Maps come from OpenFreeMap, and place search from Photon.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            ToolsSettingsView().tabItem { Label("Tools", systemImage: "shippingbox") }
            tab("Drives", "externaldrive") { DriveSettingsForm() }
            tab("Sharing", "square.and.arrow.down.on.square") { sharingSections }
            tab("MCP", "sparkles") { mcpSections }
            tab("Mirror", "rectangle.on.rectangle") {
            Section("Mirror") {
                Toggle("Sync the clipboard with the mirrored device", isOn: $syncClipboard)
                Text("While a mirror is open, what you copy on the Mac is available to paste on the device and the other way round. Turn off if you copy secrets you do not want on a test device.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Simulator camera") {
                Toggle("Keep the camera ready in the simulators shown", isOn: $keepCameraReady)
                Text("An app only gets the simulator camera when it starts, so a camera started later reaches only apps that opened after it. With this on, the camera library is loaded in every simulator in the window: apps that start from then on can use a camera you start afterwards, with no restart. Until you start one they see a camera that shows nothing instead of none, so leave it off to test how an app behaves with no camera.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Install links") {
                Toggle("Open expo-orbit:// links in Deckhand", isOn: Binding(
                    get: { linkHandler.isDefault },
                    set: { linkHandler.setDefault($0) }))
                Text("EAS and Expo \"Open in Orbit\" links download the build and ask which device to install it on. Turn off to give the links back to Expo Orbit.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let message = linkHandler.errorMessage {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }

            }
        }
        // wide enough for every tab, and the window can be resized (narrower, the tabs that do not fit go behind a chevron)
        .frame(minWidth: 500, idealWidth: 720, maxWidth: .infinity, minHeight: 430, idealHeight: 520, maxHeight: .infinity)
        // a Settings window has no resize handles unless it is told it may have them
        .background(WindowAccessor { $0?.styleMask.insert(.resizable) })
        .onAppear {
            launchModel.refresh()
            linkHandler.refresh()
        }
    }

    @ViewBuilder
    private var sharingSections: some View {
        Section("Devices and this Mac") {
            Toggle("Share with this Mac", isOn: $shareWithMac)
            Text("Installs a small Deckhand app on every Android device (an emulator or a phone) and iOS simulator that is running. Deckhand then appears in the share sheet of every app: text you share goes to the clipboard of this Mac, a file is saved in the folder below. In the file picker of every app (the Files app on iOS), \"Deckhand\" shows the folders you add here. On an iOS simulator, turn Deckhand on once: in the share sheet under More, and in Files under Browse › ⋯ › Edit.")
                .font(.caption)
                .foregroundStyle(.secondary)
            if shareWithMac {
                if sharing.readyDeviceIds.isEmpty {
                    Text("No device is ready yet. A device that is running is set up within a few seconds.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Label("Ready on \(sharing.readyDeviceIds.count) device\(sharing.readyDeviceIds.count == 1 ? "" : "s")", systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.green)
                }
                if let received = sharing.lastReceived {
                    Text("Last received: \(received.summary) from \(received.deviceName)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let error = sharing.error {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
        }

        Section("Shared from a device") {
            HStack {
                TextField("Save files to", text: $shareDirectory, prompt: Text("~/Downloads"))
                Button("Choose…") {
                    FilePicker.chooseDirectory { shareDirectory = $0 }
                }
            }
            Text("A file that already exists is kept: the new one gets a number (photo 2.png).")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .disabled(!shareWithMac)

        Section("Mac folders in the device's file picker") {
            ForEach(sharedFolders, id: \.self) { folder in
                HStack {
                    Image(systemName: "folder")
                    Text((folder as NSString).abbreviatingWithTildeInPath)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button {
                        sharedFolders.removeAll { $0 == folder }
                        Preferences.sharedFolders = sharedFolders
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless)
                    .help("Stop sharing this folder")
                }
            }
            Button("Add Folder…") {
                FilePicker.chooseDirectory { path in
                    guard !sharedFolders.contains(path) else { return }
                    sharedFolders.append(path)
                    Preferences.sharedFolders = sharedFolders
                }
            }
            Text(sharedFolders.isEmpty
                 ? "No folder is shared: apps on the device see none of your files. Add one to let them open its files, read-only."
                 : "Apps on the devices can open the files in these folders, and nothing else on the Mac, read-only. Deckhand has to be running.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .disabled(!shareWithMac)
    }

    @ViewBuilder
    private var mcpSections: some View {
        @Bindable var mcp = mcp
        Section("AI assistants") {
            Toggle("Let AI assistants drive devices (MCP server)", isOn: $mcp.isEnabled)
            Text("Claude Code, Codex, opencode, Cursor and other MCP clients can then list and boot devices, look at their screen, tap and type, install apps, read logs and record network traffic. Deckhand listens on this Mac only (127.0.0.1), and a client needs the token below.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Toggle("Read-only: the AI can look but not change anything", isOn: $mcp.isReadOnly)
            Toggle("Allow destructive tools: erase, uninstall, clear data, shell", isOn: $mcp.allowsDestructive)
            Text("What an AI asked and what ran is in the AI tab of the window's bottom panel, where it can also be paused.")
                .font(.caption)
                .foregroundStyle(.secondary)
            LabeledContent("Port") {
                TextField("Port", value: $mcp.port, format: .number.grouping(.never))
                    .labelsHidden()
                    .frame(maxWidth: 90)
            }
            switch mcp.state {
            case .off: EmptyView()
            case .running(let port):
                Label("Listening on 127.0.0.1:\(port)", systemImage: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.green)
            case .failed(let message):
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }

        Section("Connect a client") {
            let client = MCPClient(rawValue: clientRaw) ?? .claudeCode
            LabeledContent("Address") { Text(mcp.endpoint).textSelection(.enabled).font(.system(.caption, design: .monospaced)) }
            Picker("Assistant", selection: $clientRaw) {
                ForEach(MCPClient.allCases) { Text($0.title).tag($0.rawValue) }
            }
            Text(client.note)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(mcp.preview(for: client))
                .font(.system(size: 10.5, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
            Button("Copy for \(client.title)") { mcp.copy(mcp.snippet(for: client)) }
            HStack {
                Button("Copy Token") { mcp.copy(mcp.token) }
                Button("New Token…") { mcp.regenerateToken() }
            }
            Text("Anyone with the token can run commands on your devices, including `adb shell`, erase and uninstall. A new token ends every connection that uses the old one.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .disabled(!mcp.isEnabled)

        appToolsSections
        commandLineSections
    }

    @ViewBuilder
    private var commandLineSections: some View {
        Section("Command line tool") {
            Text("`deckhand flow run flows/` runs flow files against an app that offers tools, from a terminal, with no assistant. It talks to this Deckhand, so Deckhand has to be running and the MCP server on.")
                .font(.caption)
                .foregroundStyle(.secondary)
            if !commandLine.isAvailable {
                Label("This build of Deckhand has no command line tool inside it.", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
            } else {
                commandLineStatusRow
                HStack {
                    switch commandLine.status.state {
                    case .notInstalled:
                        Button("Install") { commandLine.install() }
                    case .outdated:
                        Button("Update") { commandLine.install() }
                        Button("Uninstall") { commandLine.uninstall() }
                    case .installed:
                        Button("Uninstall") { commandLine.uninstall() }
                    case .foreign:
                        EmptyView()
                    }
                    if commandLine.status.state == .notInstalled {
                        Button("Install for All Programs in /usr/local/bin…") { commandLine.installForAllUsers() }
                            .help("Asks for the administrator's password. /usr/local/bin is on the PATH of every shell.")
                    }
                }
                .disabled(commandLine.isBusy)
                if commandLine.needsPath {
                    DisclosureGroup("Add \((commandLine.status.directory as NSString).abbreviatingWithTildeInPath) to your PATH") {
                        Text("Deckhand will add one marked block to each of these files (a copy of a file that is changed is kept as <file>.deckhand-backup), and nothing else. Uninstall takes the blocks out.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        ForEach(commandLine.startupPreview, id: \.path) { entry in
                            VStack(alignment: .leading, spacing: 2) {
                                Text((entry.path as NSString).abbreviatingWithTildeInPath + "  (\(entry.shell))")
                                    .font(.caption.weight(.semibold))
                                Text(entry.block)
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(6)
                                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
                            }
                        }
                        Button("Add to PATH") { commandLine.addToPath() }
                            .disabled(commandLine.isBusy)
                    }
                }
                if let message = commandLine.message {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(commandLine.isError ? Color.red : Color.secondary)
                        .textSelection(.enabled)
                }
            }
        }
        .task { await commandLine.refresh() }
    }

    @ViewBuilder
    private var commandLineStatusRow: some View {
        let status = commandLine.status
        let place = (status.directory as NSString).abbreviatingWithTildeInPath
        switch status.state {
        case .notInstalled:
            Label("Not installed", systemImage: "circle.dashed")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .installed(let version):
            Label("Installed in \(place) (version \(version))", systemImage: "checkmark.circle.fill")
                .font(.caption)
                .foregroundStyle(.green)
        case .outdated(let installed, let bundled):
            Label("Installed in \(place), but out of date (version \(installed), this Deckhand has \(bundled))", systemImage: "arrow.triangle.2.circlepath")
                .font(.caption)
                .foregroundStyle(.orange)
        case .foreign:
            Label("\(place)/deckhand is a different program: Deckhand leaves it alone.", systemImage: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.red)
        }
        if let shadow = status.shadowedBy {
            Label("Another deckhand comes first on your PATH: \((shadow as NSString).abbreviatingWithTildeInPath)", systemImage: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.orange)
        }
        switch status.onPath {
        case true? where status.state != .notInstalled:
            Label("\(place) is on the PATH of your shell (\((commandLine.loginShell as NSString).lastPathComponent))", systemImage: "checkmark.circle")
                .font(.caption)
                .foregroundStyle(.secondary)
        case false?:
            Label("\(place) is not on the PATH of your shell (\((commandLine.loginShell as NSString).lastPathComponent))", systemImage: "xmark.circle")
                .font(.caption)
                .foregroundStyle(.secondary)
        default:
            EmptyView()
        }
    }

    @ViewBuilder
    private var appToolsSections: some View {
        @Bindable var appTools = appTools
        Section("App tools") {
            Toggle("Let apps offer tools to assistants", isOn: $appTools.isEnabled)
            Text("A development build of an app can connect to Deckhand (the agent-bridge protocol, a WebSocket) and offer functions that an assistant calls inside the app: open a screen with given data, navigate, seed or read state. The assistant uses app_tools and app_call. Deckhand listens on this Mac only unless you set a token, and the connection is for debug builds: an app should not ship it.")
                .font(.caption)
                .foregroundStyle(.secondary)
            LabeledContent("Port") {
                TextField("Port", value: $appTools.port, format: .number.grouping(.never))
                    .labelsHidden()
                    .frame(maxWidth: 90)
            }
            Toggle("Forward the port to Android devices with adb reverse", isOn: $appTools.forwardsToAndroid)
            Text("On: an app on an Android device dials 127.0.0.1 and Deckhand knows which device it is on. Off: Deckhand makes no reverse (and takes away the one it made); an emulator dials 10.0.2.2, a phone the address of this Mac (it needs the token). A device can say otherwise: right-click its picture › App tools.")
                .font(.caption)
                .foregroundStyle(.secondary)
            SecureField("Token (optional)", text: $appTools.token)
            Text("Without a token only this Mac's own processes can connect, and a web page of another origin is refused. With one, any host on the network that knows it can: use it for a phone that reaches the Mac by its address.")
                .font(.caption)
                .foregroundStyle(.secondary)
            switch appTools.state {
            case .off: EmptyView()
            case .listening(let port):
                Label("Listening on port \(port) · \(appTools.appCount) app\(appTools.appCount == 1 ? "" : "s") connected", systemImage: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.green)
            case .failed(let message):
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
    }

    /// Each tab is its own scrolling form, so the window stays a fixed size however many options a tab has.
    private func tab<Content: View>(_ title: String, _ symbol: String, @ViewBuilder _ content: () -> Content) -> some View {
        Form { content() }
            .formStyle(.grouped)
            .tabItem { Label(title, systemImage: symbol) }
    }
}
