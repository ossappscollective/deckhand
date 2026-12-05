import Foundation

extension DeckhandMCP {
    func viewTools() -> [MCPTool] {
        let ref = Schema.string("The view's address, the @0x… after its class in view_tree.")
        return [
            MCPTool(name: "view_tree",
                    description: "The views of the app in front as a tree, indented by depth: each view's class, identifier, text or label "
                        + "where known, position and size in the pixels of the screenshot, and its state (gone, invisible, clickable, "
                        + "focused…). Android: the real views with their classes (androidx.compose.ui.platform.ComposeView, "
                        + "RecyclerView…) from the device's dump, which has no text; attach_view_inspector gives a debuggable app the "
                        + "inspector, and then every view has its text and an @address that view_properties and set_view_property take. "
                        + "Compose and custom-drawn content are one view. iOS simulator: the first call loads Deckhand's "
                        + "inspector into the simulator, and an app has it only after it starts, so relaunch_app the app and ask again "
                        + "for every UIView with its class and an @address that view_properties and set_view_property take; until "
                        + "then you get the accessibility tree, which has few levels and no classes. Use it to learn how a screen is "
                        + "built or why a view is not showing.",
                    properties: ["device": Schema.device,
                                 "query": Schema.string("Only views whose class, identifier or text contains this, with the views around them."),
                                 "max_depth": Schema.integer("Cut the tree at this depth (the window is 0)."),
                                 "hide_gone": Schema.boolean("Leave out views that are gone or invisible, and what is inside them."),
                                 "limit": Schema.integer("Most views to list. Default 300.")],
                    readOnly: true) { arguments in
                let device = try await device(arguments)
                let (tree, note) = try await viewTree(of: device)
                var text = Self.outline(tree, query: try arguments.optionalString("query"),
                                        maxDepth: try arguments.optionalInt("max_depth"),
                                        hideGone: try arguments.bool("hide_gone", default: false),
                                        limit: min(max(try arguments.optionalInt("limit") ?? 300, 1), 3000))
                if let note { text += "\n" + note }
                return .text(Self.clipped(text))
            },
            MCPTool(name: "attach_view_inspector",
                    description: "Android: gives a debuggable app that is running the view inspector, with no change to the app, so that "
                        + "view_tree has every view with its text, and view_properties and set_view_property work on its views. Only "
                        + "a debuggable build can take it (a release build says so). It ends when the app's process does. The "
                        + "app in front is used unless package is given. iOS simulators get theirs when the app starts: use "
                        + "relaunch_app.",
                    properties: ["device": Schema.device,
                                 "package": Schema.string("The app's package name. Default: the app in front.")]) { arguments in
                let device = try await device(arguments)
                guard device.platform == .android else { throw MCPToolError("An iOS simulator's apps load the inspector when they start: relaunch_app the app.") }
                var package = try arguments.optionalString("package")
                if package == nil { package = try await screen.viewTree(device).app }
                guard let package else { throw MCPToolError("No app is in front: give its package name.") }
                try await inspector.attachAndroid(device, package: package)
                return .text("\(package) has the inspector now: view_tree shows its views with their text. It ends when the app quits.")
            },
            MCPTool(name: "accessibility_audit",
                    description: "Checks the screen for what makes an app hard to use with a screen reader or a thumb: controls that can be "
                        + "touched but have no label (so VoiceOver or TalkBack says nothing for them), and touch targets smaller than "
                        + "44 pt (iOS) or 48 dp (Android). Each finding names the view, where it is and, with the inspector, its "
                        + "@address. Labels need the view tree with text: an iOS simulator's accessibility tree or inspector, an Android "
                        + "app with attach_view_inspector (the device's dump has none, and then only sizes are checked).",
                    properties: ["device": Schema.device], readOnly: true) { arguments in
                let device = try await device(arguments)
                let (tree, note) = try await viewTree(of: device)
                let issues = AccessibilityAudit.run(tree, platform: device.platform)
                var lines = ["\(issues.count) issues in \(tree.count) views" + (tree.app.map { " of \($0)" } ?? "")]
                for issue in issues.sorted(by: { $0.severity != $1.severity ? $0.severity > $1.severity : false }) {
                    var line = "[\(issue.severity.rawValue)] \(issue.rule.title): \(issue.message)"
                    if let node = tree.node(id: issue.nodeId) {
                        line += " at (\(node.centerX), \(node.centerY))"
                        if let identifier = node.identifier { line += " #\(identifier)" }
                        if let ref = node.ref { line += " @\(ref)" }
                    }
                    lines.append(line)
                }
                if let note { lines.append(note) }
                return .text(Self.clipped(lines.joined(separator: "\n")))
            },
            MCPTool(name: "view_properties",
                    description: "The properties of one view of an iOS simulator's app, from view_tree's @address: hidden, alpha, "
                        + "frame, colours, corner radius, text and so on, with the type of each, the ones that can be changed, and "
                        + "the ones that were changed (edited).",
                    properties: ["device": Schema.device, "ref": ref], required: ["ref"], readOnly: true) { arguments in
                let device = try await device(arguments)
                let properties = try await inspector.properties(ref: try arguments.string("ref"), on: device)
                return .text(Self.format(properties))
            },
            MCPTool(name: "set_view_property",
                    description: "Changes one property of a view of an iOS simulator's app, live and until it is put back: hide a view "
                        + "(key hidden, value true), fade it (alpha 0.3), colour it (backgroundColor “#FF0000” or “#FF000080”), move or "
                        + "resize it (frame [x, y, width, height], in the parent's points), change its text, corner radius, and so on. "
                        + "view_properties lists the keys a view has. The app's own code may set the property again when it redraws.",
                    properties: ["device": Schema.device, "ref": ref,
                                 "key": Schema.string("The property: hidden, alpha, userInteractionEnabled, clipsToBounds, frame, "
                                                      + "backgroundColor, tintColor, cornerRadius, borderWidth, borderColor, enabled, "
                                                      + "text, textColor, fontSize, numberOfLines."),
                                 "value": .object(["description": .string("A boolean, a number, a string (colours are #RRGGBB or "
                                                   + "#RRGGBBAA), an array of four numbers for frame, or null for no colour.")])],
                    required: ["ref", "key", "value"], destructive: false) { arguments in
                let device = try await device(arguments)
                guard let value = arguments.values["value"] else { throw MCPToolError("Missing argument “value”") }
                let properties = try await inspector.set(try arguments.string("key"), to: value, ref: try arguments.string("ref"),
                                                         on: device)
                return .text(Self.format(properties))
            },
            MCPTool(name: "reset_view_properties",
                    description: "Puts back what set_view_property changed: on one view, or on all of them when no ref is given.",
                    properties: ["device": Schema.device, "ref": ref]) { arguments in
                let device = try await device(arguments)
                try await inspector.reset(ref: try arguments.optionalString("ref"), on: device)
                return .text("Put back.")
            }
        ]
    }

