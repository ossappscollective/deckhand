import CoreGraphics
import Foundation

/// A pinch and rotate made on the trackpad over the picture of a screen, as two fingers of the device: the pair sits on the
/// pointer, closes or opens with the pinch and turns with the rotation. Positions are shares of the picture, (0, 0) at the top left.
public struct TrackpadPinch: Equatable, Sendable {
    /// How far each finger starts from the pointer, as a share of the shorter side of the screen.
    public static let startRadius = 0.15
    /// The least a finger is from the centre, as a share of the shorter side: two fingers on one point is no gesture to an app.
    public static let minimumRadius = 0.02

    public private(set) var centre: CGPoint
    /// Of the shorter side of the screen, which makes a distance the same on both axes.
    private var radius = startRadius
    /// Of the line from the centre to the first finger, in radians, with y down as on a screen.
    private var angle = 0.0
    private let size: CGSize

    /// A pinch that begins with the pointer at `pointer` over a screen of this size (its own unit).
    public init(at pointer: CGPoint, in size: CGSize) {
        self.size = size
        let side = max(min(size.width, size.height), 1)
        let marginX = Self.startRadius * side / max(size.width, 1), marginY = Self.startRadius * side / max(size.height, 1)
        // the centre keeps off the edges, so the fingers start inside the screen
        centre = CGPoint(x: min(max(pointer.x, marginX), 1 - marginX), y: min(max(pointer.y, marginY), 1 - marginY))
    }

    public var pair: TouchPair {
        let side = max(min(size.width, size.height), 1)
        let dx = cos(angle) * radius * side / max(size.width, 1), dy = sin(angle) * radius * side / max(size.height, 1)
        return TouchPair(first: CGPoint(x: centre.x + dx, y: centre.y + dy), second: CGPoint(x: centre.x - dx, y: centre.y - dy))
    }

    /// `delta` is what `NSEvent.magnification` says: the change of the scale since the last event (0.1 is 10 % bigger).
    public mutating func magnify(by delta: Double) {
        radius *= max(1 + delta, 0.01)
        fit()
    }

    /// `degrees` is what `NSEvent.rotation` says: counterclockwise on the screen, since the last event.
    public mutating func rotate(byDegrees degrees: Double) {
        angle -= degrees * .pi / 180
        fit()
    }

    /// Keeps the radius between the least and what leaves both fingers on the screen.
    private mutating func fit() {
        let side = max(min(size.width, size.height), 1)
        var room = Double.infinity
        let reachX = min(centre.x, 1 - centre.x) * size.width / side, reachY = min(centre.y, 1 - centre.y) * size.height / side
        if abs(cos(angle)) > 1e-9 { room = min(room, reachX / abs(cos(angle))) }
        if abs(sin(angle)) > 1e-9 { room = min(room, reachY / abs(sin(angle))) }
        radius = max(min(radius, room), Self.minimumRadius)
    }
}

/// A scroll on the trackpad over the picture: the finger (or, in a pan, the two) that starts on the pointer and follows what the
/// trackpad scrolls by, held inside the picture.
public struct TrackpadScroll: Equatable, Sendable {
    /// A share of the picture.
    public private(set) var point: CGPoint

    public init(at pointer: CGPoint) {
        point = CGPoint(x: min(max(pointer.x, 0), 1), y: min(max(pointer.y, 0), 1))
    }

    /// `x` and `y` are how far the content moves on the screen (`NSEvent.scrollingDeltaX` and `scrollingDeltaY`, which already
    /// follow the person's setting for natural scrolling), in points of a picture shown at `size`; a finger drags the content
    /// the same way.
    public mutating func scroll(byX x: Double, y: Double, in size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        point = CGPoint(x: min(max(point.x + x / size.width, 0), 1), y: min(max(point.y + y / size.height, 0), 1))
    }
}
