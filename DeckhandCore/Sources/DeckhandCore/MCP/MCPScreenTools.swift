import CoreGraphics
import Foundation

extension DeckhandMCP {
    func screenTools() -> [MCPTool] {
        let point = Schema.integer("Pixels from the left edge of the screenshot.")
        let pointY = Schema.integer("Pixels from the top edge of the screenshot.")
        return [
            MCPTool(name: "screenshot",
                    description: "A picture of the device's screen. Its size in pixels is the space tap, swipe and ui_tree use: a point "
                        + "at (x, y) in the picture is at (x, y) for those.",
                    properties: ["device": Schema.device], readOnly: true) { arguments in
                let device = try await device(arguments)
                let image = try await screen.screenshot(device)
                return MCPToolResult([.image(image.data, mimeType: image.mimeType),
                                      .text("\(device.name): \(image.size.width)x\(image.size.height) px")])
            },
            MCPTool(name: "ui_tree",
                    description: "Lists what is on the screen as elements: role, label, identifier and where it is, in the pixel space of "
                        + "the screenshot. It reads the app in front (accessibility tree on iOS, uiautomator on Android), so it is "
                        + "faster and exact where a picture is a guess; use it to find what to tap. An iOS simulator needs "
                        + "Baguette (brew install baguette), which reads an iPhone on a cable too (unlocked, developer disk image mounted: it takes a "
                        + "couple of seconds).",
                    properties: ["device": Schema.device,
                                 "query": Schema.string("Only elements whose label, value or identifier contains this (case does not matter)."),
                                 "interactive_only": Schema.boolean("Only buttons, fields, switches and the like."),
                                 "limit": Schema.integer("Most elements to list. Default 200.")],
                    readOnly: true) { arguments in
                let device = try await device(arguments)
                let tree = try await screen.tree(device)
                return .text(Self.format(tree, query: try arguments.optionalString("query"),
                                         interactiveOnly: try arguments.bool("interactive_only", default: false),
                                         limit: min(max(try arguments.optionalInt("limit") ?? 200, 1), 1000)))
            },
            MCPTool(name: "tap",
                    description: "Taps the screen at a point, or presses and holds there with hold_ms. Prefer tap_element when you know the "
                        + "label: it needs no coordinates.",
                    properties: ["device": Schema.device, "x": point, "y": pointY,
                                 "hold_ms": Schema.integer("Press and hold this long. Default: a plain tap.")],
                    required: ["x", "y"]) { arguments in
                let device = try await device(arguments)
                let (x, y) = (try arguments.int("x"), try arguments.int("y"))
                try await checkInside(device, x: x, y: y)
                try await input.tap(device, x: x, y: y, hold: .milliseconds(try arguments.optionalInt("hold_ms") ?? 50))
                return .text("Tapped (\(x), \(y)) on \(device.name).")
            },
            MCPTool(name: "tap_element",
                    description: "Taps the element whose label, value or identifier is the one given: it looks at the screen, finds the "
                        + "element and taps its centre. An exact match wins over a partial one. Says what it tapped.",
                    properties: ["device": Schema.device,
                                 "label": Schema.string("The text on the element, or part of it. Case does not matter."),
                                 "id": Schema.string("The identifier (Android resource id, iOS accessibility identifier) instead of a label."),
                                 "index": Schema.integer("Which of several matches to tap, counting from 0 in ui_tree's order. Default 0."),
                                 "hold_ms": Schema.integer("Press and hold this long. Default: a plain tap.")]) { arguments in
                let device = try await device(arguments)
                let label = try arguments.optionalString("label"), identifier = try arguments.optionalString("id")
                guard label != nil || identifier != nil else { throw MCPToolError("Give a “label” or an “id”.") }
                let tree = try await screen.tree(device)
                let matches = Self.elements(in: tree, label: label, identifier: identifier)
                let index = try arguments.optionalInt("index") ?? 0
                guard matches.indices.contains(index) else {
                    throw MCPToolError(matches.isEmpty
                        ? "Nothing on the screen matches “\(label ?? identifier ?? "")”. ui_tree shows what is there."
                        : "Only \(matches.count) elements match; index \(index) is out of range.")
                }
                let element = matches[index]
                try await input.tap(device, x: element.centerX, y: element.centerY,
                                    hold: .milliseconds(try arguments.optionalInt("hold_ms") ?? 50))
                let more = matches.count > 1 ? " (\(matches.count) matched; index \(index))" : ""
                return .text("Tapped \(Self.describe(element))\(more).")
            },
            MCPTool(name: "swipe",
                    description: "Drags a finger from one point to another: scrolls (swipe up to see further down), pulls, flicks, or "
                        + "opens a drawer from an edge. With hold_ms it presses and holds first, then drags: press-then-drag moves an icon, "
                        + "reorders a list or starts a drag and drop.",
                    properties: ["device": Schema.device,
                                 "from_x": point, "from_y": pointY, "to_x": point, "to_y": pointY,
                                 "duration_ms": Schema.integer("How long the drag takes. Default 300; longer scrolls slower."),
                                 "hold_ms": Schema.integer("Press and hold this long before the drag starts (long press, then drag). Default 0: "
                                    + "the finger moves at once. Android holds for the system's long-press time (about half a second) "
                                    + "whatever the value, so any value above 0 only chooses to press first.")],
                    required: ["from_x", "from_y", "to_x", "to_y"]) { arguments in
                let device = try await device(arguments)
                let from = (x: try arguments.int("from_x"), y: try arguments.int("from_y"))
                let to = (x: try arguments.int("to_x"), y: try arguments.int("to_y"))
                try await checkInside(device, x: from.x, y: from.y)
                let duration = Duration.milliseconds(min(max(try arguments.optionalInt("duration_ms") ?? 300, 50), 5000))
                let hold = Duration.milliseconds(min(max(try arguments.optionalInt("hold_ms") ?? 0, 0), 5000))
                try await input.swipe(device, from: from, to: to, duration: duration, hold: hold)
                let pressed = hold > .zero ? " after pressing and holding" : ""
                return .text("Swiped (\(from.x), \(from.y)) to (\(to.x), \(to.y))\(pressed) on \(device.name).")
            },
            MCPTool(name: "pinch",
                    description: "Two fingers that move apart (zoom in) or together (zoom out) around a point, and optionally turn (rotate): "
                        + "zooms a map, a photo or a web page, or rotates one. scale 2 doubles the distance between the fingers, 0.5 halves it. "
                        + "Needs Baguette on a simulator or an iPhone, and scrcpy on Android (adb has no second finger). The tap, swipe and "
                        + "recording tools are for one finger.",
                    properties: ["device": Schema.device,
                                 "x": Schema.integer("Pixels from the left edge of the screenshot, the centre of the pinch. Default: the middle of the screen."),
                                 "y": Schema.integer("Pixels from the top edge of the screenshot, the centre of the pinch. Default: the middle of the screen."),
                                 "scale": Schema.number("How much the distance between the fingers changes: above 1 zooms in, below 1 zooms out. "
                                    + "Default 2 (zoom in). 1 with rotation_degrees only turns."),
                                 "distance": Schema.integer("Pixels between the fingers when they go down. Default: a fifth of the screen's short "
                                    + "side for zooming in, half of it for zooming out (less when the fingers would leave the screen)."),
                                 "rotation_degrees": Schema.number("Turn the fingers by this much while they move, clockwise on the screen when positive. Default 0."),
                                 "angle_degrees": Schema.number("The direction of the line between the fingers when they go down: 0 is flat "
                                    + "(side by side), 90 is upright. Default 0."),
                                 "duration_ms": Schema.integer("How long the gesture takes. Default 400.")],
                    required: []) { arguments in
                let device = try await device(arguments)
                let size = try await screen.size(of: device)
                let centre = CGPoint(x: try arguments.optionalInt("x") ?? size.width / 2, y: try arguments.optionalInt("y") ?? size.height / 2)
                let scale = try arguments.optionalDouble("scale") ?? 2
                guard scale > 0 else { throw MCPToolError("scale has to be above 0: 2 zooms in, 0.5 zooms out.") }
                let rotation = try arguments.optionalDouble("rotation_degrees") ?? 0
                let angle = try arguments.optionalDouble("angle_degrees") ?? 0
                let short = Double(min(size.width, size.height))
                let start: Double
                if let given = try arguments.optionalInt("distance") {
                    start = Double(given)
                } else {
                    // wide enough to be a gesture, and narrow enough for the end of it to fit on the screen
                    start = scale >= 1 ? min(short * 0.2, short * 0.9 / scale) : min(short * 0.5, short * 0.9)
                }
                let gesture = TwoFingerGesture(centre: (centre, centre), distance: (start, start * scale), angle: angle, rotation: rotation)
                let duration = Duration.milliseconds(min(max(try arguments.optionalInt("duration_ms") ?? 400, 100), 5000))
                try await Self.checkFingers(gesture, in: size, device: device)
                try await input.twoFingers(device, gesture, duration: duration)
                let turned = rotation == 0 ? "" : ", turned \(Int(rotation.rounded())) degrees"
                return .text("Pinched around (\(Int(centre.x)), \(Int(centre.y))): the fingers went from \(Int(start)) to "
                    + "\(Int((start * scale).rounded())) px apart (scale \(scale))\(turned) on \(device.name).")
            },
            MCPTool(name: "two_finger_swipe",
                    description: "Drags two fingers side by side from one point to another: a two-finger scroll, pan or tilt of a map, a "
                        + "page scrolled inside a zoomed view, or a gesture an app gives two fingers (not one). Needs Baguette on a simulator "
                        + "or an iPhone, and scrcpy on Android.",
                    properties: ["device": Schema.device,
                                 "from_x": point, "from_y": pointY, "to_x": point, "to_y": pointY,
                                 "distance": Schema.integer("Pixels between the fingers. Default: an eighth of the screen's width."),
                                 "angle_degrees": Schema.number("The direction of the line between the fingers: 0 puts them side by side, "
                                    + "90 one above the other. Default 0."),
                                 "duration_ms": Schema.integer("How long the drag takes. Default 400.")],
                    required: ["from_x", "from_y", "to_x", "to_y"]) { arguments in
                let device = try await device(arguments)
                let size = try await screen.size(of: device)
                let from = CGPoint(x: try arguments.int("from_x"), y: try arguments.int("from_y"))
                let to = CGPoint(x: try arguments.int("to_x"), y: try arguments.int("to_y"))
                let distance = Double(try arguments.optionalInt("distance") ?? size.width / 8)
                let gesture = TwoFingerGesture(centre: (from, to), distance: (distance, distance),
                                               angle: try arguments.optionalDouble("angle_degrees") ?? 0)
                let duration = Duration.milliseconds(min(max(try arguments.optionalInt("duration_ms") ?? 400, 100), 5000))
                try await Self.checkFingers(gesture, in: size, device: device)
                try await input.twoFingers(device, gesture, duration: duration)
                return .text("Swiped two fingers (\(Int(from.x)), \(Int(from.y))) to (\(Int(to.x)), \(Int(to.y))), \(Int(distance)) px apart, on \(device.name).")
            },
            MCPTool(name: "type_text",
                    description: "Types text into the field that has the focus: tap the field first. Android takes ASCII only. On a real iPhone the text "
                        + "is pasted (it is put on the phone's pasteboard and Paste is tapped in the field's menu): it takes several seconds, "
                        + "the field has to have the focus, and the phone may ask to allow the paste.",
                    properties: ["device": Schema.device, "text": Schema.string("What to type.")],
                    required: ["text"]) { arguments in
                let device = try await device(arguments)
                let text = try arguments.string("text")
                try await input.type(device, text: text)
                return .text("Typed \(text.count) characters on \(device.name).")
            },
            MCPTool(name: "press_key",
                    description: "Presses a key or a hardware button: home, back (Android only), app_switcher, lock, volume_up, "
                        + "volume_down, enter, backspace, tab, escape, or an arrow.",
                    properties: ["device": Schema.device,
                                 "key": Schema.string("The key.", options: DeviceKey.allCases.map(\.rawValue))],
                    required: ["key"]) { arguments in
                let device = try await device(arguments)
                let name = try arguments.string("key")
                guard let key = DeviceKey(rawValue: name) else {
                    throw MCPToolError("Unknown key “\(name)”. Use one of: " + DeviceKey.allCases.map(\.rawValue).joined(separator: ", "))
                }
                try await input.press(device, key: key)
                return .text("Pressed \(name) on \(device.name).")
            },
            MCPTool(name: "rotate",
                    description: "Turns the device's screen a quarter turn. A simulator needs Baguette for this. Not for a real iPhone: it stays as its "
                        + "sensors hold it, so it is turned by hand.",
                    properties: ["device": Schema.device,
                                 "direction": Schema.string("Default clockwise.", options: ["clockwise", "counterclockwise"])]) { arguments in
                let device = try await device(arguments)
                let clockwise = try arguments.optionalString("direction") != "counterclockwise"
                let result = try await perform(clockwise ? .rotate : .rotateLeft, on: device, ok: "Rotated \(device.name).")
                // the screen has another size now: the next picture or tree measures it
                screen.geometry.forget(device)
                return result
            }
        ]
    }

