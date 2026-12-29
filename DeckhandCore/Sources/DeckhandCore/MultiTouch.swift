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

/// A two-finger gesture an assistant asks for, in the pixels of the screen: the fingers are `distance` apart on a line at `angle`
/// (degrees, 0 is flat and positive turns clockwise on the screen), around a centre that goes from one point to another. A pinch
/// changes the distance, a rotation the angle, and a two-finger swipe moves the centre.
public struct TwoFingerGesture: Equatable, Sendable {
    public var centre: (from: CGPoint, to: CGPoint)
    public var distance: (from: Double, to: Double)
    public var angle: Double
    public var rotation: Double

    public init(centre: (from: CGPoint, to: CGPoint), distance: (from: Double, to: Double), angle: Double = 0, rotation: Double = 0) {
        self.centre = centre
        self.distance = distance
        self.angle = angle
        self.rotation = rotation
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.centre == rhs.centre && lhs.distance == rhs.distance && lhs.angle == rhs.angle && lhs.rotation == rhs.rotation
    }

    /// The least the fingers may be apart, in pixels: two fingers on one point are no gesture to an app.
    public static let minimumDistance = 20.0

    /// Where the fingers are `progress` of the way (0...1): the distance and the angle change evenly, so a rotation goes round
    /// the centre instead of cutting through it.
    public func pair(at progress: Double) -> TouchPair {
        let at = min(max(progress, 0), 1)
        let centre = CGPoint(x: self.centre.from.x + (self.centre.to.x - self.centre.from.x) * at,
                             y: self.centre.from.y + (self.centre.to.y - self.centre.from.y) * at)
        let half = (distance.from + (distance.to - distance.from) * at) / 2
        let turn = (angle + rotation * at) * .pi / 180
        let (dx, dy) = (cos(turn) * half, sin(turn) * half)
        return TouchPair(first: CGPoint(x: centre.x - dx, y: centre.y - dy), second: CGPoint(x: centre.x + dx, y: centre.y + dy))
    }

    public var start: TouchPair { pair(at: 0) }
    public var end: TouchPair { pair(at: 1) }
}
