import AppKit
import DeckhandCore
import SwiftUI

/// The icon of a library app, or a placeholder when the build has none Deckhand can draw.
private struct ApkIcon: View {
    let path: String?
    var size: CGFloat = 32

    var body: some View {
        Group {
            if let path, let image = NSImage(contentsOfFile: path) {
                Image(nsImage: image).resizable().interpolation(.high).scaledToFit()
            } else {
                Image(systemName: "shippingbox.fill").resizable().scaledToFit().padding(size * 0.2).foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: size * 0.22, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: size * 0.22, style: .continuous))
    }
}

/// What a library app is: the name, then the package and version.
private struct ApkTitle: View {
    let entry: ApkLibraryEntry
    var showsSize = false

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(entry.label).font(.system(size: 12, weight: .medium)).lineLimit(1)
            Text(detail).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
        }
    }

    private var detail: String {
        var parts: [String] = []
        if let version = entry.versionDescription { parts.append(version) }
        if showsSize { parts.append(ByteCountFormatter.string(fromByteCount: entry.size, countStyle: .file)) }
        parts.append(entry.kind.rawValue)
        if showsSize, let package = entry.packageName { parts.append(package) }
        return parts.joined(separator: " · ")
    }
}

private enum ApkLibraryPicker {
    @MainActor
    static func chooseFiles(_ completion: @escaping ([String]) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.message = "Choose the apps to keep in the library"
        NSApp.activate(ignoringOtherApps: true)
        panel.begin { response in
            guard response == .OK else { return }
            // a file panel has no type for an .apkm or an .xapk, so it lists everything and the library names what it refuses
            completion(panel.urls.map(\.path))
        }
    }
}

/// The library page of the Deckhand window: every app kept, with a place to drop new ones.
struct ApkLibraryView: View {
    @Environment(ApkLibraryViewModel.self) private var library
    @Environment(DeviceListViewModel.self) private var list
    @Environment(DeviceToolsViewModel.self) private var tools
    @State private var targeted = false
    @State private var removing: ApkLibraryEntry?

    private var runningAndroid: [Device] { list.androidDevices.filter { $0.state == .running } + list.physicalDevices.filter { $0.platform == .android && $0.state == .running } }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if library.entries.isEmpty {
                ContentUnavailableView("No apps in the library", systemImage: "shippingbox",
                                       description: Text("Drop .apk, .apks, .apkm or .xapk files here. They stay in the library, ready to install on any emulator."))
                    .frame(maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(library.entries) { entry in
                            row(entry)
                            Divider()
                        }
                    }
                    .padding(.horizontal, 14)
                }
                if library.hasUnreadBuilds {
                    Hint("Some builds are listed under their file name: names and versions come from aapt2, in the Android SDK's build-tools.")
                        .padding(10)
                }
            }
            if let message = library.message { messageBar(message) }
        }
        .overlay {
            if targeted {
                RoundedRectangle(cornerRadius: 6).strokeBorder(Color.accentColor, lineWidth: 3).padding(4).allowsHitTesting(false)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            let paths = urls.filter(\.isFileURL).map(\.path)
            guard !paths.isEmpty else { return false }
            Task { await library.add(paths: paths) }
            return true
        } isTargeted: { targeted = $0 }
        .confirmationDialog(removing.map { "Remove \($0.label) from the library?" } ?? "", isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing) { entry in
            Button("Remove", role: .destructive) { library.remove(entry) }
        } message: { _ in
            Text("The copy Deckhand keeps is deleted. Apps already installed on a device stay there.")
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text("APK Library").font(.system(size: 14, weight: .semibold))
                Text(library.entries.count == 1 ? "1 app" : "\(library.entries.count) apps")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Spacer()
            if library.adding > 0 { ProgressView().controlSize(.small) }
            Button("Add…") { ApkLibraryPicker.chooseFiles { paths in Task { await library.add(paths: paths) } } }
                .controlSize(.small)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func row(_ entry: ApkLibraryEntry) -> some View {
        HStack(spacing: 10) {
            ApkIcon(path: library.iconPath(of: entry), size: 40)
            ApkTitle(entry: entry, showsSize: true)
            Spacer(minLength: 4)
            Menu {
                if runningAndroid.isEmpty {
                    Text("No running Android device")
                } else {
                    ForEach(runningAndroid) { device in
                        Button(device.name) { Task { await tools.perform(.install(library.filePath(of: entry)), on: device) } }
                    }
                }
            } label: {
                Text("Install on")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
        .padding(.vertical, 8)
        .contextMenu {
            Button("Show in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: library.filePath(of: entry))])
            }
            Divider()
            Button("Remove from Library…", role: .destructive) { removing = entry }
        }
    }

    private func messageBar(_ message: DeviceToolsViewModel.Message) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: message.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .foregroundStyle(message.isError ? Color.red : Color.green)
            Text(message.text).font(.system(size: 11)).lineLimit(3).frame(maxWidth: .infinity, alignment: .leading)
            Button { library.dismissMessage() } label: { Image(systemName: "xmark") }.buttonStyle(.plain).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.quaternary)
    }
}

/// The library as a section of the tools column of an Android device: what is installed on it, and what is not.
struct ApkLibrarySection: View {
    let device: Device
    /// Whether the device can take an install now.
    let usable: Bool
    @Environment(ApkLibraryViewModel.self) private var library
    @Environment(DeviceToolsViewModel.self) private var tools
    @State private var targeted = false

    private var isWorking: Bool { tools.isWorking(on: device) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if library.entries.isEmpty {
                Hint("Drop .apk, .apks, .apkm or .xapk files here to keep them for later.")
            } else {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(library.entries) { entry in
                        ApkLibraryRow(device: device, entry: entry, usable: usable && !isWorking)
                        Divider()
                    }
                }
            }
            HStack {
                ToolButton(title: "Add…", systemImage: "plus") {
                    ApkLibraryPicker.chooseFiles { paths in Task { await library.add(paths: paths) } }
                }
                if library.adding > 0 { ProgressView().controlSize(.small) }
                Spacer()
                Button { Task { await library.loadInstalled(for: device) } } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.plain).foregroundStyle(.secondary).help("Check what is installed on the device")
            }
            if let message = library.message, message.isError { Text(message.text).font(.system(size: 11)).foregroundStyle(.red) }
        }
        .padding(4)
        .background {
            if targeted { RoundedRectangle(cornerRadius: 6).strokeBorder(Color.accentColor, lineWidth: 2) }
        }
        .dropDestination(for: URL.self) { urls, _ in
            let paths = urls.filter(\.isFileURL).map(\.path)
            guard !paths.isEmpty else { return false }
            Task { await library.add(paths: paths) }
            return true
        } isTargeted: { targeted = $0 }
        // asked when the device or its state changes, and again when something that may have changed it has finished
        .task(id: "\(device.id)-\(device.state)") { await library.loadInstalled(for: device) }
        .onChange(of: isWorking) { _, working in
            if !working { Task { await library.loadInstalled(for: device) } }
        }
    }
}