    /// The tree to show: from the inspector inside the app when it has one, otherwise what the device gives.
    @MainActor
    private func viewTree(of device: Device) async throws -> (ViewTree, note: String?) {
        await inspector.enable(device)
        var failure: String?
        do {
            return (try await inspector.tree(for: device), nil)
        } catch InspectorError.noApp {
            // the app in front has not got the inspector
        } catch {
            failure = ErrorMessage.friendly(error)
        }
        let tree = try await screen.viewTree(device)
        if let failure { return (tree, "(The app has the inspector, but it failed: \(failure))") }
        guard inspector.isArmed(device) || device.platform == .android else {
            return (tree, "(The inspector could not be loaded: \(inspector.error ?? "unknown reason"))")
        }
        if device.platform == .android {
            return (tree, "(The device's own dump: no text. attach_view_inspector gives a debuggable app the inspector, for every view "
                    + "with its text and to change them.)")
        }
        return (tree, "(Accessibility elements only: this app started before the inspector was loaded. relaunch_app it, then ask again "
                + "for every view with its class.)")
    }

    static func format(_ properties: [ViewProperty]) -> String {
        var lines: [String] = []
        var group = ""
        for property in properties {
            if property.group != group {
                group = property.group
                lines.append("\(group):")
            }
            var line = "  \(property.key) = \(property.value.text)"
            if property.readOnly { line += "  (read only)" }
            else if property.kind != .string { line += "  [\(property.kind.rawValue)]" }
            if let low = property.minimum, let high = property.maximum { line += " \(low)…\(high)" }
            if property.edited { line += "  (changed)" }
            lines.append(line)
        }
        return lines.joined(separator: "\n")
    }
}
