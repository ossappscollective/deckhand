import DeckhandCore
import SwiftUI

/// The cameras of an Android emulator: what each shows (the Mac's webcam, a picture, a video, the virtual scene), kept for the next
/// start of the emulator, which reads it then. A picture can hang in the virtual scene without a restart.
struct AndroidCameraView: View {
    let device: Device
    @Environment(DeviceListViewModel.self) private var list
    @State private var setup = AndroidCameraSetup()
    @State private var webcams: [AndroidWebcam] = []
    @State private var posterNote: String?
    @State private var posterFailed = false
    @State private var restarting = false

    private let store = AndroidCameraStore()

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            sourceRow("Back", $setup.back)
            sourceRow("Front", $setup.front)
            HStack {
                if device.state == .running {
                    ToolButton(title: "Restart to Apply", systemImage: "arrow.clockwise") { restart() }.disabled(restarting)
                    if restarting { ProgressView().controlSize(.small) }
                }
                Spacer(minLength: 0)
            }
            Hint(device.state == .running
                 ? "The emulator reads the cameras when it starts: Restart to Apply boots it again from scratch. Apps that use the camera have to be opened again."
                 : "The emulator reads the cameras when it starts, and Deckhand starts it with these.")
            if setup.back.kind == .virtualScene || setup.front.kind == .virtualScene || setup.isDefault {
                Divider()
                posters
            }
        }
        .onAppear {
            setup = store.setup(for: device.name)
            loadWebcams()
        }
        .onChange(of: setup) { _, new in store.save(new, for: device.name) }
    }

    // MARK: Sources

    private static let webcamTag = "webcam:"

    /// One menu for both cameras: what the emulator makes itself, each camera of this Mac by its name, the scene, and files.
    private func sourceRow(_ title: String, _ source: Binding<AndroidCameraSource>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title).font(.system(size: 11)).foregroundStyle(.secondary).frame(width: 40, alignment: .leading)
                Picker("", selection: Binding(get: { tag(of: source.wrappedValue) }, set: { choose($0, in: source) })) {
                    Text(AndroidCameraSource.Kind.asConfigured.title).tag(AndroidCameraSource.Kind.asConfigured.rawValue)
                    Text(AndroidCameraSource.Kind.emulated.title).tag(AndroidCameraSource.Kind.emulated.rawValue)
                    Divider()
                    ForEach(webcams) { Text($0.name).tag(Self.webcamTag + $0.name) }
                    // a camera that was chosen and is not connected now
                    if case let name? = source.wrappedValue.webcamName, !webcams.contains(where: { $0.name == name }) {
                        Text("\(name) (not connected)").tag(Self.webcamTag + name)
                    }
                    if webcams.isEmpty && source.wrappedValue.kind != .webcam { Text("No camera of this Mac found").tag("none").disabled(true) }
                    Divider()
                    ForEach([AndroidCameraSource.Kind.virtualScene, .image, .video, .panorama], id: \.self) {
                        Text($0.title).tag($0.rawValue)
                    }
                }
                .labelsHidden().controlSize(.small)
            }
            if source.wrappedValue.kind.needsFile {
                HStack {
                    ToolButton(title: "Choose File…", systemImage: "doc") { chooseFile(for: source) }
                    Text(source.wrappedValue.value.map { ($0 as NSString).lastPathComponent } ?? "Nothing chosen yet")
                        .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                .padding(.leading, 44)
            }
        }
    }

    private func tag(of source: AndroidCameraSource) -> String {
        guard source.kind == .webcam else { return source.kind.rawValue }
        // a camera is kept by its name; one kept by the label of an older choice is found by it
        let name = AndroidWebcam.named(source.value, in: webcams)?.name ?? source.value ?? webcams.first?.name ?? ""
        return Self.webcamTag + name
    }

    private func choose(_ tag: String, in source: Binding<AndroidCameraSource>) {
        if tag.hasPrefix(Self.webcamTag) {
            source.wrappedValue = AndroidCameraSource(.webcam, value: String(tag.dropFirst(Self.webcamTag.count)))
            return
        }
        guard let kind = AndroidCameraSource.Kind(rawValue: tag) else { return }
        var next = AndroidCameraSource(kind)
        // the file of an image is not the file of a video
        if kind.needsFile, kind == source.wrappedValue.kind { next.value = source.wrappedValue.value }
        source.wrappedValue = next
        if kind.needsFile, next.value == nil { chooseFile(for: source) }
    }

    private func chooseFile(for source: Binding<AndroidCameraSource>) {
        let kind = source.wrappedValue.kind
        FilePicker.chooseFile(extensions: kind == .video ? ["mp4", "mov", "m4v", "webm", "mkv"] : ["png", "jpg", "jpeg", "heic"]) { path in
            source.wrappedValue.value = path
        }
    }

    private func loadWebcams() {
        guard let sdk = Preferences.locateSDK() else { return }
        Task { webcams = await EmulatorService(runner: ProcessShellRunner(), sdk: sdk).webcams() }
    }

    private func restart() {
        restarting = true
        Task {
            await list.perform(.coldBoot, on: device)
            restarting = false
        }
    }

    // MARK: Posters of the virtual scene

    private var posters: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Virtual scene").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
            ForEach(VirtualSceneSurface.allCases, id: \.self) { surface in
                HStack {
                    Text(surface == .wall ? "Wall" : "Table").font(.system(size: 11)).foregroundStyle(.secondary).frame(width: 40, alignment: .leading)
                    ToolButton(title: "Choose Image…", systemImage: "photo") {
                        FilePicker.chooseFile(extensions: ["png", "jpg", "jpeg", "heic"]) { hang(surface, $0) }
                    }
                    ToolButton(title: "Reset") { hang(surface, nil) }
                }
            }
            .disabled(device.state != .running)
            if let posterNote {
                Text(posterNote).font(.system(size: 11)).foregroundStyle(posterFailed ? Color.red : Color.green)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Hint("A picture on the wall or the table, which the camera sees when it is the virtual scene. It needs no restart.")
            }
        }
    }

    private func hang(_ surface: VirtualSceneSurface, _ path: String?) {
        guard let sdk = Preferences.locateSDK() else { return }
        Task {
            do {
                try await EmulatorTools(runner: ProcessShellRunner(), sdk: sdk).setVirtualSceneImage(device, surface: surface, path: path)
                posterFailed = false
                posterNote = path.map { "\(($0 as NSString).lastPathComponent) is on the \(surface.rawValue)." } ?? "The \(surface.rawValue) has its own picture again."
            } catch {
                posterFailed = true
                posterNote = ErrorMessage.friendly(error) + " The camera has to be the virtual scene, and the emulator started with it."
            }
        }
    }
}
