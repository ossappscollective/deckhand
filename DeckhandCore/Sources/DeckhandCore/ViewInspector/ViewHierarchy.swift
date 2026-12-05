import Foundation

/// A view on a device's screen, with the views inside it.
public struct ViewNode: Identifiable, Equatable, Sendable {
    public enum Visibility: String, Sendable { case visible, invisible, gone }

    /// Where it is in the tree, `0.2.1`: the second view of the third view of the first window. It stays the same while the
    /// screen keeps its shape, so a selection survives a refresh.
    public let id: String
    /// The class of the view (`android.widget.TextView`), or the role of an accessibility element (`Button`).
    public var className: String
    public var identifier: String?
    /// What the view says: its text or accessibility label, where the device tells.
    public var label: String?
    public var value: String?
    /// In screen pixels, the space of the screenshot.
    public var x: Int
    public var y: Int
    public var width: Int
    public var height: Int
    public var visibility: Visibility
    /// Whether it and everything around it is shown: a view inside one that is gone is not.
    public var isShown: Bool
    public var enabled: Bool
    public var traits: [String]
    public var children: [ViewNode]
    /// What names the view in the app that has it, when an inspector inside the app answers: the key to change it by.
    public var ref: String?
    /// Whether the view puts something on the screen itself (a background, text, an image), and is not only a container.
    public var draws: Bool

    public init(id: String, className: String, identifier: String? = nil, label: String? = nil, value: String? = nil,
                x: Int, y: Int, width: Int, height: Int, visibility: Visibility = .visible, isShown: Bool = true,
                enabled: Bool = true, traits: [String] = [], children: [ViewNode] = [], ref: String? = nil, draws: Bool = true) {
        self.ref = ref
        self.draws = draws
        self.id = id
        self.className = className
        self.identifier = identifier
        self.label = label
        self.value = value
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.visibility = visibility
        self.isShown = isShown
        self.enabled = enabled
        self.traits = traits
        self.children = children
    }

    /// The class as written in source: a mangled Swift name (`_TtGC7SwiftUI14_UIHostingViewVS_7AnyView_`) is read back.
    public var readableClass: String { SwiftNames.demangled(className) }

    /// `TextView` for `android.widget.TextView`, `_UIHostingView` for a SwiftUI hosting view whatever it is generic over.
    public var shortName: String {
        let name = readableClass
        // generics and the module are what make a Swift name long
        let bare = name.firstIndex(of: "<").map { String(name[..<$0]) } ?? name
        return bare.split(separator: ".").last.map(String.init) ?? bare
    }

    public var centerX: Int { x + width / 2 }
    public var centerY: Int { y + height / 2 }

    /// Something a finger does something to: a button, a switch, a row that takes a tap.
    public var isInteractive: Bool { traits.contains("clickable") }

    public func contains(x px: Int, y py: Int) -> Bool {
        px >= x && px < x + width && py >= y && py < y + height
    }
}

public struct ViewTree: Equatable, Sendable {
    public enum Source: String, Sendable {
        /// The views of the app, with their classes (Android).
        case viewHierarchy
        /// What accessibility sees: roles and labels, no classes (an iOS simulator without the inspector).
        case accessibility
    }

    public var size: ScreenSize
    public var app: String?
    public var source: Source
    public var roots: [ViewNode]
    /// The process of the app, when the device says: how an app that is only known by a localized name is found.
    public var processId: Int?
    /// Pixels in a point (iOS) or a dp (Android), where the device says: what turns a length in pixels into the unit sizes
    /// are asked in.
    public var scale: Double?

    public init(size: ScreenSize, app: String? = nil, source: Source, roots: [ViewNode], processId: Int? = nil, scale: Double? = nil) {
        self.size = size
        self.app = app
        self.source = source
        self.roots = roots
        self.processId = processId
        self.scale = scale
    }

    public var count: Int {
        func total(_ nodes: [ViewNode]) -> Int { nodes.reduce(0) { $0 + 1 + total($1.children) } }
        return total(roots)
    }

    /// Every view, parents before the views inside them, in drawing order.
    public var flattened: [ViewNode] {
        func walk(_ nodes: [ViewNode]) -> [ViewNode] { nodes.flatMap { [$0] + walk($0.children) } }
        return walk(roots)
    }

