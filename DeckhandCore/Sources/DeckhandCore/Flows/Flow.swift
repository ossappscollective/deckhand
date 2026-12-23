import Foundation

/// Where a step touches: a point of the screen, and the element that was there when the element could be told.
/// Points are fractions of the screen (0…1, from the top left), so a flow recorded on one phone plays on another.
public struct FlowTarget: Codable, Equatable, Sendable {
    public var x: Double
    public var y: Double
    /// The text on the element, or its accessibility label.
    public var text: String?
    /// The Android resource id or the iOS accessibility identifier.
    public var id: String?

    public init(x: Double, y: Double, text: String? = nil, id: String? = nil) {
        self.x = x
        self.y = y
        self.text = text
        self.id = id
    }

    /// Whether an element, and not only a point, says where it goes.
    public var hasElement: Bool { text != nil || id != nil }
}

/// One thing a person or an AI did on a device.
public enum FlowStep: Equatable, Sendable {
    case launch(app: String)
    case tap(FlowTarget)
    case longPress(FlowTarget)
    case swipe(fromX: Double, fromY: Double, toX: Double, toY: Double, durationMs: Int)
    case type(String)
    case key(DeviceKey)
    case wait(ms: Int)
    /// A tool of the app that is on the device, called inside it (see app_call).
    case call(tool: String, args: [JSONValue])

    /// Whether the step touches the screen, so the app has to be in front: a call of a tool of the app does not.
    var touchesScreen: Bool {
        switch self {
        case .call, .assertCall, .wait: false
        default: true
        }
    }
    /// A tool of the app, called, whose answer has to be `equals` and/or contain `contains`.
    case assertCall(tool: String, args: [JSONValue], equals: JSONValue?, contains: String?)

    /// Whether what an app answered is what an `assertCall` expects: the same JSON (a number is the same number whether the app
    /// wrote 2 or 2.0), and a text in it. A step that expects nothing is met by anything.
    static func meets(_ value: JSONValue?, equals: JSONValue?, contains: String?) -> Bool {
        if let equals, !looselyEqual(value ?? .null, equals) { return false }
        if let contains {
            let text = value?.string ?? value?.text ?? ""
            if !text.contains(contains) { return false }
        }
        return true
    }

    private static func looselyEqual(_ left: JSONValue, _ right: JSONValue) -> Bool {
        switch (left, right) {
        case (.array(let first), .array(let second)):
            return first.count == second.count && zip(first, second).allSatisfy { looselyEqual($0, $1) }
        case (.object(let first), .object(let second)):
            return first.count == second.count && first.allSatisfy { key, value in second[key].map { looselyEqual(value, $0) } ?? false }
        default:
            if let first = left.double, let second = right.double { return first == second }
            return left == right
        }
    }

    /// A text as the list shows it. An icon font (Material Design Icons, in an app that has icons for buttons) puts a character of
    /// the private use area on the button, which the list cannot draw: it is shown by its code, which is what a test names it by.
    static func readable(_ text: String) -> String {
        let scalars = text.unicodeScalars
        let isIcon: (Unicode.Scalar) -> Bool = {
            (0xE000...0xF8FF).contains($0.value) || (0xF0000...0xFFFFD).contains($0.value) || (0x100000...0x10FFFD).contains($0.value)
        }
        if !scalars.isEmpty, scalars.allSatisfy(isIcon) {
            return "icon " + scalars.map { String(format: "U+%04X", $0.value) }.joined(separator: " ")
        }
        return "“\(text.prefix(40))”"
    }

    /// A line for the list of steps.
    public var summary: String {
        func percent(_ value: Double) -> String { "\(Int((value * 100).rounded()))%" }
        func target(_ target: FlowTarget) -> String {
            if let text = target.text { return FlowStep.readable(text) }
            if let id = target.id { return "#\(id.split(separator: "/").last.map(String.init) ?? id)" }
            return "\(percent(target.x)), \(percent(target.y))"
        }
        switch self {
        case .launch(let app): return "Launch \(app)"
        case .tap(let value): return "Tap \(target(value))"
        case .longPress(let value): return "Press and hold \(target(value))"
        case .swipe(let fromX, let fromY, let toX, let toY, _):
            return "Swipe \(percent(fromX)), \(percent(fromY)) to \(percent(toX)), \(percent(toY))"
        case .type(let text): return "Type “\(text.prefix(40))”"
        case .key(let key): return "Press \(key.rawValue.replacingOccurrences(of: "_", with: " "))"
        case .wait(let ms): return "Wait \(String(format: "%.1f", Double(ms) / 1000)) s"
        case .call(let tool, let args): return "Call \(tool)" + (args.isEmpty ? "" : "(" + args.map(\.text).joined(separator: ", ") + ")")
        case .assertCall(let tool, let args, let equals, let contains):
            let expected = equals.map { " = " + $0.text } ?? contains.map { " contains “\($0.prefix(40))”" } ?? ""
            return "Check \(tool)" + (args.isEmpty ? "" : "(" + args.map(\.text).joined(separator: ", ") + ")") + expected
        }
    }
}

