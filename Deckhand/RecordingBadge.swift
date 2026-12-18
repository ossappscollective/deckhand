import DeckhandCore
import SwiftUI

/// Over the picture of a device that is being recorded: a red dot, how long it has been, and a button that stops it. The recording
/// is of the device's own screen, so none of this is in the video.
struct RecordingBadge: View {
    let device: Device
    let start: Date
    @Environment(DeviceToolsViewModel.self) private var tools
    /// Where the badge has been dragged to, from its corner. It stays inside the picture.
    @State private var offset = CGSize.zero
    @State private var dragStart: CGSize?
    @State private var area = CGSize.zero
    @State private var size = CGSize.zero

    private static let margin: CGFloat = 10

    /// The whole picture is the badge's place: it sits in the top right corner and can be dragged out of the way of what is under it.
    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.clear.allowsHitTesting(false)
            badge
                .onGeometryChange(for: CGSize.self, of: { $0.size }) { size = $0 }
                .offset(clamped(offset))
                .highPriorityGesture(drag)
        }
        .padding(Self.margin)
        .onGeometryChange(for: CGSize.self, of: { $0.size }) { area = $0 }
    }

    private var drag: some Gesture {
        DragGesture(minimumDistance: 4)
            .onChanged { value in
                let start = dragStart ?? clamped(offset)
                dragStart = start
                offset = clamped(CGSize(width: start.width + value.translation.width, height: start.height + value.translation.height))
            }
            .onEnded { _ in dragStart = nil }
    }

    /// Keeps the badge inside the picture: from the top right corner it can go left and down.
    private func clamped(_ offset: CGSize) -> CGSize {
        let room = CGSize(width: max(0, area.width - 2 * Self.margin - size.width),
                          height: max(0, area.height - 2 * Self.margin - size.height))
        return CGSize(width: min(0, max(-room.width, offset.width)), height: min(room.height, max(0, offset.height)))
    }

    private var badge: some View {
        HStack(spacing: 8) {
            Circle().fill(.red).frame(width: 8, height: 8)
            TimelineView(.periodic(from: start, by: 1)) { context in
                Text(Self.clock(context.date.timeIntervalSince(start)))
                    .font(.system(size: 12, weight: .semibold).monospacedDigit())
            }
            if tools.isWorking(on: device) {
                ProgressView().controlSize(.small)
            } else {
                Button {
                    Task { await tools.perform(.stopRecording, on: device) }
                } label: {
                    Label("Stop", systemImage: "stop.fill").font(.system(size: 11, weight: .semibold))
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .tint(.red)
                .help("Stop recording \(device.name)")
            }
        }
        .padding(.vertical, 5).padding(.leading, 10).padding(.trailing, 6)
        // always on the dark card, as the other banners over the picture: it stands over any frame
        .background(Color(white: 0.13), in: Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.14), lineWidth: 1))
        .environment(\.colorScheme, .dark)
        .shadow(color: .black.opacity(0.4), radius: 8, y: 2)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Recording \(device.name)")
    }

    /// `0:07`, `12:34`, `1:02:03`.
    static func clock(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        let (hours, minutes, rest) = (total / 3600, total % 3600 / 60, total % 60)
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, rest) : String(format: "%d:%02d", minutes, rest)
    }
}