    public func node(id: String) -> ViewNode? {
        var level = roots
        // the id is the path, so it leads straight to the view
        for index in id.split(separator: ".").compactMap({ Int($0) }) {
            guard level.indices.contains(index) else { return nil }
            let node = level[index]
            if node.id == id { return node }
            level = node.children
        }
        return nil
    }

    /// The views around one and the view itself, outermost first.
    public func path(to id: String) -> [ViewNode] {
        var result: [ViewNode] = []
        var level = roots
        for index in id.split(separator: ".").compactMap({ Int($0) }) {
            guard level.indices.contains(index) else { return [] }
            result.append(level[index])
            level = level[index].children
        }
        return result.last?.id == id ? result : []
    }

    /// Every view that is shown at a point, the one on top first: a view drawn later covers the ones before it, and a view
    /// inside another is drawn after it. A view inside one that clips to its bounds only counts inside those bounds.
    public func hitStack(x: Int, y: Int) -> [ViewNode] {
        flattened.reversed().filter { node in
            guard node.isShown, node.width > 0, node.height > 0, node.contains(x: x, y: y) else { return false }
            return path(to: node.id).dropLast().allSatisfy { !$0.traits.contains("clips") || $0.contains(x: x, y: y) }
        }
    }

    /// The views to pick from at a point, the most specific first: the ones that draw something, the smallest first and, among
    /// equals, the one on top. A page, a background or an overlay as big as the screen is under everything and above
    /// everything at once, so the top of the stack is a poor guess for what a person points at; the smallest view that draws is
    /// the text, the icon, the button. When no view draws, the stack as it is.
    public func pickStack(x: Int, y: Int) -> [ViewNode] {
        let stack = hitStack(x: x, y: y)
        let drawing = stack.filter(\.draws)
        guard !drawing.isEmpty else { return stack }
        // a stable sort: the order of the stack, top first, decides between views of the same size
        return drawing.enumerated().sorted { first, second in
            let (a, b) = (first.element.width * first.element.height, second.element.width * second.element.height)
            return a == b ? first.offset < second.offset : a < b
        }.map(\.element)
    }

    /// The view a click at a point picks first.
    public func hit(x: Int, y: Int) -> ViewNode? {
        pickStack(x: x, y: y).first
    }
}

/// Swift class names as the runtime reports them are mangled; the runtime that did it can undo it.
enum SwiftNames {
    @_silgen_name("swift_demangle")
    private static func swiftDemangle(_ mangled: UnsafePointer<CChar>?, _ length: Int, _ output: UnsafeMutablePointer<CChar>?,
                                      _ outputLength: UnsafeMutablePointer<Int>?, _ flags: UInt32) -> UnsafeMutablePointer<CChar>?

    static func demangled(_ name: String) -> String {
        guard name.hasPrefix("_Tt") || name.hasPrefix("$s") || name.hasPrefix("_$s") else { return name }
        return name.withCString { pointer -> String in
            guard let result = swiftDemangle(pointer, strlen(pointer), nil, nil, 0) else { return name }
            defer { free(result) }
            return String(cString: result)
        }
    }
}

extension Int {
    /// A length from a device as whole pixels. Views have infinite and NaN frames, and off-screen ones have huge ones: none of
    /// them may stop the app.
    init(pixels value: Double) {
        guard value.isFinite else {
            self = 0
            return
        }
        self = Int(Swift.min(Swift.max(value.rounded(), -10_000_000), 10_000_000))
    }
}

// MARK: Android

/// `dumpsys activity top`: the views of the activities, one line each, indented by depth, in the form of `View.toString`:
/// `android.widget.TextView{hash V.ED..... ........ 10,20-110,70 #7f080001 app:id/title}`. The position is in the
/// parent's own space, so it is added up here. The text is not in it.
public enum AndroidViewDumpParser {
    /// The views of the activity that is in front: the one that is resumed, or the last one the dump has.
    public static func parse(_ dump: String) -> ViewTree? {
        let lines = dump.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var blocks: [(header: String, range: Range<Int>)] = []
        var start: Int?
        var header = ""
        for (index, line) in lines.enumerated() {
            if line.hasPrefix("  ACTIVITY ") || line.hasPrefix("ACTIVITY ") {
                if let start { blocks.append((header, start..<index)) }
                start = index
                header = line.trimmingCharacters(in: .whitespaces)
            }
        }
        if let start { blocks.append((header, start..<lines.count)) }
        let withViews = blocks.filter { block in lines[block.range].contains { $0.trimmingCharacters(in: .whitespaces) == "View Hierarchy:" } }
        let chosen = withViews.first { block in lines[block.range].contains { $0.contains("mResumed=true") } } ?? withViews.last
        guard let chosen, let tree = parseBlock(Array(lines[chosen.range])) else { return nil }
        var result = tree
        result.app = chosen.header.split(separator: " ").dropFirst().first.map { String($0.split(separator: "/").first ?? "") }
        return result
    }

