import AppKit
import DeckhandCore
import SwiftUI

/// The app is a menu bar agent: no Dock icon and no place in the app switcher, until a window opens. Becoming a regular app
/// and being the front one are two steps, and the second only counts once the first has settled; done at once, the app
/// shows in the Dock without being in the Command-Tab ring, and the window is not the one that is in front.
@MainActor
enum AppActivation {
    static func bringToFront() {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(200))
            NSApp.activate(ignoringOtherApps: true)
            let hub = NSApp.windows.first { !($0 is NSPanel) && $0.canBecomeMain && $0.isVisible && $0.title == "Deckhand" }
            hub?.makeKeyAndOrderFront(nil)
        }
    }
}

/// The popover of the menu bar icon. SwiftUI closes it when you click outside it, but not when you switch app with
/// Command-Tab, or when something it started opens a window of its own.
@MainActor
final class StatusPopover {
    static let shared = StatusPopover()

    weak var window: NSWindow? {
        didSet {
            guard window !== oldValue else { return }
            observer.map(NotificationCenter.default.removeObserver)
            observer = nil
            guard let window else { return }
            // The popover does not make the app the active one, so there may be no "resigned active" when another app
            // is chosen; it does lose its key status, and that is what closes it. Not while something it opened itself
            // (a menu, a popover of its own) is key.
            observer = NotificationCenter.default.addObserver(
                forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(80))
                    guard let self, let window = self.window, window.isVisible else { return }
                    if let key = NSApp.keyWindow, key === window || (window.childWindows ?? []).contains(key) { return }
                    self.close()
                }
            }
        }
    }

    private var observer: NSObjectProtocol?
    private let workspaceObserver: NSObjectProtocol

    init() {
        // Another app coming to the front closes it, whatever the popover's own key status was.
        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            guard app?.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
            Task { @MainActor in StatusPopover.shared.close() }
        }
    }

    func close() {
        guard let window, window.isVisible else { return }
        window.orderOut(nil)
    }
}

/// Which devices the Deckhand window shows; set by the popover when it hands over.
@MainActor
@Observable
final class HubRouter {
    /// The panes on the stage, in order, and the one with the focus. Remembered between launches.
    let workspace = HubWorkspace(defaults: .standard)

    /// The device the window acts on: the focused pane. Choosing one shows it alone; nil clears the stage.
    var selection: String? {
        get { workspace.focus }
        set { if let newValue { workspace.show(newValue) } else { workspace.clear() } }
    }

    /// A tool that a menu asks the window to open, on the device it names. The window takes it (and sets it back to nil) when it
    /// shows, so it also works when the menu had to open the window first.
    var requestedTool: ToolSection?

    /// Asks the window to show `tool` of a device: the device comes into focus (it stays with the others on the stage when it is
    /// on it), and the tools column opens on the tool.
    func showTool(_ tool: ToolSection, on deviceId: String) {
        if workspace.contains(deviceId) { workspace.focus(deviceId) } else { selection = deviceId }
        requestedTool = tool
    }
}

/// A build to install, arriving through an `expo-orbit://` or `deckhand://` link.
@MainActor
@Observable
final class InstallRequestCenter {
    static let shared = InstallRequestCenter()

    var pending: InstallRequest?
    /// Bumped on every link so the menu bar label can open the window.
    private(set) var openCount = 0
    /// The devices a build is being downloaded to and installed on, after the question was answered.
    private(set) var installing: [Device] = []
    /// What the last install said, until it is dismissed.
    private(set) var outcome: DeviceToolsViewModel.Message?

    /// Installs the build on each of `devices`, side by side, in the background: the question is closed by now, and the result is
    /// told by `outcome` (a device that is not on the stage has no pane to tell it).
    func install(_ request: InstallRequest, on devices: [Device], using tools: DeviceToolsViewModel) {
        guard !devices.isEmpty else { return }
        outcome = nil
        installing = devices
        Task {
            await tools.perform(.install(request.url.absoluteString), on: devices)
            installing = []
            outcome = tools.message ?? DeviceToolsViewModel.Message(
                text: devices.count == 1 ? "Installed on \(devices[0].name)" : "Installed on \(devices.count) devices", isError: false)
        }
    }

    func dismissOutcome() { outcome = nil }

    func receive(_ request: InstallRequest) {
        pending = request
        openCount += 1
    }