    /// A tap outside the screen reaches nothing, and a model that read the wrong picture should be told.
    /// Both fingers have to start and end on the screen, and be apart.
    static func checkFingers(_ gesture: TwoFingerGesture, in size: ScreenSize, device: Device) async throws {
        for pair in [gesture.start, gesture.end] {
            for finger in [pair.first, pair.second] {
                guard finger.x >= 0, finger.y >= 0, finger.x < Double(size.width), finger.y < Double(size.height) else {
                    throw MCPToolError("A finger would be at (\(Int(finger.x.rounded())), \(Int(finger.y.rounded()))), outside the screen, which is "
                        + "\(size.width)x\(size.height) px. Move the centre, or use a smaller distance or scale.")
                }
            }
            guard pair.spread(in: CGSize(width: 1, height: 1)) >= TwoFingerGesture.minimumDistance else {
                throw MCPToolError("The fingers would be less than \(Int(TwoFingerGesture.minimumDistance)) px apart: use a bigger distance or scale.")
            }
        }
    }

    private func checkInside(_ device: Device, x: Int, y: Int) async throws {
        let size = try await screen.size(of: device)
        guard (0..<size.width).contains(x), (0..<size.height).contains(y) else {
            throw MCPToolError("(\(x), \(y)) is outside the screen, which is \(size.width)x\(size.height) px. "
                + "Coordinates are pixels of the latest screenshot; the screen may have turned, so take a new one.")
        }
    }

