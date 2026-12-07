import Foundation

extension DeckhandMCP {
    func designTools() -> [MCPTool] {
        let point = Schema.integer("Pixels from the left edge of the screenshot.")
        let pointY = Schema.integer("Pixels from the top edge of the screenshot.")
        return [
            MCPTool(name: "display_info",
                    description: "How big the screen is, in pixels and in the points (iOS) or dp (Android) a design is drawn in, and the scale "
                        + "between them, and the safe area: how far content has to stay from each edge (the status bar, the navigation bar or "
                        + "home indicator, a notch or camera hole), with the position of each bar and cutout, for the screen as it is turned now. "
                        + "Use it to turn a measurement in pixels into the unit of the design.",
                    properties: ["device": Schema.device], readOnly: true) { arguments in
                let device = try await device(arguments)
                let metrics = try await screen.metrics(device)
                let unit = metrics.unit
                var text = "\(device.name): \(metrics.size.width) x \(metrics.size.height) px"
                if metrics.scale != 1 {
                    text += ", \(Int((Double(metrics.size.width) / metrics.scale).rounded())) x "
                        + "\(Int((Double(metrics.size.height) / metrics.scale).rounded())) \(unit), scale \(metrics.scaleText) (1 \(unit) = "
                        + "\(metrics.scaleText) px)"
                }
                // what the system keeps: where an app's content has to stay out of
                if let insets = try? await screen.insets(device, landscape: ((try? await screen.size(of: device)).map { $0.width > $0.height }) ?? false) {
                    let safe = insets.safe
                    func say(_ pixels: Double) -> String { metrics.describe(pixels: Int(pixels.rounded())) }
                    text += "\nSafe area (\(insets.source)): top \(say(safe.top)), bottom \(say(safe.bottom)), left \(say(safe.left)), right \(say(safe.right))."
                    for bar in insets.bars {
                        text += "\n\(bar.name): \(say(bar.rect.width)) x \(say(bar.rect.height)) at (\(Int(bar.rect.x)), \(Int(bar.rect.y))) px"
                    }
                    for hole in insets.cutouts {
                        text += "\n\(hole.name): \(say(hole.rect.width)) x \(say(hole.rect.height)) at (\(Int(hole.rect.x)), \(Int(hole.rect.y))) px"
                    }
                }
                return .text(text)
            },
            MCPTool(name: "pick_color",
                    description: "The colour of one pixel of the screen, or of two, read off a picture of the screen as the device made it (not the "
                        + "compressed one screenshot sends), as hex, RGB and HSL. With two points it also says their contrast ratio and what "
                        + "WCAG says of text in them (AA needs 4.5, AAA 7, large text 3).",
                    properties: ["device": Schema.device, "x": point, "y": pointY,
                                 "x2": Schema.integer("A second point, to compare the colour with: pixels from the left."),
                                 "y2": Schema.integer("A second point: pixels from the top.")],
                    required: ["x", "y"], readOnly: true) { arguments in
                let device = try await device(arguments)
                let image = try await screen.pixels(device)
                func read(_ x: Int, _ y: Int) throws -> DesignColor {
                    guard let color = image.color(atX: x, y: y) else {
                        throw MCPToolError("(\(x), \(y)) is outside the screen, which is \(image.width)x\(image.height) px.")
                    }
                    return color
                }
                func describe(_ color: DesignColor, _ x: Int, _ y: Int) -> String {
                    "(\(x), \(y)): \(color.hex)  \(color.rgb)  \(color.hsl)"
                }
                let (x, y) = (try arguments.int("x"), try arguments.int("y"))
                let first = try read(x, y)
                var lines = [describe(first, x, y)]
                if let x2 = try arguments.optionalInt("x2"), let y2 = try arguments.optionalInt("y2") {
                    let second = try read(x2, y2)
                    lines.append(describe(second, x2, y2))
                    let ratio = DesignColor.contrast(first, second)
                    lines.append(String(format: "Contrast %.2f : 1, %@", ratio, DesignColor.grade(forContrast: ratio).rawValue))
                }
                return .text(lines.joined(separator: "\n"))
            },
            MCPTool(name: "measure",
                    description: "The distance between two things on the screen, in pixels and in the unit of the design (pt or dp): between two "
                        + "elements named by their label or id (the gap when they are side by side, the margins when one is inside the other), "
                        + "or the margins of one element to the edges of the screen when only the first is given.",
                    properties: ["device": Schema.device,
                                 "label": Schema.string("The text on the first element, or part of it."),
                                 "id": Schema.string("The identifier of the first element, instead of a label."),
                                 "to_label": Schema.string("The text on the second element."),
                                 "to_id": Schema.string("The identifier of the second element.")],
                    readOnly: true) { arguments in
                let device = try await device(arguments)
                let label = try arguments.optionalString("label"), identifier = try arguments.optionalString("id")
                guard label != nil || identifier != nil else { throw MCPToolError("Give a “label” or an “id” for the first element.") }
                let tree = try await screen.tree(device)
                let metrics = (try? await screen.metrics(device)) ?? DisplayMetrics(size: tree.size, scale: 1, unit: "px")
                func find(_ label: String?, _ identifier: String?, _ which: String) throws -> ScreenElement {
                    guard let found = Self.elements(in: tree, label: label, identifier: identifier).first else {
                        throw MCPToolError("Nothing on the screen matches the \(which) element “\(label ?? identifier ?? "")”. ui_tree shows what is there.")
                    }
                    return found
                }
                func rect(_ element: ScreenElement) -> Redline.Rect {
                    Redline.Rect(x: Double(element.x), y: Double(element.y), width: Double(element.width), height: Double(element.height))
                }
                let first = try find(label, identifier, "first")
                let secondLabel = try arguments.optionalString("to_label"), secondId = try arguments.optionalString("to_id")
                var lines = ["\(Self.describe(first)) is \(metrics.describe(pixels: first.width)) x \(metrics.describe(pixels: first.height))"]
                let target: Redline.Rect
                if secondLabel != nil || secondId != nil {
                    let second = try find(secondLabel, secondId, "second")
                    lines.append("\(Self.describe(second)) is \(metrics.describe(pixels: second.width)) x \(metrics.describe(pixels: second.height))")
                    target = rect(second)
                } else {
                    target = Redline.Rect(x: 0, y: 0, width: Double(tree.size.width), height: Double(tree.size.height))
                }
                let segments = Redline.between(target, rect(first))
                if segments.isEmpty { lines.append("There is no distance to mark: they touch or lie over one another.") }
                for segment in segments {
                    lines.append("\(segment.isHorizontal ? "Across" : "Down"): \(metrics.describe(pixels: Int(segment.length.rounded())))")
                }
                return .text(lines.joined(separator: "\n"))
            }
        ]
    }
}