/// The steps of a session, with what it was recorded on.
public struct Flow: Codable, Equatable, Sendable {
    public var name: String
    /// `ios` or `android`: the platform it was recorded on.
    public var platform: String?
    /// The app it is about (its bundle id or package name): what an export starts.
    public var app: String?
    public var steps: [FlowStep]

    public init(name: String = "Recorded flow", platform: String? = nil, app: String? = nil, steps: [FlowStep] = []) {
        self.name = name
        self.platform = platform
        self.app = app
        self.steps = steps
    }

    public func json() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    public static func from(json data: Data) throws -> Flow {
        try JSONDecoder().decode(Flow.self, from: data)
    }
}

extension DeviceKey: Codable {}

// A flat form in files: {"do": "tap", "x": 0.5, "y": 0.2, "text": "Log in"}, which a person can read and write.
extension FlowStep: Codable {
    private enum CodingKeys: String, CodingKey {
        case action = "do", app, x, y, text, id, toX, toY, duration, key, ms, tool, args, equals, contains
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        func target() throws -> FlowTarget {
            FlowTarget(x: try values.decode(Double.self, forKey: .x), y: try values.decode(Double.self, forKey: .y),
                       text: try values.decodeIfPresent(String.self, forKey: .text),
                       id: try values.decodeIfPresent(String.self, forKey: .id))
        }
        switch try values.decode(String.self, forKey: .action) {
        case "launch": self = .launch(app: try values.decode(String.self, forKey: .app))
        case "tap": self = .tap(try target())
        case "long_press": self = .longPress(try target())
        case "swipe":
            self = .swipe(fromX: try values.decode(Double.self, forKey: .x), fromY: try values.decode(Double.self, forKey: .y),
                          toX: try values.decode(Double.self, forKey: .toX), toY: try values.decode(Double.self, forKey: .toY),
                          durationMs: try values.decodeIfPresent(Int.self, forKey: .duration) ?? 300)
        case "type": self = .type(try values.decode(String.self, forKey: .text))
        case "key":
            let name = try values.decode(String.self, forKey: .key)
            guard let key = DeviceKey(rawValue: name) else {
                throw DecodingError.dataCorruptedError(forKey: .key, in: values, debugDescription: "No key is called “\(name)”.")
            }
            self = .key(key)
        case "wait": self = .wait(ms: try values.decode(Int.self, forKey: .ms))
        case "call":
            self = .call(tool: try values.decode(String.self, forKey: .tool), args: try values.decodeIfPresent([JSONValue].self, forKey: .args) ?? [])
        case "assert":
            let equals = try values.decodeIfPresent(JSONValue.self, forKey: .equals)
            let contains = try values.decodeIfPresent(String.self, forKey: .contains)
            guard equals != nil || contains != nil else {
                throw DecodingError.dataCorruptedError(forKey: .action, in: values, debugDescription: "An assert step says what it expects: “equals” or “contains”.")
            }
            self = .assertCall(tool: try values.decode(String.self, forKey: .tool),
                               args: try values.decodeIfPresent([JSONValue].self, forKey: .args) ?? [], equals: equals, contains: contains)
        case let other:
            throw DecodingError.dataCorruptedError(forKey: .action, in: values, debugDescription: "No step is called “\(other)”.")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        func write(_ action: String, _ target: FlowTarget) throws {
            try values.encode(action, forKey: .action)
            try values.encode(target.x, forKey: .x)
            try values.encode(target.y, forKey: .y)
            try values.encodeIfPresent(target.text, forKey: .text)
            try values.encodeIfPresent(target.id, forKey: .id)
        }
        switch self {
        case .launch(let app):
            try values.encode("launch", forKey: .action)
            try values.encode(app, forKey: .app)
        case .tap(let target): try write("tap", target)
        case .longPress(let target): try write("long_press", target)
        case .swipe(let fromX, let fromY, let toX, let toY, let duration):
            try values.encode("swipe", forKey: .action)
            try values.encode(fromX, forKey: .x)
            try values.encode(fromY, forKey: .y)
            try values.encode(toX, forKey: .toX)
            try values.encode(toY, forKey: .toY)
            try values.encode(duration, forKey: .duration)
        case .type(let text):
            try values.encode("type", forKey: .action)
            try values.encode(text, forKey: .text)
        case .key(let key):
            try values.encode("key", forKey: .action)
            try values.encode(key.rawValue, forKey: .key)
        case .wait(let ms):
            try values.encode("wait", forKey: .action)
            try values.encode(ms, forKey: .ms)
        case .call(let tool, let args):
            try values.encode("call", forKey: .action)
            try values.encode(tool, forKey: .tool)
            if !args.isEmpty { try values.encode(args, forKey: .args) }
        case .assertCall(let tool, let args, let equals, let contains):
            try values.encode("assert", forKey: .action)
            try values.encode(tool, forKey: .tool)
            if !args.isEmpty { try values.encode(args, forKey: .args) }
            try values.encodeIfPresent(equals, forKey: .equals)
            try values.encodeIfPresent(contains, forKey: .contains)
        }
    }
}

// MARK: Finding the element under a point

extension ScreenTree {
    /// The element at a point, as a target: what a person tapped, in words, when the words are the one thing that says so.
    ///
    /// What takes the tap is the one that does something and is on top (the last of those under the finger: a parent comes before
    /// the views inside it, and a sheet after the list it covers). It is named by what it says itself, or by the text inside it, and
    /// never by something behind it: a button with nothing on it that lies over a list is not the list's row. A name that two
    /// elements share does not say which one, so then the point it is.
    public func target(atX x: Int, y: Int) -> FlowTarget {
        let fraction = FlowTarget(x: size.width > 0 ? Double(x) / Double(size.width) : 0,
                                  y: size.height > 0 ? Double(y) / Double(size.height) : 0)
        let under = elements.filter { $0.width > 0 && $0.height > 0
            && x >= $0.x && x < $0.x + $0.width && y >= $0.y && y < $0.y + $0.height }
        let page = size.width * size.height
        func isPage(_ element: ScreenElement) -> Bool { element.width * element.height * 2 >= page }

        var id: String?
        var text: String?
        if let pressed = Self.topmost(under.filter { $0.interactive && !$0.scrolls && !isPage($0) }) {
            id = pressed.identifier.flatMap { $0.isEmpty ? nil : $0 } ?? wrapperIdentifier(of: pressed)
            text = Self.name(of: pressed) ?? nearestText(inside: pressed, to: (x, y))
        } else if let words = Self.topmost(under.filter { Self.name(of: $0) != nil && !isPage($0) }) {
            // nothing here does anything: a text on the screen, which a test may ask for
            text = Self.name(of: words)
            id = words.identifier
        }
        var target = fraction
        if let id, !id.isEmpty, distinct((elements + markers).filter { $0.identifier == id }) == 1 { target.id = id }
        if let text, distinct(elements.filter { Self.name(of: $0) == text }) == 1 { target.text = text }
        return target
    }

