import AppKit
import DeckhandCore
import SwiftUI

/// The panel of the Drive tool: an Android device (an emulator or a phone that is up) put on the Mac as a drive that any app can open,
/// and as a location in Finder's sidebar. The tool's card (its name and frame) is the tools column's; a device that cannot be a drive
/// yet (it is off) says what it needs.
struct DriveToolView: View {
    let device: Device
    @Environment(DriveController.self) private var drive
    @State private var confirmingForce = false

    var body: some View {
        if drive.isSupported(device) {
            content
        } else {
            caption("Start the device to put its files on this Mac as a drive.")
        }
    }

    private var status: DriveStatus { drive.status(for: device) }

    private var content: some View {
        VStack(alignment: .leading, spacing: 10) {
            driveBlock
            Divider()
            finderBlock
            Text("Files are read from the device over adb when you open them, so a folder with thousands of photos opens slowly, and over Wi-Fi more slowly still. Only the shared storage is shown, not the system files. It does not use MTP, so the phone does not need to be in file transfer mode.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: The drive

    private var driveBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle("Show in Finder as a drive", isOn: driveBinding)
                .toggleStyle(.switch)
                .controlSize(.small)
                .disabled(isTransitioning)
            driveState
            if status.drive.isMounted { driveButtons }
            if status.pendingWrites > 0 { pendingWrites }
        }
    }

    private var isTransitioning: Bool {
        switch status.drive {
        case .starting, .stopping: true
        case .off, .mounted, .failed: false
        }
    }

    private var driveBinding: Binding<Bool> {
        Binding(
            get: { status.drive.isActive },
            set: { on in
                Task { if on { await drive.mount(device) } else { await drive.eject(device) } }
            })
    }

    @ViewBuilder
    private var driveState: some View {
        switch status.drive {
        case .off:
            caption("The device's storage appears on this Mac as a drive that any app can open. Nothing is copied until a file is used.")
        case .starting:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                caption("Starting…")
            }
        case .mounted(let url):
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    caption("Mounted at")
                    Text(url.path)
                        .font(.system(size: 11, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
                // each message has a field of its own: the Finder location's failure is shown under its own toggle
                if let notice = status.deviceNotice { inUseNotice(notice) }
                if let notice = status.driveNotice { inUseNotice(notice) }
            }
        case .stopping:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                caption("Ejecting…")
            }
        case .failed(let message):
            problem(message)
        }
    }

