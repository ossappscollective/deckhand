import CoreGraphics
import Foundation

/// Two fingers on the picture of a screen, as shares of it: (0, 0) is the top left, (1, 1) the bottom right.
public struct TouchPair: Equatable, Sendable {
    public var first: CGPoint
    public var second: CGPoint

    public init(first: CGPoint, second: CGPoint) {
        self.first = first
        self.second = second
    }

    public var centre: CGPoint { CGPoint(x: (first.x + second.x) / 2, y: (first.y + second.y) / 2) }

    /// The distance between the fingers on a screen of this size, in its own unit.
    public func spread(in size: CGSize) -> Double {
        hypot((second.x - first.x) * size.width, (second.y - first.y) * size.height)
    }

    /// The angle of the line from the first finger to the second, in radians, with y down as on a screen.
    public func angle(in size: CGSize) -> Double {
        atan2((second.y - first.y) * size.height, (second.x - first.x) * size.width)
    }

    /// What a gesture that began as `start` and is now this pair does to the content: how much it is scaled, and turned in
    /// degrees (clockwise on the screen, in -180...180).
    public func change(from start: TouchPair, in size: CGSize) -> (scale: Double, rotation: Double) {
        let before = start.spread(in: size)
        let scale = before > 0 ? spread(in: size) / before : 1
        var turn = (angle(in: size) - start.angle(in: size)) * 180 / .pi
        while turn > 180 { turn -= 360 }
        while turn < -180 { turn += 360 }
        return (scale, turn)
    }
}

/// The two-finger gestures a mouse makes with a modifier held, the way the Android Emulator does: ⌘ puts the second finger
/// opposite the first through the centre of the screen (drag to pinch, or go round the centre to rotate), and ⌘⇧ puts
/// two fingers side by side on the pointer (drag to scroll or pan with two fingers).
public enum MultiTouchMode: Equatable, Sendable {
    case pinch
    case pan

    /// How far apart the fingers of a pan are, as a share of the width of the screen.
    public static let panGap = 0.14
    /// The least the fingers of a pinch are apart (as a share of the screen) when the pointer is at the centre: two fingers on one
    /// point is no gesture to an app.
    public static let minimumSpread = 0.05

    public init?(command: Bool, shift: Bool) {
        guard command else { return nil }
        self = shift ? .pan : .pinch
    }

    /// Where the two fingers are when the pointer is at `pointer`, a share of the picture; a pointer outside it is held at its edge.
    public func pair(at pointer: CGPoint) -> TouchPair {
        let x = min(max(pointer.x, 0), 1), y = min(max(pointer.y, 0), 1)
        switch self {
        case .pinch:
            var dx = x - 0.5, dy = y - 0.5
            let distance = hypot(dx, dy)
            if distance < Self.minimumSpread / 2 {
                // at the centre the line has no direction: it keeps the last one, and with none it lies flat
                (dx, dy) = distance > 0 ? (dx / distance, dy / distance) : (1, 0)
                let half = Self.minimumSpread / 2
                return TouchPair(first: CGPoint(x: 0.5 + dx * half, y: 0.5 + dy * half),
                                 second: CGPoint(x: 0.5 - dx * half, y: 0.5 - dy * half))
            }
            return TouchPair(first: CGPoint(x: x, y: y), second: CGPoint(x: 1 - x, y: 1 - y))
        case .pan:
            let half = Self.panGap / 2
            // near a side the pair slides over rather than leaving the screen
            let middle = min(max(x, half), 1 - half)
            return TouchPair(first: CGPoint(x: middle - half, y: y), second: CGPoint(x: middle + half, y: y))
        }
    }
}
