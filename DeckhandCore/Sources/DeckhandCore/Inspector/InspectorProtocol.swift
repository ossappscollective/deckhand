import Foundation

/// A property of a view that can be read, and for most of them changed.
public struct ViewProperty: Equatable, Identifiable, Sendable {
    public enum Kind: String, Sendable { case bool, number, color, string, rect, info, choice }

    public let key: String
    public let title: String
    public let group: String
    public let kind: Kind
    /// A bool, a number, a string, a `#RRGGBBAA` colour (null for none), four numbers for a rect.
    public let value: JSONValue
    public let readOnly: Bool
    /// Changed from what the app set: it can be put back.
    public let edited: Bool
    public let minimum: Double?
    public let maximum: Double?
    public let step: Double?
    /// What a `choice` can be.
    public let options: [String]

    public var id: String { key }

    public init(key: String, title: String, group: String, kind: Kind, value: JSONValue, readOnly: Bool = false,
                edited: Bool = false, minimum: Double? = nil, maximum: Double? = nil, step: Double? = nil,
                options: [String] = []) {
        self.key = key
        self.title = title
        self.group = group
        self.kind = kind
        self.value = value
        self.readOnly = readOnly
        self.edited = edited
        self.minimum = minimum
        self.maximum = maximum
        self.step = step
        self.options = options
    }

    /// The properties of an answer: `{"props": [...]}`.
    static func parse(_ answer: JSONValue) -> [ViewProperty] {
        (answer["props"]?.array ?? []).compactMap { entry in
            guard let key = entry["key"]?.string, let title = entry["title"]?.string,
                  let kind = entry["type"]?.string.flatMap(Kind.init(rawValue:)) else { return nil }
            return ViewProperty(key: key, title: title, group: entry["group"]?.string ?? "", kind: kind,
                                value: entry["value"] ?? .null, readOnly: entry["readonly"]?.bool ?? false,
                                edited: entry["edited"]?.bool ?? false, minimum: entry["min"]?.double,
                                maximum: entry["max"]?.double, step: entry["step"]?.double,
                                options: (entry["options"]?.array ?? []).compactMap(\.string))
        }
    }
}

/// What can change the views of a device from inside its app.
public protocol ViewEditing: Sendable {
    func properties(of node: ViewNode, on device: Device) async throws -> [ViewProperty]
    /// Sets one property and gives the view's properties as they are now.
    func set(_ key: String, to value: JSONValue, on node: ViewNode, device: Device) async throws -> [ViewProperty]
    /// Puts back what was changed: on one view, or on all of them for nil.
    func reset(_ node: ViewNode?, on device: Device) async throws
}

/// The tree an inspector inside an app answers with: every view of every window, in points of the screen.
enum InspectorTreeParser {
    static func parse(_ answer: JSONValue, app: String?) -> ViewTree? {
        guard let windows = answer["windows"]?.array, let screen = answer["screen"],
              let width = screen["w"]?.double, let height = screen["h"]?.double, width > 0 else { return nil }
        let scale = screen["scale"]?.double ?? 1
        // Android frames are in pixels already (a scale of one) and a dp is a density's worth of them; iOS gives its scale
        let density = screen["density"]?.double ?? scale
        func pixels(_ value: Double) -> Int { Int(pixels: value * scale) }
        func build(_ node: JSONValue, id: String, parentShown: Bool) -> ViewNode? {
            guard let frame = node["frame"]?.array, frame.count == 4, let className = node["class"]?.string,
                  let x = frame[0].double, let y = frame[1].double, let w = frame[2].double, let h = frame[3].double else { return nil }
            // an Android view says visible, invisible or gone; an iOS one is hidden or not
            let named = node["visibility"]?.string.flatMap(ViewNode.Visibility.init(rawValue:))
            let hidden = named.map { $0 != .visible } ?? (node["hidden"]?.bool ?? false)
            let transparent = (node["alpha"]?.double ?? 1) < 0.01
            let traits = (node["traits"]?.array ?? []).compactMap(\.string)
            var result = ViewNode(id: id, className: className, identifier: node["id"]?.string, label: node["label"]?.string,
                                  x: pixels(x), y: pixels(y), width: pixels(w), height: pixels(h),
                                  visibility: named ?? (hidden || transparent ? .invisible : .visible),
                                  isShown: parentShown && !hidden && !transparent, enabled: !traits.contains("disabled"),
                                  traits: traits, ref: node["ref"]?.string, draws: node["draws"]?.bool ?? true)
            result.children = (node["children"]?.array ?? []).enumerated().compactMap {
                build($0.element, id: "\(id).\($0.offset)", parentShown: result.isShown)
            }
            return result
        }
        let roots = windows.enumerated().compactMap { build($0.element, id: String($0.offset), parentShown: true) }
        guard !roots.isEmpty else { return nil }
        return ViewTree(size: ScreenSize(width: pixels(width), height: pixels(height)), app: app, source: .viewHierarchy, roots: roots,
                        scale: density)
    }
}