    /// `deckhand://hub` just opens the window.
    func showWindow() {
        openCount += 1
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Set when the window first opens; capturing only starts from there.
    @MainActor static var network: NetworkViewModel?
    /// The drives and Finder locations, unmounted before the app quits.
    @MainActor static var drive: DriveController?
    private var signalSources: [DispatchSourceSignal] = []

    func applicationDidResignActive(_ notification: Notification) {
        Task { @MainActor in StatusPopover.shared.close() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // helpers a killed or crashed earlier run left behind (log streams, mirrors) would keep running for ever
        ChildProcesses.shared.reapOrphans()
        // a plain `kill` or a stopped debug session would otherwise skip applicationWillTerminate
        for signalNumber in [SIGTERM, SIGINT, SIGHUP] {
            signal(signalNumber, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: .main)
            source.setEventHandler {
                // the drives are unmounted first, while the app can still serve them
                Task { @MainActor in
                    await Self.drive?.stopForSignal()
                    Self.cleanUp()
                    exit(0)
                }
            }
            source.resume()
            signalSources.append(source)
        }
    }

    /// A drive that is in use keeps the app from quitting until the person says what to do (see `DriveController.prepareToQuit`).
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let drive = Self.drive else { return .terminateNow }
        Task { @MainActor in
            sender.reply(toApplicationShouldTerminate: await drive.prepareToQuit())
        }
        return .terminateLater
    }

    /// The camera is injected into the simulator's launchd environment, and the helpers are separate processes:
    /// neither may outlive the app.
    func applicationWillTerminate(_ notification: Notification) {
        Self.cleanUp()
    }

    private static func cleanUp() {
        VirtualCameraViewModel.disarmForQuit()
        InspectorService.disarmForQuit()
        // the Mac's proxy settings and the Android devices must not keep pointing at a proxy that is gone
        MainActor.assumeIsolated { network?.restoreAndroidForQuit() }
        NetworkViewModel.restoreSystemProxyForQuit()
        ChildProcesses.shared.terminateAll()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            if url.scheme == "deckhand", url.host == "hub" {
                Task { @MainActor in InstallRequestCenter.shared.showWindow() }
                continue
            }
            guard let request = InstallLink.parse(url) else { continue }
            Task { @MainActor in InstallRequestCenter.shared.receive(request) }
        }
    }
}

/// Menu bar icon. It lives as long as the app, so it is where link-triggered windows get opened.
struct MenuBarLabel: View {
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @AppStorage(Preferences.menuBarIndicatorKey) private var indicator = MenuBarIndicator.iconAndCount
    @AppStorage(Preferences.shareWithMacKey) private var sharesWithMac = true
    let center: InstallRequestCenter
    let list: DeviceListViewModel
    let router: HubRouter
    let network: NetworkViewModel
    let drive: DriveController
    let onLaunch: () -> Void
    @State private var tray: TrayMenu?

    private var running: Int { indicator == .never ? 0 : list.runningDevices.count }

    var body: some View {
        HStack(spacing: 3) {
            // the glyph with waves is drawn in the same template colour as the plain one, so it follows the menu bar's tint
            Image(systemName: running > 0 ? "iphone.gen3.radiowaves.left.and.right" : "iphone.gen3")
            if indicator == .iconAndCount, running > 0 { Text("\(running)") }
        }
        .onChange(of: center.openCount) { _, _ in showWindow() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in checkEmulatorNetworks() }
        .task { installTrayMenu() }
        .task { onLaunch() }
        .task(id: runningEmulators) { await checkNewEmulators() }
        .task(id: "\(indicator.rawValue)-\(sharesWithMac)") {
            // the popover refreshes the list only while it is open; the indicator needs it up to date all the time, and so does
            // sharing with the Mac, which sets up a device when it comes up
            guard indicator != .never || sharesWithMac else { return }
            while !Task.isCancelled {
                await list.refresh()
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    private func showWindow() {
        AppActivation.bringToFront()
        openWindow(id: "hub")
    }

    private var runningEmulators: [String] {
        list.androidDevices.filter { $0.state == .running }.map(\.id).sorted()
    }

    /// What goes wrong without the Mac sleeping: an emulator that started before the Wi-Fi access point of the emulators (another one
    /// was started after it) never sees it. That shows once an emulator comes up or goes away, so it looks then, once, and says so
    /// over the emulator, where it used to wait for the person to press Check. Nothing runs while the set of emulators stays the same.
    private func checkNewEmulators() async {
        guard !runningEmulators.isEmpty else { return }
        // the new one needs time to boot and to join its Wi-Fi, and the others to notice theirs went; then two looks, ten seconds apart
        try? await Task.sleep(for: .seconds(40))
        guard !Task.isCancelled else { return }
        await network.checkEmulatorNetworks(list.androidDevices, confirmAfter: .seconds(10))
    }

    /// A Mac that slept often leaves an emulator's DNS stuck, and the person finds out from an app that cannot load.
    /// Looking once the Mac is awake puts the offer to repair it in front of them, in the window or in the menu.
    private func checkEmulatorNetworks() {
        Task {
            // the Mac needs a moment to find its network again, and the emulators to notice it
            try? await Task.sleep(for: .seconds(8))
            await list.refresh()
            await network.refreshHostDNSWarning()
            await network.checkEmulatorNetworks(list.androidDevices, confirmAfter: .seconds(10))
        }
    }

    private func installTrayMenu() {
        let actions = TrayMenu.Actions(
            devices: { list.runningDevices },
            stoppedDevices: { (list.iosDevices + list.androidDevices).filter { $0.state == .stopped } },
            startInDeckhand: { device in
                Task { await list.perform(.startHeadless, on: device) }
                router.selection = device.id
                showWindow()
            },
            openHub: { deviceId in
                if let deviceId { router.selection = deviceId }
                showWindow()
            },
            refresh: { Task { await list.refresh() } },
            openSettings: {
                NSApp.activate(ignoringOtherApps: true)
                openSettings()
            },
            mountedDrives: { drive.mountedCount },
            ejectDrives: { Task { await drive.ejectAll() } },
            driveStatus: { drive.isSupported($0) ? drive.status(for: $0) : nil },
            mountDrive: { device in Task { await drive.mount(device) } },
            openDrive: { device in Task { await drive.openDrive(of: device) } },
            ejectDrive: { device in Task { await drive.eject(device) } })
        if let tray {
            tray.update(actions)
        } else {
            let menu = TrayMenu(actions: actions)
            menu.install()
            tray = menu
        }
    }
}
