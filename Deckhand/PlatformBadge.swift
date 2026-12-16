import DeckhandCore
import SwiftUI

/// The logo of a device's platform (Apple's for iOS, the Android robot's head for Android), to tell the two apart at a glance
/// where devices of both stand side by side: a pane's header and the chips of the panels.
struct PlatformBadge: View {
    let device: Device
    var size: CGFloat = 13

    var body: some View {
        PlatformMark(platform: device.platform, size: size).help(Self.label(for: device))
    }

    static func label(for device: Device) -> String {
        switch (device.platform, device.isPhysical) {
        case (.ios, false): "iOS simulator"
        case (.ios, true): "iPhone or iPad"
        case (.android, false): "Android emulator"
        case (.android, true): "Android phone"
        }
    }
}

/// The logo of a platform alone, for what only one of the two has: a tile of the tools, a row of a panel.
struct PlatformMark: View {
    let platform: Platform
    var size: CGFloat = 13

    var body: some View {
        Group {
            switch platform {
            case .ios:
                Image(systemName: "apple.logo").font(.system(size: size)).foregroundStyle(.primary)
            case .android:
                ZStack {
                    AndroidMark(part: .head).fill(Color(red: 0.24, green: 0.86, blue: 0.52))
                    AndroidMark(part: .eyes).fill(Color.black).blendMode(.destinationOut)
                }
                .compositingGroup()
                .frame(width: size, height: size)
            }
        }
        .frame(width: size + 2, height: size + 2)
    }
}

/// The head of the Android robot: a dome and two antennae, and the two eyes that are cut out of it.
private struct AndroidMark: Shape {
    enum Part { case head, eyes }
    let part: Part

    func path(in rect: CGRect) -> Path {
        let side = min(rect.width, rect.height)
        let radius = side * 0.4
        let centerX = rect.midX
        let baseline = rect.minY + side * 0.82
        var path = Path()
        if part == .eyes {
            let eye = side * 0.11
            for direction: CGFloat in [-1, 1] {
                path.addEllipse(in: CGRect(x: centerX + direction * radius * 0.42 - eye / 2, y: baseline - radius * 0.5 - eye / 2,
                                           width: eye, height: eye))
            }
            return path
        }
        // the dome: a half circle on the baseline, drawn as a rounded rectangle with only its top corners round
        path.addPath(UnevenRoundedRectangle(topLeadingRadius: radius, topTrailingRadius: radius)
            .path(in: CGRect(x: centerX - radius, y: baseline - radius, width: radius * 2, height: radius)))
        for direction: CGFloat in [-1, 1] {
            var antenna = Path(roundedRect: CGRect(x: -side * 0.04, y: -side * 0.2, width: side * 0.08, height: side * 0.2),
                               cornerRadius: side * 0.04)
            antenna = antenna.applying(CGAffineTransform(rotationAngle: direction * .pi / 6))
            path.addPath(antenna.offsetBy(dx: centerX + direction * radius * 0.55, dy: baseline - radius * 0.75))
        }
        return path
    }
}
