import Foundation

/// An accessibility setting a person can switch on, that an app has to be checked against.
public enum AccessibilityOption: String, CaseIterable, Identifiable, Sendable {
    case reduceMotion = "reduce_motion"
    case reduceTransparency = "reduce_transparency"
    case increaseContrast = "increase_contrast"
    case differentiateWithoutColor = "differentiate_without_color"
    case buttonShapes = "button_shapes"
    case invertColors = "invert_colors"
    case grayscale
    case boldText = "bold_text"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .reduceMotion: "Reduce motion"
        case .reduceTransparency: "Reduce transparency"
        case .increaseContrast: "Increase contrast"
        case .differentiateWithoutColor: "Differentiate without color"
        case .buttonShapes: "Button shapes"
        case .invertColors: "Invert colors"
        case .grayscale: "Grayscale"
        case .boldText: "Bold text"
        }
    }

    /// What it does to an app, for the person testing one.
    public func detail(on platform: Platform) -> String {
        switch (self, platform) {
        case (.reduceMotion, .ios): "UIAccessibility.isReduceMotionEnabled"
        case (.reduceMotion, .android): "Turns the animation scales to 0"
        case (.reduceTransparency, _): "UIAccessibility.isReduceTransparencyEnabled"
        case (.increaseContrast, .ios): "Darker system colors"
        case (.increaseContrast, .android): "High contrast text"
        case (.differentiateWithoutColor, _): "UIAccessibility.shouldDifferentiateWithoutColor"
        case (.buttonShapes, _): "UIAccessibility.buttonShapesEnabled"
        case (.invertColors, .ios): "Smart Invert"
        case (.invertColors, .android): "Color inversion"
        case (.grayscale, _): "Color correction: grayscale"
        case (.boldText, _): "A heavier text weight"
        }
    }

    /// What a platform has: a simulator takes those whose preference it reads, a phone on a cable none (a simulator's
    /// preferences are a file on this Mac, a phone's are its own).
    public func isSupported(on platform: Platform) -> Bool {
        switch platform {
        case .ios: [.reduceMotion, .reduceTransparency, .increaseContrast, .differentiateWithoutColor, .buttonShapes, .invertColors].contains(self)
        case .android: [.reduceMotion, .increaseContrast, .invertColors, .grayscale, .boldText].contains(self)
        }
    }

    public func isSupported(for device: Device) -> Bool {
        if device.platform == .ios && device.isPhysical { return false }
        return isSupported(on: device.platform)
    }

    /// The boolean preference of `com.apple.Accessibility` in a simulator that holds it (increase contrast has `simctl ui`).
    var simulatorKey: String? {
        switch self {
        case .reduceMotion: "ReduceMotionEnabled"
        case .reduceTransparency: "EnhancedBackgroundContrastEnabled"
        case .differentiateWithoutColor: "DifferentiateWithoutColor"
        case .buttonShapes: "ButtonShapesEnabled"
        case .invertColors: "InvertColorsEnabled"
        case .increaseContrast, .grayscale, .boldText: nil
        }
    }

    /// The options of a platform, in the order they are shown.
    public static func options(for platform: Platform) -> [AccessibilityOption] {
        allCases.filter { $0.isSupported(on: platform) }
    }
}

/// Reading what is switched on from what the tools print.
enum AccessibilityState {
    /// The options a simulator has on, from `defaults read com.apple.Accessibility` (`Key = 1;` lines).
    static func simulator(defaults: String, increasedContrast: Bool) -> Set<AccessibilityOption> {
        var on = Set<AccessibilityOption>()
        let values = keyValues(defaults, separator: " = ", terminator: ";")
        for option in AccessibilityOption.allCases {
            if let key = option.simulatorKey, values[key] == "1" { on.insert(option) }
        }
        if increasedContrast { on.insert(.increaseContrast) }
        return on
    }

    /// The options an Android device has on, from `settings list secure` and `settings list global` (`key=value` lines).
    static func android(secure: String, global: String) -> Set<AccessibilityOption> {
        let secure = keyValues(secure, separator: "=", terminator: ""), global = keyValues(global, separator: "=", terminator: "")
        var on = Set<AccessibilityOption>()
        if let scale = global["animator_duration_scale"].flatMap(Double.init), scale == 0 { on.insert(.reduceMotion) }
        if secure["high_text_contrast_enabled"] == "1" { on.insert(.increaseContrast) }
        if secure["accessibility_display_inversion_enabled"] == "1" { on.insert(.invertColors) }
        // grayscale is the color correction mode 0 (monochromacy)
        if secure["accessibility_display_daltonizer_enabled"] == "1", secure["accessibility_display_daltonizer"] == "0" { on.insert(.grayscale) }
        if let weight = secure["font_weight_adjustment"].flatMap(Int.init), weight > 0 { on.insert(.boldText) }
        return on
    }

    private static func keyValues(_ text: String, separator: String, terminator: String) -> [String: String] {
        var values: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            guard let range = line.range(of: separator) else { continue }
            let key = line[..<range.lowerBound].trimmingCharacters(in: .whitespaces)
            var value = line[range.upperBound...].trimmingCharacters(in: .whitespaces)
            if !terminator.isEmpty, value.hasSuffix(terminator) { value.removeLast(terminator.count) }
            values[key] = value
        }
        return values
    }
}
