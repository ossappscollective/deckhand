import AppKit
import DeckhandCore
import SwiftUI

/// Over the picture of a simulator when one of its apps looks for the camera and none is running: the app finds none
/// and the person is left wondering why, so offer the camera at that moment, and relaunch the app so it sees it.
struct CameraRequestBanner: View {
    let device: Device
    let prompt: CameraPrompt
    @Environment(VirtualCameraViewModel.self) private var camera
    @Environment(DeviceToolsViewModel.self) private var tools

    private var source: CameraSource? { camera.suggestedSource() }

    private var sourceName: String {
        switch source {
        case .webcam: "your webcam"
        case .image: "the image"
        case .video: "the video"
        case nil: "a camera"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch prompt.kind {
            case .start: startOffer
            case .relaunch: relaunchOffer
            }
        }
        .padding(12)
        .frame(maxWidth: 330, alignment: .leading)
        // always on the dark card: it stands over a picture, and a light one under grey text did not read
        .background(Color(white: 0.13), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.white.opacity(0.14), lineWidth: 1))
        .environment(\.colorScheme, .dark)
        .shadow(color: .black.opacity(0.4), radius: 12, y: 4)
        .transition(.move(edge: .top).combined(with: .opacity))
    }

    @ViewBuilder
    private var startOffer: some View {
        Label("\(prompt.request.appName) is looking for a camera", systemImage: "video.fill")
            .font(.system(size: 12, weight: .semibold)).lineLimit(1)
        if source == nil {
            detail("There is no camera on this Mac. Choose an image or a video in the Camera section instead.")
        } else {
            detail("A simulator has none. Show it \(sourceName)?")
        }
        HStack(spacing: 8) {
            if let source {
                Button("Start Camera") { start(source) }
                    .buttonStyle(.borderedProminent)
            }
            Button("Not Now") { camera.dismissPrompt() }
            Spacer(minLength: 0)
            Button("Don't Ask Again") { camera.dismissPrompt(declineApp: true) }
                .buttonStyle(.plain).foregroundStyle(.white.opacity(0.6)).font(.system(size: 11))
                .help("Until Deckhand quits")
        }
        .controlSize(.small)
    }

    @ViewBuilder
    private var relaunchOffer: some View {
        Label("\(prompt.request.appName) has not seen the camera", systemImage: "video.fill")
            .font(.system(size: 12, weight: .semibold)).lineLimit(1)
        if prompt.request.bundleId == nil {
            detail("An app only gets the camera when it starts. Close \(prompt.request.appName) and open it again.")
        } else {
            detail("An app only gets the camera when it starts. Restart \(prompt.request.appName) now?")
        }
        HStack(spacing: 8) {
            if prompt.request.bundleId != nil {
                Button("Restart \(prompt.request.appName)") { relaunch() }
                    .buttonStyle(.borderedProminent)
            }
            Button(prompt.request.bundleId == nil ? "OK" : "Not Now") { camera.dismissPrompt() }
        }
        .controlSize(.small)
    }

    private func detail(_ text: String) -> some View {
        Text(text).font(.system(size: 11)).foregroundStyle(.white.opacity(0.78)).fixedSize(horizontal: false, vertical: true)
    }

    /// The camera starts, and a second banner offers to restart the app, since only an app that starts after the camera
    /// sees it.
    private func start(_ source: CameraSource) {
        let (camera, device) = (camera, device)
        Task { @MainActor in await camera.start(on: device, source: source) }
    }

    private func relaunch() {
        let (camera, tools, device, app) = (camera, tools, device, prompt.request.bundleId)
        camera.dismissPrompt()
        guard let app else { return }
        Task { @MainActor in await tools.perform(.relaunch(app: app), on: device) }
    }
}

/// The Mac's camera is switched off for Deckhand, and a simulator cannot be given one without it. The system asks
/// only once; after that, System Settings is the only place that changes it, so take the person there.
struct CameraAccessAlert: ViewModifier {
    @Environment(VirtualCameraViewModel.self) private var camera

    func body(content: Content) -> some View {
        content.onChange(of: camera.needsMacCameraAccess) { _, needs in
            guard needs else { return }
            camera.acknowledgeMacCameraAccess()
            present()
        }
    }

    @MainActor
    private func present() {
        let alert = NSAlert()
        alert.messageText = "Allow Deckhand to use the camera"
        alert.informativeText = "macOS has the camera switched off for Deckhand, so it cannot send your webcam to the simulator. "
            + "Turn it on in System Settings → Privacy & Security → Camera, then start the camera again."
        alert.addButton(withTitle: "Open System Settings")
        alert.addButton(withTitle: "Not Now")
        if alert.runModal() == .alertFirstButtonReturn, let url = URL(string: CameraAccess.settingsURL) {
            NSWorkspace.shared.open(url)
        }
    }
}
