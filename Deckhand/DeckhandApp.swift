import SwiftUI
import DeckhandCore

@main
struct DeckhandApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var viewModel: DeviceListViewModel
    @State private var sharing: DeviceSharing
    @State private var toolsModel = DeviceToolsViewModel(
        captureDirectory: { Preferences.captureDirectory },
        terminalApp: { Preferences.terminalApp },
        recordingFormat: { Preferences.recordingFormat },
        makesGIF: { Preferences.makesGIF },
        helperAPK: { Bundle.main.path(forResource: "DeckhandHelper", ofType: "apk") },
        androidInspector: AndroidInspector(bundled: { Bundle.main.path(forResource: "DeckhandAndroidInspector", ofType: "zip") },
                                           locateSDK: { Preferences.locateSDK() }),
        locateSDK: { Preferences.locateSDK() })
    @State private var managementModel = DeviceManagementViewModel { Preferences.locateSDK() }
    @State private var cameraModel = VirtualCameraViewModel()
    @State private var apkLibrary = ApkLibraryViewModel { Preferences.locateSDK() }
    @State private var hubRouter = HubRouter()
    @State private var networkModel = NetworkViewModel(
        defaults: .standard,
        helperAPK: { Bundle.main.path(forResource: "DeckhandHelper", ofType: "apk") },
        locateSDK: { Preferences.locateSDK() })
    @State private var installCenter = InstallRequestCenter.shared
    @State private var mcpController = MCPController()
    @State private var appTools = AppToolsController()
    @State private var commandLine = CommandLineToolController()
    @State private var flows = FlowRecordingViewModel()
    @State private var design = DesignToolsViewModel()
    @State private var location = LocationViewModel(routingServer: { Preferences.routingServer }, locateSDK: { Preferences.locateSDK() })
    @State private var drive: DriveController
    /// The reader of Android screens that a recording keeps connected.
    private let hierarchy = AndroidHierarchy(
        archive: AndroidInspector(bundled: { Bundle.main.path(forResource: "DeckhandAndroidInspector", ofType: "zip") },
                                  locateSDK: { Preferences.locateSDK() }),
        locateSDK: { Preferences.locateSDK() })
    @State private var inspector = InspectorService(
        dylib: InspectorDylib(bundled: { Bundle.main.path(forResource: "DeckhandInspector", ofType: "zip") }),
        android: AndroidInspector(bundled: { Bundle.main.path(forResource: "DeckhandAndroidInspector", ofType: "zip") },
                                  locateSDK: { Preferences.locateSDK() }))

    init() {
        Preferences.registerDefaults()
        // a run that crashed while capturing leaves the macOS proxy pointing at a proxy that is gone
        NetworkViewModel.restoreSystemProxyForQuit()
        let list = DeviceListViewModel(
            launchOptions: { Preferences.androidLaunchOptions },
            cameraSetup: { AndroidCameraStore().setup(for: $0) },
            showPhysicalDevices: { Preferences.showPhysicalDevices },
            locateBaguette: { SimulatorInputSession.locate() },
            locateSDK: { Preferences.locateSDK() })
        _viewModel = State(initialValue: list)
        let drives = DriveController(list: list)
        AppDelegate.drive = drives
        _drive = State(initialValue: drives)
        let bridge = DeviceBridgeServer(
            saveDirectory: { Preferences.shareDirectory },
            folders: { Preferences.sharedFolders.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true) } },
            copyText: { text in
                DispatchQueue.main.async {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
            })
        _sharing = State(initialValue: DeviceSharing(
            server: bridge,
            locateSDK: { Preferences.locateSDK() },
            helperAPK: { Bundle.main.path(forResource: "DeckhandHelper", ofType: "apk") },
            devices: {
                var seen: Set<String> = []
                return (list.androidDevices + list.iosDevices + list.physicalDevices.filter { $0.platform == .android }).filter { seen.insert($0.id).inserted }
            },
            isEnabled: { Preferences.shareWithMac },
            iosApp: IOSShareApp(bundled: { Bundle.main.path(forResource: "DeckhandShareIOS", ofType: "zip") })))
    }

    var body: some Scene {
        MenuBarExtra {
            MenuBarPanelView()
                .environment(viewModel)
                .environment(toolsModel)
                .environment(managementModel)
                .environment(cameraModel)
                .environment(apkLibrary)
                .environment(hubRouter)
                .environment(networkModel)
                .environment(design)
                .environment(location)
                .environment(drive)
                .frame(width: 340, height: 560)
        } label: {
            MenuBarLabel(center: installCenter, list: viewModel, router: hubRouter, network: networkModel, drive: drive, onLaunch: startBackground)
        }
        .menuBarExtraStyle(.window)

        Window("Deckhand", id: "hub") {
            HubView()
                .modifier(CameraAccessAlert())
                .onAppear { AppDelegate.network = networkModel }
                .environment(viewModel)
                .environment(toolsModel)
                .environment(managementModel)
                .environment(cameraModel)
                .environment(apkLibrary)
                .environment(hubRouter)
                .environment(installCenter)
                .environment(networkModel)
                .environment(inspector)
                .environment(flows)
                .environment(design)
                .environment(location)
                .environment(mcpController)
                .environment(appTools)
                .environment(drive)
        }
        .defaultSize(width: 1180, height: 720)
        .defaultLaunchBehavior(.suppressed)
        .commands { DeviceCommands() }

        Settings {
            SettingsView()
                .environment(mcpController)
                .environment(appTools)
                .environment(commandLine)
                .environment(sharing)
                .environment(drive)
        }
    }

    /// The MCP server drives the same models as the window, so what an assistant starts or captures shows there. It may be
    /// the only thing that captures, with no window ever opened: the quit clean-up has to know the network model.
    private func startBackground() {
        sharing.start()
        commandLine.refreshInstalledCopy()
        drive.start()
        startMCP()
    }

    private func startMCP() {
        AppDelegate.network = networkModel
        appTools.attach(devices: { viewModel.androidDevices + viewModel.physicalDevices.filter { $0.platform == .android } })
        mcpController.attach(DeckhandMCP(devices: viewModel, tools: toolsModel, network: networkModel, camera: cameraModel,
                                         apkLibrary: apkLibrary, inspector: inspector, flows: flows, hierarchy: hierarchy, location: location,
                                         sharing: sharing,
                                         sharedFolders: { Preferences.sharedFolders.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true) } },
                                         inApp: appTools.server,
                                         locateSDK: { Preferences.locateSDK() }))
    }
}