    private func inUseNotice(_ notice: String) -> some View {
        let inUse = notice == DriveMount.busyNotice
        return Label(inUse ? "In use: close the files that use the drive, then eject again." : notice, systemImage: "exclamationmark.triangle.fill")
            .font(.system(size: 11))
            .foregroundStyle(.orange)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var driveButtons: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Button("Open in Finder") { Task { await drive.openDrive(of: device) } }
                Button("Reveal") { drive.revealDrive(of: device) }
                Button("Eject") { Task { await drive.eject(device) } }
            }
            if status.driveNotice == DriveMount.busyNotice {
                Button("Force Eject…", role: .destructive) { confirmingForce = true }
                    .help("Takes the drive away although files on it are open: what the apps that use it have not saved is lost.")
                    .confirmationDialog("Force eject \(device.name)?", isPresented: $confirmingForce) {
                        Button("Force Eject", role: .destructive) { Task { await drive.forceEject(device) } }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("What the apps that use the drive have not saved is lost.")
                    }
            }
        }
        .controlSize(.small)
        .disabled(isTransitioning)
    }

    private var pendingWrites: some View {
        HStack(spacing: 6) {
            ProgressView().controlSize(.small)
            caption(status.pendingWrites == 1 ? "Copying to the device… (1 file)" : "Copying to the device… (\(status.pendingWrites) files)")
        }
        .help("What you saved on the drive is sent to the device in the background. Ejecting waits for it.")
    }

    // MARK: The Finder location

    private var serial: String { device.serial ?? device.id }

    private var finderBusy: Bool { drive.finderBusy.contains(serial) }

    private var finderBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle("Finder location (sidebar)", isOn: finderBinding)
                .toggleStyle(.switch)
                .controlSize(.small)
                .disabled(finderBusy)
            finderState
        }
    }

    private var finderBinding: Binding<Bool> {
        Binding(
            get: { status.finderLocation },
            set: { on in Task { await drive.setFinderLocation(on, for: device) } })
    }

    @ViewBuilder
    private var finderState: some View {
        if finderBusy {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                caption(status.finderLocation ? "Removing…" : "Adding…")
            }
        } else if status.finderLocation {
            VStack(alignment: .leading, spacing: 6) {
                caption("Shown in Finder's sidebar. Files are fetched when you open them, and nothing is mounted.")
                Button("Open in Finder") { Task { await drive.openFinderLocation(of: device) } }.controlSize(.small)
            }
        } else if let message = status.finderError {
            finderProblem(message)
        } else {
            caption("Adds the device to Finder's sidebar under Locations, like a cloud folder: no drive is mounted, and files are fetched when you open them. It can be used with or without the drive above.")
        }
    }

    @ViewBuilder
    private func finderProblem(_ message: String) -> some View {
        if message == FinderLocationError.approvalMessage {
            VStack(alignment: .leading, spacing: 6) {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                caption("macOS asks you once: open System Settings, go to General, Login Items & Extensions, find File Providers under Extensions and turn Deckhand on. Then switch this on again. Deckhand must be started from the Applications folder.")
                Button("Open System Settings") { Self.openLoginItemsSettings() }.controlSize(.small)
            }
        } else {
            problem(message)
        }
    }

    /// Login Items & Extensions, where File Providers are allowed.
    private static func openLoginItemsSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension") else { return }
        NSWorkspace.shared.open(url)
    }

    // MARK: Pieces

    private func caption(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func problem(_ message: String) -> some View {
        Label(message, systemImage: "xmark.octagon.fill")
            .font(.system(size: 11))
            .foregroundStyle(.red)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// A small mark on a device's row while it is a drive or a Finder location: click it to open the drive.
struct DriveBadge: View {
    let device: Device
    @Environment(DriveController.self) private var drive

    var body: some View {
        if drive.isSupported(device) {
            let status = drive.status(for: device)
            badge(status)
        }
    }

    @ViewBuilder
    private func badge(_ status: DriveStatus) -> some View {
        switch status.drive {
        case .starting, .stopping:
            ProgressView().controlSize(.mini).help(status.drive == .starting ? "Starting the drive" : "Ejecting the drive")
        case .mounted(let url):
            Button { Task { await drive.openDrive(of: device) } } label: {
                Image(systemName: "externaldrive.fill").font(.system(size: 11)).foregroundStyle(.green)
            }
            .buttonStyle(.plain)
            .help("Mounted at \(url.path). Click to open it in Finder.")
        case .off, .failed:
            if status.finderLocation {
                Image(systemName: "sidebar.left").font(.system(size: 11)).foregroundStyle(.secondary)
                    .help("Shown in Finder's sidebar")
            }
        }
    }
}

/// The drive's items of a device's context menu (the sidebar's rows and the picture of the device): they follow the state of the drive.
struct DriveMenuItems: View {
    let device: Device
    /// The menu has its own separator above the items (the sidebar's does not, for a device that has nothing before them).
    var leadingDivider = true
    @Environment(DriveController.self) private var drive
    @Environment(HubRouter.self) private var router

    var body: some View {
        if drive.isSupported(device) {
            if leadingDivider { Divider() }
            driveItems(drive.status(for: device))
            Button("Show Drive Tool") { router.showTool(.drive, on: device.id) }
        }
    }

    @ViewBuilder
    private func driveItems(_ status: DriveStatus) -> some View {
        switch status.drive {
        case .off, .failed:
            Button("Mount as Drive") { Task { await drive.mount(device) } }
        case .starting:
            Button("Mounting the Drive…") {}.disabled(true)
        case .mounted:
            Button("Open Drive in Finder") { Task { await drive.openDrive(of: device) } }
            Button("Eject Drive") { Task { await drive.eject(device) } }
        case .stopping:
            Button("Ejecting the Drive…") {}.disabled(true)
        }
        if status.finderLocation {
            Button("Remove from Finder's Sidebar") { Task { await drive.setFinderLocation(false, for: device) } }
        } else {
            Button("Add to Finder's Sidebar") { Task { await drive.setFinderLocation(true, for: device) } }
        }
    }
}
