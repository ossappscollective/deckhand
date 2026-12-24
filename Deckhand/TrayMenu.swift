import AppKit
import DeckhandCore

/// The menu a right-click (or control-click) on the menu bar icon opens. A click on the icon itself still opens the popover:
/// SwiftUI's MenuBarExtra has no menu of its own, so the right-click is caught on the status item's window.
@MainActor
final class TrayMenu {
    struct Actions {
        var devices: () -> [Device]
        var stoppedDevices: () -> [Device]
        var startInDeckhand: (Device) -> Void
        var openHub: (_ deviceId: String?) -> Void
        var refresh: () -> Void
        var openSettings: () -> Void
        /// How many Android drives are mounted, and what ejecting them all does.
        var mountedDrives: () -> Int = { 0 }
        var ejectDrives: () -> Void = {}
        /// The drive of a running device, or nil when it cannot be one (only an Android device can).
        var driveStatus: (Device) -> DriveStatus? = { _ in nil }
        var mountDrive: (Device) -> Void = { _ in }
        var openDrive: (Device) -> Void = { _ in }
        var ejectDrive: (Device) -> Void = { _ in }
    }

    /// The items a running Android device has for its drive, which show and hide as the drive goes through its states while the
    /// menu is open.
    private struct DriveEntry {
        let device: Device
        let row: NSMenuItem
        let mount: NSMenuItem
        let open: NSMenuItem
        let eject: NSMenuItem

        func apply(_ status: DriveStatus?) {
            guard let status else {
                [mount, open, eject].forEach { $0.isHidden = true }
                row.state = .off
                return
            }
            let mounted = status.drive.isMounted
            row.state = mounted ? .on : .off
            row.toolTip = mounted ? "Mounted as a drive" : nil
            switch status.drive {
            case .off, .failed:
                mount.title = "Mount as Drive"
                mount.isEnabled = true
            case .starting:
                mount.title = "Mounting the Drive…"
                mount.isEnabled = false
            case .mounted, .stopping:
                break
            }
            let showsMount = !mounted && status.drive != .stopping
            mount.isHidden = !showsMount
            open.isHidden = !mounted
            eject.isHidden = !(mounted || status.drive == .stopping)
            eject.title = status.drive == .stopping ? "Ejecting the Drive…" : "Eject Drive"
            eject.isEnabled = mounted
        }
    }

    private var actions: Actions
    private var monitor: Any?
    private var driveEntries: [DriveEntry] = []

    init(actions: Actions) {
        self.actions = actions
    }

    func update(_ actions: Actions) {
        self.actions = actions
    }