    static func elements(in tree: ScreenTree, label: String?, identifier: String?) -> [ScreenElement] {
        let all = tree.elements.filter { $0.enabled || $0.interactive }
        if let identifier {
            let exact = all.filter { $0.identifier?.caseInsensitiveCompare(identifier) == .orderedSame }
            if !exact.isEmpty { return exact }
            return all.filter { $0.identifier?.localizedCaseInsensitiveContains(identifier) == true }
        }
        guard let label else { return [] }
        let fields: (ScreenElement) -> [String] = { [$0.label, $0.value].compactMap { $0 } }
        let exact = all.filter { element in fields(element).contains { $0.caseInsensitiveCompare(label) == .orderedSame } }
        if !exact.isEmpty { return exact }
        return all.filter { element in fields(element).contains { $0.localizedCaseInsensitiveContains(label) } }
    }

    static func outline(_ tree: ViewTree, query: String?, maxDepth: Int?, hideGone: Bool, limit: Int) -> String {
        func matches(_ node: ViewNode, _ query: String) -> Bool {
            [node.className, node.identifier, node.label, node.value].contains { $0?.localizedCaseInsensitiveContains(query) == true }
        }
        // with a query, a view is listed when it matches or has a view that does
        func wanted(_ node: ViewNode) -> Bool {
            guard let query, !query.isEmpty else { return true }
            return matches(node, query) || node.children.contains(where: wanted)
        }
        var lines: [String] = []
        var total = 0
        func walk(_ node: ViewNode, depth: Int) {
            guard wanted(node), !(hideGone && node.visibility != .visible), maxDepth.map({ depth <= $0 }) ?? true else { return }
            total += 1
            if lines.count < limit {
                var line = String(repeating: "  ", count: depth) + node.shortName
                if let ref = node.ref { line += " @\(ref)" }
                if let label = node.label { line += " “\(label.prefix(60))”" }
                if let value = node.value, value != node.label { line += " value “\(value.prefix(40))”" }
                if let identifier = node.identifier { line += " #\(identifier)" }
                line += " [\(node.x),\(node.y) \(node.width)x\(node.height)]"
                var flags = node.traits
                if node.visibility != .visible { flags.insert(node.visibility.rawValue, at: 0) }
                else if !node.isShown { flags.insert("not shown", at: 0) }
                if !node.enabled { flags.append("disabled") }
                if !flags.isEmpty { line += " (\(flags.joined(separator: ", ")))" }
                lines.append(line)
            }
            for child in node.children { walk(child, depth: depth + 1) }
        }
        for root in tree.roots { walk(root, depth: 0) }
        let kind = tree.source == .viewHierarchy ? "views" : "accessibility elements"
        var header = "screen \(tree.size.width)x\(tree.size.height) px" + (tree.app.map { ", app: \($0)" } ?? "") + ", \(total) \(kind)"
        if tree.source == .accessibility { header += " (roles, no view classes)" }
        if total > lines.count { header += ", first \(lines.count) listed" }
        return clipped(([header] + lines).joined(separator: "\n"))
    }

