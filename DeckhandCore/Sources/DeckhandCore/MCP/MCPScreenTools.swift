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
                        + "Baguette (brew install baguette); a real iPhone cannot be read.",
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
                        + "opens a drawer from an edge.",
                    properties: ["device": Schema.device,
                                 "from_x": point, "from_y": pointY, "to_x": point, "to_y": pointY,
                                 "duration_ms": Schema.integer("How long the drag takes. Default 300; longer scrolls slower.")],
                    required: ["from_x", "from_y", "to_x", "to_y"]) { arguments in
                let device = try await device(arguments)
                let from = (x: try arguments.int("from_x"), y: try arguments.int("from_y"))
                let to = (x: try arguments.int("to_x"), y: try arguments.int("to_y"))
                try await checkInside(device, x: from.x, y: from.y)
                let duration = Duration.milliseconds(min(max(try arguments.optionalInt("duration_ms") ?? 300, 50), 5000))
                try await input.swipe(device, from: from, to: to, duration: duration)
                return .text("Swiped (\(from.x), \(from.y)) to (\(to.x), \(to.y)) on \(device.name).")
            },
            MCPTool(name: "type_text",
                    description: "Types text into the field that has the focus: tap the field first. Android takes ASCII only.",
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
                    description: "Turns the device's screen a quarter turn. A simulator needs Baguette for this.",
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