private struct ApkLibraryRow: View {
    let device: Device
    let entry: ApkLibraryEntry
    let usable: Bool
    @Environment(ApkLibraryViewModel.self) private var library
    @Environment(DeviceToolsViewModel.self) private var tools
    @State private var removing = false

    private var status: ApkInstallStatus { library.status(of: entry) }
    /// The same build is on the device: it is opened or removed, and a different one is updated or downgraded.
    private var isInstalled: Bool { status == .installed }

    var body: some View {
        HStack(spacing: 8) {
            ApkIcon(path: library.iconPath(of: entry))
            VStack(alignment: .leading, spacing: 1) {
                ApkTitle(entry: entry)
                statusLabel
            }
            Spacer(minLength: 4)
            if isInstalled, let package = entry.packageName {
                Button("Open") { Task { await tools.perform(.launch(app: package), on: device) } }
                    .controlSize(.small)
                    .disabled(!usable)
                Button { Task { await tools.perform(.uninstall(app: package), on: device) } } label: { Image(systemName: "trash") }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                    .help("Uninstall from the device")
                    .disabled(!usable)
            } else {
                Button(action: install) { Text(buttonTitle) }
                    .controlSize(.small)
                    .disabled(!usable)
            }
            Menu {
                if isInstalled {
                    Button("Reinstall", action: install).disabled(!usable)
                    Divider()
                }
                Button("Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: library.filePath(of: entry))])
                }
                Button("Remove from Library…", role: .destructive) { removing = true }
            } label: {
                Image(systemName: "ellipsis").foregroundStyle(.secondary)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .frame(width: 20)
        }
        .padding(.vertical, 5)
        .confirmationDialog("Remove \(entry.label) from the library?", isPresented: $removing) {
            Button("Remove", role: .destructive) { library.remove(entry) }
        } message: {
            Text("The copy Deckhand keeps is deleted. Apps already installed on a device stay there.")
        }
    }

    @ViewBuilder
    private var statusLabel: some View {
        switch status {
        case .installed:
            Label("Installed", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                .font(.system(size: 10)).labelStyle(.titleAndIcon)
        case .differentVersion(let code):
            Label("Installed: build \(code)", systemImage: "arrow.triangle.2.circlepath").foregroundStyle(.orange)
                .font(.system(size: 10)).labelStyle(.titleAndIcon)
        case .notInstalled:
            Text("Not installed").font(.system(size: 10)).foregroundStyle(.tertiary)
        case .unknown:
            EmptyView()
        }
    }

    private var buttonTitle: String {
        switch status {
        case .installed: "Reinstall"
        case .differentVersion(let code): code < (entry.versionCode ?? 0) ? "Update" : "Downgrade"
        case .notInstalled, .unknown: "Install"
        }
    }

    private func install() {
        Task { await tools.perform(.install(library.filePath(of: entry)), on: device) }
    }
}