    private struct Line {
        let depth: Int
        let name: String
        let flags: String
        let state: String
        let left: Int, top: Int, right: Int, bottom: Int
        let identifier: String?
    }

    private static func parseBlock(_ lines: [String]) -> ViewTree? {
        let node = /^(\s*)(\S+)\{[0-9a-f]+ (\S{9}) (\S{8}) (-?\d+),(-?\d+)-(-?\d+),(-?\d+)(.*)\}\s*$/
        let resource = /#[0-9a-f]+ (\S+)/
        guard let headerIndex = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "View Hierarchy:" }) else { return nil }
        let headerIndent = lines[headerIndex].prefix { $0 == " " }.count
        var window: String?
        var parsed: [Line] = []
        var baseIndent: Int?
        for line in lines[(headerIndex + 1)...] {
            let indent = line.prefix { $0 == " " }.count
            guard indent > headerIndent else { break }
            // the root: `DecorView@a1b2c3[MainActivity]`
            if parsed.isEmpty, window == nil, let open = line.firstIndex(of: "["), line.hasSuffix("]"), !line.contains("{") {
                window = String(line[line.index(after: open)..<line.index(before: line.endIndex)])
                continue
            }
            guard let match = line.firstMatch(of: node),
                  let left = Int(match.5), let top = Int(match.6), let right = Int(match.7), let bottom = Int(match.8) else { continue }
            let tail = String(match.9)
            // views are indented two columns for each level, from the first one
            let base = baseIndent ?? match.1.count
            baseIndent = base
            parsed.append(Line(depth: max(0, (match.1.count - base) / 2), name: String(match.2), flags: String(match.3),
                               state: String(match.4), left: left, top: top, right: right, bottom: bottom,
                               identifier: tail.firstMatch(of: resource).map { String($0.1) }))
        }
        guard !parsed.isEmpty else { return nil }

        // the tree is the lines in order: a line's depth says whose child it is
        var roots: [ViewNode] = []
        // the window's own root view holds the others: it is a view of the tree too
        var stack: [(path: [Int], origin: (x: Int, y: Int), shown: Bool)] = window == nil ? [] : [([0], (0, 0), true)]
        let rootDepth = window == nil ? 0 : 1
        var childCount: [[Int]: Int] = [:]
        var built: [String: ViewNode] = [:]
        var order: [(id: String, parent: String?)] = []
        if let window {
            built["0"] = ViewNode(id: "0", className: "DecorView", label: window, x: 0, y: 0, width: 0, height: 0, draws: false)
            order.append(("0", nil))
            childCount[[0]] = 0
        }
        for line in parsed {
            while stack.count > line.depth + rootDepth { stack.removeLast() }
            let parent = stack.last
            let path = (parent?.path ?? []) + [childCount[parent?.path ?? [], default: 0]]
            childCount[parent?.path ?? [], default: 0] += 1
            let origin: (x: Int, y: Int) = parent?.origin ?? (0, 0)
            let flags = Array(line.flags), state = Array(line.state)
            let visibility: ViewNode.Visibility = flags[0] == "V" ? .visible : (flags[0] == "I" ? .invisible : .gone)
            let shown = (parent?.shown ?? true) && visibility == .visible
            let id = path.map(String.init).joined(separator: ".")
            var traits: [String] = []
            for (position, name) in [(1, "focusable"), (4, "scrolls horizontally"), (5, "scrolls vertically"), (6, "clickable"),
                                     (7, "long-clickable")] where flags[position] != "." { traits.append(name) }
            if state[1] == "F" { traits.append("focused") }
            if state[2] == "S" { traits.append("selected") }
            if state[3] == "P" { traits.append("pressed") }
            built[id] = ViewNode(id: id, className: line.name, identifier: line.identifier,
                                 x: origin.x + line.left, y: origin.y + line.top, width: line.right - line.left,
                                 height: line.bottom - line.top, visibility: visibility, isShown: shown,
                                 enabled: flags[2] == "E", traits: traits, draws: flags[3] == "D")
            order.append((id, parent.map { $0.path.map(String.init).joined(separator: ".") }))
            stack.append((path, (origin.x + line.left, origin.y + line.top), shown))
        }
        // children are attached from the innermost out, so each node is complete before it goes into its parent
        var children: [String: [String]] = [:]
        for entry in order { children[entry.parent ?? "", default: []].append(entry.id) }
        func assemble(_ id: String) -> ViewNode {
            var result = built[id]!
            result.children = (children[id] ?? []).map(assemble)
            return result
        }
        roots = (children[""] ?? []).map(assemble)
        guard !roots.isEmpty else { return nil }
        // the window is as big as what is in it
        for index in roots.indices where roots[index].className == "DecorView" && roots[index].width == 0 {
            roots[index].width = roots[index].children.map { $0.x + $0.width }.max() ?? 0
            roots[index].height = roots[index].children.map { $0.y + $0.height }.max() ?? 0
        }
        let right = roots.map { $0.x + $0.width }.max() ?? 0
        let bottom = roots.map { $0.y + $0.height }.max() ?? 0
        return ViewTree(size: ScreenSize(width: right, height: bottom), source: .viewHierarchy, roots: roots)
    }
}