    static func describe(_ element: ScreenElement) -> String {
        var text = element.role
        if let label = element.label { text += " “\(label.prefix(80))”" }
        if let value = element.value, value != element.label { text += " value “\(value.prefix(60))”" }
        if let identifier = element.identifier { text += " id=\(identifier)" }
        text += " at (\(element.centerX), \(element.centerY))"
        return text
    }

    static func format(_ tree: ScreenTree, query: String?, interactiveOnly: Bool, limit: Int) -> String {
        var elements = tree.elements
        if interactiveOnly { elements = elements.filter(\.interactive) }
        if let query, !query.isEmpty {
            elements = elements.filter { element in
                [element.label, element.value, element.identifier].contains { $0?.localizedCaseInsensitiveContains(query) == true }
            }
        }
        var lines = ["screen \(tree.size.width)x\(tree.size.height) px" + (tree.app.map { ", app: \($0)" } ?? "")
                     + ", \(elements.count) elements"]
        for element in elements.prefix(limit) {
            var line = describe(element) + " size \(element.width)x\(element.height)"
            var flags = element.traits
            if !element.enabled { flags.append("disabled") }
            if element.interactive { flags.append("interactive") }
            if !flags.isEmpty { line += " [\(flags.joined(separator: ", "))]" }
            lines.append(line)
        }
        if tree.elements.isEmpty {
            lines.append("Nothing on this screen tells what it shows: the app draws it itself (a game, a canvas, an e-reader) or is "
                         + "still loading. Use screenshot, and tap by coordinates.")
        }
        if elements.count > limit { lines.append("… \(elements.count - limit) more: narrow with “query”, or raise “limit”.") }
        return clipped(lines.joined(separator: "\n"))
    }
}