    /// How many things, when one that lies inside another and says the same is the same thing: a button that is described as
    /// “Week” and has the text “Week” on it is one “Week”, not two.
    private func distinct(_ matches: [ScreenElement]) -> Int {
        matches.filter { inner in
            !matches.contains { outer in
                outer != inner && outer.x <= inner.x && outer.y <= inner.y
                    && outer.x + outer.width >= inner.x + inner.width && outer.y + outer.height >= inner.y + inner.height
            }
        }.count
    }

    /// Apps that draw their own views (React Native) put a view's identifier on a view of the same size inside the one that takes
    /// the tap, and not on the one that does. It counts only for a view that fills the button: a text in it is not the button.
    private func wrapperIdentifier(of button: ScreenElement) -> String? {
        let slack = 4
        return (elements + markers).first { candidate in
            candidate != button && candidate.identifier?.isEmpty == false
                && abs(candidate.x - button.x) <= slack && abs(candidate.y - button.y) <= slack
                && abs(candidate.width - button.width) <= slack && abs(candidate.height - button.height) <= slack
        }?.identifier
    }

    /// The one that is on top of the others: by where they are drawn (the layer of the window, then the drawing order of the views
    /// each is in), and where that is not said or is the same, by their order in the list, which has a view after the one it is in.
    static func topmost(_ candidates: [ScreenElement]) -> ScreenElement? {
        func below(_ a: (offset: Int, element: ScreenElement), _ b: (offset: Int, element: ScreenElement)) -> Bool {
            let (x, y) = (a.element.z, b.element.z)
            for (left, right) in zip(x, y) where left != right { return left < right }
            // a view inside the other has the other's path in front of its own, and is drawn over it
            if x.count != y.count { return x.count < y.count }
            return a.offset < b.offset
        }
        return candidates.enumerated().max(by: below)?.element
    }

    private static func name(of element: ScreenElement) -> String? {
        [element.label, element.value].compactMap { $0 }.first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    /// The text inside a button that has none of its own, the nearest to the finger.
    private func nearestText(inside button: ScreenElement, to point: (x: Int, y: Int)) -> String? {
        elements.filter { candidate in
            candidate != button && Self.name(of: candidate) != nil
                && candidate.x >= button.x && candidate.y >= button.y
                && candidate.x + candidate.width <= button.x + button.width
                && candidate.y + candidate.height <= button.y + button.height
        }
        .min { abs($0.centerX - point.x) + abs($0.centerY - point.y) < abs($1.centerX - point.x) + abs($1.centerY - point.y) }
        .flatMap { Self.name(of: $0) }
    }
}