// MARK: iOS

extension BaguetteTreeParser {
    /// The whole accessibility tree of the app in front, containers included, in screen pixels.
    static func parseTree(_ json: String) -> ViewTree? {
        guard let root = try? JSONDecoder().decode(JSONValue.self, from: Data(json.utf8)), root.object != nil,
              let pointWidth = root["screen"]?["width"]?.double, let pointHeight = root["screen"]?["height"]?.double,
              pointWidth > 0 else { return nil }
        let pixels = root["screen"]?["target"]?["pixelSize"]
        let scale = (pixels?["width"]?.double).map { $0 / pointWidth } ?? 1
        let size = ScreenSize(width: Int(pixels: pointWidth * scale),
                              height: Int(pixels: pixels?["height"]?.double ?? pointHeight * scale))
        func build(_ node: JSONValue, id: String, parentShown: Bool) -> ViewNode? {
            guard let frame = node["frame"], let x = frame["x"]?.double, let y = frame["y"]?.double,
                  let width = frame["width"]?.double, let height = frame["height"]?.double else { return nil }
            func text(_ key: String) -> String? {
                guard let value = node[key]?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
                return value
            }
            let hidden = node["hidden"]?.bool == true
            var traits: [String] = []
            if node["focused"]?.bool == true { traits.append("focused") }
            if let subrole = text("subrole") { traits.append(subrole.replacing(/^AX/, with: "")) }
            let role = (node["role"]?.string ?? "Element").replacing(/^AX/, with: "")
            if BaguetteTreeParser.interactiveRoles.contains(role) { traits.append("clickable") }
            var result = ViewNode(id: id, className: role,
                                  identifier: text("identifier"), label: text("label") ?? text("title"), value: text("value"),
                                  x: Int(pixels: x * scale), y: Int(pixels: y * scale),
                                  width: Int(pixels: width * scale), height: Int(pixels: height * scale),
                                  visibility: hidden ? .invisible : .visible, isShown: parentShown && !hidden,
                                  enabled: node["enabled"]?.bool ?? true, traits: traits)
            result.children = (node["children"]?.array ?? []).enumerated().compactMap {
                build($0.element, id: "\(id).\($0.offset)", parentShown: result.isShown)
            }
            return result
        }
        guard let tree = build(root, id: "0", parentShown: true) else { return nil }
        // the id of an element is `ax1:<simulator>:<process>:…`
        let pid = root["nodeId"]?.string?.firstMatch(of: /^ax1:[^:]+:(\d+):/).flatMap { Int($0.1) }
        return ViewTree(size: size, app: root["label"]?.string.flatMap { $0.isEmpty ? nil : $0 }, source: .accessibility,
                        roots: [tree], processId: pid, scale: scale)
    }
}
