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

    /// A line for the list of steps.
    public var summary: String {
        func percent(_ value: Double) -> String { "\(Int((value * 100).rounded()))%" }
        func target(_ target: FlowTarget) -> String {
            if let text = target.text { return "“\(text.prefix(40))”" }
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
        case action = "do", app, x, y, text, id, toX, toY, duration, key, ms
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
        }
    }
}

// MARK: Finding the element under a point

extension ScreenTree {
    /// The element at a point, as a target: what a person tapped, in words, when the words are the one thing that says so.
    /// A label that two elements share does not say which one, so then the point it is.
    public func target(atX x: Int, y: Int) -> FlowTarget {
        let fraction = FlowTarget(x: size.width > 0 ? Double(x) / Double(size.width) : 0,
                                  y: size.height > 0 ? Double(y) / Double(size.height) : 0)
        let under = elements.filter { $0.width > 0 && $0.height > 0
            && x >= $0.x && x < $0.x + $0.width && y >= $0.y && y < $0.y + $0.height }
        // what a finger lands on is the smallest thing that is there and does something, or says something
        func name(_ element: ScreenElement) -> String? {
            [element.label, element.value].compactMap { $0 }.first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        }
        func area(_ element: ScreenElement) -> Int { element.width * element.height }
        let named = under.filter { name($0) != nil || $0.identifier?.isEmpty == false }
        let element = named.filter(\.interactive).min(by: { area($0) < area($1) })
            ?? named.min(by: { area($0) < area($1) })
            ?? nearestInside(under, name: name)
        guard let element else { return fraction }
        var target = fraction
        if let identifier = element.identifier, !identifier.isEmpty,
           elements.filter({ $0.identifier == identifier }).count == 1 {
            target.id = identifier
        }
        if let text = name(element), elements.filter({ name($0) == text }).count == 1 {
            target.text = text
        }
        return target
    }

    /// A button with nothing on it that says what it is, and a text inside it that does: a tap on the button is a tap on that text.
    /// Only for a thing that does something and is not the screen, or the page of a list.
    private func nearestInside(_ under: [ScreenElement], name: (ScreenElement) -> String?) -> ScreenElement? {
        let screenArea = size.width * size.height
        guard let button = under.filter({ $0.interactive && $0.width * $0.height * 2 < screenArea })
            .min(by: { $0.width * $0.height < $1.width * $1.height }) else { return nil }
        let inside = elements.filter { candidate in
            candidate != button && name(candidate) != nil
                && candidate.x >= button.x && candidate.y >= button.y
                && candidate.x + candidate.width <= button.x + button.width
                && candidate.y + candidate.height <= button.y + button.height
        }
        func distance(_ element: ScreenElement) -> Int {
            abs(element.centerX - button.centerX) + abs(element.centerY - button.centerY)
        }
        return inside.min(by: { distance($0) < distance($1) })
    }
}
