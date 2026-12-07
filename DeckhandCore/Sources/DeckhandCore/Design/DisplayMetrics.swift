import Foundation

/// How big a screen is in the units a designer draws in: pixels, and the points (iOS) or density-independent pixels (Android) that
/// are a pixel divided by the scale.
public struct DisplayMetrics: Equatable, Sendable {
    public var size: ScreenSize
    /// Pixels in a point: 3 for an iPhone Pro, 2.625 for a phone of 420 dpi.
    public var scale: Double
    public var unit: String

    public init(size: ScreenSize, scale: Double, unit: String) {
        self.size = size
        self.scale = scale > 0 ? scale : 1
        self.unit = unit
    }

    /// Pixels as points, to a tenth: a design is drawn in whole and half points.
    public func points(fromPixels pixels: Double) -> Double { (pixels / scale * 10).rounded() / 10 }

    public func pixels(fromPoints points: Double) -> Double { points * scale }

    /// `48 px · 16 dp`, or `48 px` where the scale is 1 and there is nothing to add.
    public func describe(pixels: Int) -> String {
        guard scale != 1 else { return "\(pixels) px" }
        return "\(pixels) px · \(Self.trimmed(points(fromPixels: Double(pixels)))) \(unit)"
    }

    /// `2.625`, `3`.
    public var scaleText: String { String(format: "%g", scale) }

    public static func trimmed(_ value: Double) -> String {
        value == value.rounded() ? String(Int(value)) : String(format: "%.1f", value)
    }

    /// `Physical density: 420` and `Override density: 480` of `wm density`: the one in use is the override.
    public static func parseDensity(_ output: String) -> Int? {
        var found: Int?
        for line in output.split(separator: "\n") {
            guard let match = line.firstMatch(of: /(Physical|Override) density:\s*(\d+)/), let value = Int(match.2) else { continue }
            if found == nil || match.1 == "Override" { found = value }
        }
        return found
    }
}

/// The rectangles two elements are, and the distances between them that a designer wants marked: the gap of one to the other when
/// they are apart, the margins of one inside the other.
public enum Redline {
    public struct Segment: Equatable, Sendable {
        public var fromX: Double
        public var fromY: Double
        public var toX: Double
        public var toY: Double
        /// Pixels.
        public var length: Double
        public var isHorizontal: Bool
    }

    public static func between(_ first: Rect, _ second: Rect) -> [Segment] {
        var segments: [Segment] = []
        // across: the gap when the two are side by side, and the margins when one is inside the other
        func across(_ a: Rect, _ b: Rect, horizontal: Bool) {
            let (aMin, aMax) = horizontal ? (a.x, a.x + a.width) : (a.y, a.y + a.height)
            let (bMin, bMax) = horizontal ? (b.x, b.x + b.width) : (b.y, b.y + b.height)
            // the line is drawn where the two overlap along the other axis, and in the middle of the first when they do not
            let (oMin, oMax) = horizontal ? (max(a.y, b.y), min(a.y + a.height, b.y + b.height))
                                          : (max(a.x, b.x), min(a.x + a.width, b.x + b.width))
            let other = oMin < oMax ? (oMin + oMax) / 2 : (horizontal ? a.y + a.height / 2 : a.x + a.width / 2)
            func add(_ from: Double, _ to: Double) {
                guard to - from > 0 else { return }
                segments.append(horizontal ? Segment(fromX: from, fromY: other, toX: to, toY: other, length: to - from, isHorizontal: true)
                                           : Segment(fromX: other, fromY: from, toX: other, toY: to, length: to - from, isHorizontal: false))
            }
            if aMax <= bMin {
                add(aMax, bMin)
            } else if bMax <= aMin {
                add(bMax, aMin)
            } else if bMin >= aMin, bMax <= aMax {
                add(aMin, bMin)
                add(bMax, aMax)
            } else if aMin >= bMin, aMax <= bMax {
                add(bMin, aMin)
                add(aMax, bMax)
            }
        }
        across(first, second, horizontal: true)
        across(first, second, horizontal: false)
        return segments
    }

    /// A rectangle in pixels.
    public struct Rect: Equatable, Sendable {
        public var x: Double
        public var y: Double
        public var width: Double
        public var height: Double

        public init(x: Double, y: Double, width: Double, height: Double) {
            self.x = x
            self.y = y
            self.width = width
            self.height = height
        }
    }
}