    func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.rightMouseDown, .leftMouseDown]) { [weak self] event in
            guard let self, event.window.map(Self.isStatusItemWindow) == true else { return event }
            let wantsMenu = event.type == .rightMouseDown || event.modifierFlags.contains(.control)
            guard wantsMenu, let view = event.window?.contentView else { return event }
            let menu = self.makeMenu()
            // the menu is built from the state of the moment; a drive that goes on while it is open (the mount takes a few
            // seconds) changes its items
            let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshDriveItems() }
            }
            if !self.driveEntries.isEmpty { RunLoop.main.add(timer, forMode: .common) }
            NSMenu.popUpContextMenu(menu, with: event, for: view)
            timer.invalidate()
            return nil
        }
    }

    private static func isStatusItemWindow(_ window: NSWindow) -> Bool {
        String(describing: type(of: window)).contains("StatusBar")
    }

    private func makeMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false

        menu.addItem(item("Open Deckhand", symbol: "macwindow") { [actions] in actions.openHub(nil) })

        driveEntries = []
        let running = actions.devices()
        if !running.isEmpty {
            menu.addItem(.separator())
            menu.addItem(header("Running"))
            for device in running {
                let title = "\(device.name) · \(device.osVersion)"
                let row = item(title, symbol: device.platform == .ios ? "iphone.gen3" : "smartphone") { [actions] in
                    actions.openHub(device.id)
                }
                menu.addItem(row)
                if let status = actions.driveStatus(device) { addDriveItems(of: device, row: row, status: status, to: menu) }
            }
        }

        let stopped = actions.stoppedDevices()
        if !stopped.isEmpty {
            let start = NSMenuItem(title: "Start in Deckhand", action: nil, keyEquivalent: "")
            start.image = NSImage(systemSymbolName: "play.fill", accessibilityDescription: nil)
            start.submenu = startMenu(stopped)
            menu.addItem(.separator())
            menu.addItem(start)
        }

        let drives = actions.mountedDrives()
        if drives > 0 {
            menu.addItem(.separator())
            menu.addItem(item("Eject All Drives", symbol: "eject") { [actions] in actions.ejectDrives() })
        }

        menu.addItem(.separator())
        menu.addItem(item("Refresh Devices", symbol: "arrow.clockwise") { [actions] in actions.refresh() })
        menu.addItem(item("Settings…", symbol: "gearshape", key: ",") { [actions] in actions.openSettings() })
        menu.addItem(.separator())
        menu.addItem(item("About Deckhand", symbol: "info.circle") { Self.showAbout() })
        menu.addItem(item("Quit Deckhand", symbol: "power", key: "q") { NSApplication.shared.terminate(nil) })
        return menu
    }

    /// The items under a running Android device: mount it as a drive, or open and eject it. The row carries a check mark while it is mounted.
    private func addDriveItems(of device: Device, row: NSMenuItem, status: DriveStatus, to menu: NSMenu) {
        let mount = item("Mount as Drive", symbol: "externaldrive") { [actions] in actions.mountDrive(device) }
        let open = item("Open Drive", symbol: "externaldrive.connected.to.line.below") { [actions] in actions.openDrive(device) }
        let eject = item("Eject Drive", symbol: "eject") { [actions] in actions.ejectDrive(device) }
        for entry in [mount, open, eject] {
            entry.indentationLevel = 1
            menu.addItem(entry)
        }
        let entry = DriveEntry(device: device, row: row, mount: mount, open: open, eject: eject)
        entry.apply(status)
        driveEntries.append(entry)
    }

    private func refreshDriveItems() {
        for entry in driveEntries { entry.apply(actions.driveStatus(entry.device)) }
    }

    /// Boots a device without a window of its own and opens the Deckhand window on it.
    private func startMenu(_ devices: [Device]) -> NSMenu {
        let menu = NSMenu()
        for (title, platform) in [("iOS Simulators", Platform.ios), ("Android Emulators", Platform.android)] {
            let group = devices.filter { $0.platform == platform }
            guard !group.isEmpty else { continue }
            if menu.items.count > 0 { menu.addItem(.separator()) }
            menu.addItem(header(title))
            for device in group {
                menu.addItem(item("\(device.name) · \(device.osVersion)", symbol: platform == .ios ? "iphone.gen3" : "smartphone") { [actions] in
                    actions.startInDeckhand(device)
                })
            }
        }
        return menu
    }

    private func header(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    private func item(_ title: String, symbol: String, key: String = "", handler: @escaping () -> Void) -> NSMenuItem {
        let item = HandlerMenuItem(title: title, keyEquivalent: key, handler: handler)
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        return item
    }

    static func showAbout() {
        NSApp.activate(ignoringOtherApps: true)
        let credits = NSMutableAttributedString(
            string: "Start, mirror, inspect and control iOS Simulators, Android Emulators and devices.\n",
            attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor])
        credits.append(NSAttributedString(
            string: "github.com/ossappscollective/deckhand",
            attributes: [.font: NSFont.systemFont(ofSize: 11),
                         .link: URL(string: "https://github.com/ossappscollective/deckhand")!]))
        let centered = NSMutableParagraphStyle()
        centered.alignment = .center
        credits.addAttribute(.paragraphStyle, value: centered, range: NSRange(location: 0, length: credits.length))
        NSApp.orderFrontStandardAboutPanel(options: [.credits: credits])
    }
}

/// A menu item that runs a closure when chosen.
private final class HandlerMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, keyEquivalent: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: keyEquivalent)
        target = self
    }

    required init(coder: NSCoder) { fatalError("init(coder:) is not used") }

    @objc private func run() { handler() }
}
