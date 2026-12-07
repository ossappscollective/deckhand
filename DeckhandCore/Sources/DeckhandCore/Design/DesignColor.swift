import Foundation

/// A colour read off a screen, with what a designer asks of it: its hex, its HSL, and whether text of it can be read on another.
public struct DesignColor: Equatable, Hashable, Sendable {
    public var red: UInt8
    public var green: UInt8
    public var blue: UInt8
    public var alpha: UInt8

    public init(red: UInt8, green: UInt8, blue: UInt8, alpha: UInt8 = 255) {
        self.red = red
        self.green = green
        self.blue = blue
        self.alpha = alpha
    }

    /// `#RRGGBB`, `RRGGBB`, `#RGB`, or `#RRGGBBAA`.
    public init?(hex: String) {
        var text = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("#") { text.removeFirst() }
        if text.count == 3 { text = text.map { "\($0)\($0)" }.joined() }
        guard text.count == 6 || text.count == 8, let value = UInt64(text, radix: 16) else { return nil }
        if text.count == 6 {
            self.init(red: UInt8(value >> 16 & 0xFF), green: UInt8(value >> 8 & 0xFF), blue: UInt8(value & 0xFF))
        } else {
            self.init(red: UInt8(value >> 24 & 0xFF), green: UInt8(value >> 16 & 0xFF), blue: UInt8(value >> 8 & 0xFF),
                      alpha: UInt8(value & 0xFF))
        }
    }

    public var hex: String {
        let base = String(format: "#%02X%02X%02X", red, green, blue)
        return alpha == 255 ? base : base + String(format: "%02X", alpha)
    }

    public var rgb: String { "rgb(\(red), \(green), \(blue))" }

    /// `hsl(210, 50%, 40%)`
    public var hsl: String {
        let (h, s, l) = hslValues
        return "hsl(\(Int(h.rounded())), \(Int((s * 100).rounded()))%, \(Int((l * 100).rounded()))%)"
    }

    var hslValues: (hue: Double, saturation: Double, lightness: Double) {
        let r = Double(red) / 255, g = Double(green) / 255, b = Double(blue) / 255
        let high = max(r, g, b), low = min(r, g, b)
        let lightness = (high + low) / 2
        guard high != low else { return (0, 0, lightness) }
        let delta = high - low
        let saturation = lightness > 0.5 ? delta / (2 - high - low) : delta / (high + low)
        var hue: Double
        switch high {
        case r: hue = (g - b) / delta + (g < b ? 6 : 0)
        case g: hue = (b - r) / delta + 2
        default: hue = (r - g) / delta + 4
        }
        hue *= 60
        return (hue, saturation, lightness)
    }

    /// The brightness the eye sees, 0 (black) to 1 (white), as WCAG defines it.
    public var luminance: Double {
        func channel(_ value: UInt8) -> Double {
            let c = Double(value) / 255
            return c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channel(red) + 0.7152 * channel(green) + 0.0722 * channel(blue)
    }

    /// The contrast of two colours, 1 (the same) to 21 (black on white).
    public static func contrast(_ first: DesignColor, _ second: DesignColor) -> Double {
        let (high, low) = (max(first.luminance, second.luminance), min(first.luminance, second.luminance))
        return (high + 0.05) / (low + 0.05)
    }

    /// What WCAG says of text in two colours.
    public enum Grade: String, Sendable {
        case aaa = "AAA", aa = "AA", aaLarge = "AA, large text only", fail = "Fails"
    }

    public static func grade(forContrast ratio: Double) -> Grade {
        if ratio >= 7 { return .aaa }
        if ratio >= 4.5 { return .aa }
        if ratio >= 3 { return .aaLarge }
        return .fail
    }
}
