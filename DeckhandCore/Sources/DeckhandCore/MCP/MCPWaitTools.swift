import Foundation

extension DeckhandMCP {
    func waitTools() -> [MCPTool] {
        [
            MCPTool(name: "wait_for_element",
                    description: "Waits until an element is on the screen (or, with state absent, until it is gone), looking every half second, "
                        + "and says how long it took. With timeout_seconds 0 it looks once, which makes it an assertion. Matches by label, "
                        + "text or identifier like tap_element. Prefer it to guessing how long a screen takes to load.",
                    properties: ["device": Schema.device,
                                 "label": Schema.string("The text on the element, or part of it. Case does not matter."),
                                 "id": Schema.string("The identifier (Android resource id, iOS accessibility identifier) instead of a label."),
                                 "state": Schema.string("present (default) or absent.", options: ["present", "absent"]),
                                 "timeout_seconds": Schema.integer("How long to wait. Default 10, at most 120; 0 looks once.")],
                    readOnly: true) { arguments in
                let device = try await device(arguments)
                let label = try arguments.optionalString("label"), identifier = try arguments.optionalString("id")
                guard label != nil || identifier != nil else { throw MCPToolError("Give a “label” or an “id”.") }
                let wantsPresent = try arguments.optionalString("state") != "absent"
                let timeout = Duration.seconds(min(max(try arguments.optionalInt("timeout_seconds") ?? 10, 0), 120))
                let start = ContinuousClock.now
                var last: ScreenTree?
                while true {
                    let tree = try await screen.tree(device)
                    last = tree
                    let matches = Self.elements(in: tree, label: label, identifier: identifier)
                    let elapsed = Self.seconds(since: start)
                    if wantsPresent, let first = matches.first {
                        return .text("\(Self.describe(first)) is on the screen" + (matches.count > 1 ? " (\(matches.count) match)" : "") + ", after \(elapsed) s.")
                    }
                    if !wantsPresent, matches.isEmpty { return .text("“\(label ?? identifier ?? "")” is not on the screen, after \(elapsed) s.") }
                    guard ContinuousClock.now - start < timeout else { break }
                    try await Task.sleep(for: .milliseconds(500))
                }
                let seen = (last?.elements.compactMap { $0.label ?? $0.identifier }.prefix(12).joined(separator: ", ")) ?? ""
                throw MCPToolError(wantsPresent
                    ? "“\(label ?? identifier ?? "")” did not appear within \(Int(timeout / .seconds(1))) s. On the screen: \(seen)"
                    : "“\(label ?? identifier ?? "")” was still on the screen after \(Int(timeout / .seconds(1))) s.")
            },
            MCPTool(name: "wait_for_idle",
                    description: "Waits until the screen stops changing (an animation ends, a list has loaded): it takes pictures until two in "
                        + "a row, quiet_ms apart, are the same. A screen with something always moving, such as a video or a spinner, "
                        + "never settles and times out.",
                    properties: ["device": Schema.device,
                                 "quiet_ms": Schema.integer("How long the screen must stay the same. Default 700."),
                                 "timeout_seconds": Schema.integer("Give up after this long. Default 10, at most 60.")],
                    readOnly: true) { arguments in
                let device = try await device(arguments)
                let quiet = Duration.milliseconds(min(max(try arguments.optionalInt("quiet_ms") ?? 700, 100), 10_000))
                let timeout = Duration.seconds(min(max(try arguments.optionalInt("timeout_seconds") ?? 10, 1), 60))
                let start = ContinuousClock.now
                var previous = try await screen.screenshot(device).data
                var stableSince = ContinuousClock.now
                while ContinuousClock.now - start < timeout {
                    try await Task.sleep(for: .milliseconds(250))
                    let current = try await screen.screenshot(device).data
                    if current != previous {
                        previous = current
                        stableSince = ContinuousClock.now
                    } else if ContinuousClock.now - stableSince >= quiet {
                        return .text("The screen of \(device.name) is still, \(Self.seconds(since: start)) s after the call.")
                    }
                }
                throw MCPToolError("The screen of \(device.name) was still changing after \(Int(timeout / .seconds(1))) s.")
            },
            MCPTool(name: "tap_view",
                    description: "Taps the centre of a view by its @address from view_tree, which needs the view inspector (an iOS simulator's "
                        + "app that was started after it was loaded, or an Android app after attach_view_inspector). Exact where a "
                        + "label would match several views.",
                    properties: ["device": Schema.device,
                                 "ref": Schema.string("The view's address, the @0x… after its class in view_tree."),
                                 "hold_ms": Schema.integer("Press and hold this long. Default: a plain tap.")],
                    required: ["ref"]) { arguments in
                let device = try await device(arguments)
                let ref = try arguments.string("ref")
                let tree = try await inspector.tree(for: device)
                guard let node = tree.flattened.first(where: { $0.ref == ref }) else {
                    throw MCPToolError("No view has the address \(ref): the screen changed. view_tree gives the current ones.")
                }
                guard node.isShown else { throw MCPToolError("\(node.shortName) is not shown (\(node.visibility.rawValue)): a touch would reach another view.") }
                try await input.tap(device, x: node.centerX, y: node.centerY, hold: .milliseconds(try arguments.optionalInt("hold_ms") ?? 50))
                return .text("Tapped \(node.shortName) at (\(node.centerX), \(node.centerY)).")
            },
            MCPTool(name: "get_crashes",
                    description: "What the app crashed with lately: the exception or signal and the top of the stack of the thread that "
                        + "crashed. iOS simulator: the crash reports the Mac wrote (since_seconds ago or later). Android: the device's "
                        + "crash buffer (Java and native crashes) and ANRs. Call it when an app disappears or a test fails for no reason.",
                    properties: ["device": Schema.device,
                                 "since_seconds": Schema.integer("iOS: how far back to look. Default 900."),
                                 "limit": Schema.integer("Most crashes to give. Default 5.")],
                    readOnly: true) { arguments in
                let device = try await device(arguments)
                let limit = min(max(try arguments.optionalInt("limit") ?? 5, 1), 30)
                let since = Date().addingTimeInterval(-Double(min(max(try arguments.optionalInt("since_seconds") ?? 900, 10), 86_400)))
                let reports: [CrashReport]
                switch (device.platform, device.isPhysical) {
                case (.ios, false): reports = CrashReports.ios(udid: device.id, since: since, limit: limit)
                case (.ios, true): throw MCPToolError("A real iPhone's crash reports are in Xcode's Devices window.")
                case (.android, _):
                    guard let sdk = locateSDK(), let serial = device.serial else { throw MCPToolError("Android SDK not found — set path in Settings") }
                    async let crashes = try? await runner.run(sdk.adbPath, ["-s", serial, "logcat", "-b", "crash", "-d", "-v", "threadtime", "-t", "600"])
                    async let events = try? await runner.run(sdk.adbPath, ["-s", serial, "shell", "logcat -b events -d -t 2000 | grep am_anr"])
                    reports = Array(CrashReports.android(crashLog: await crashes ?? "", events: await events ?? "").suffix(limit))
                }
                guard !reports.isEmpty else { return .text("No crashes found on \(device.name).") }
                var lines = ["\(reports.count) crash" + (reports.count == 1 ? "" : "es") + " on \(device.name):"]
                for report in reports {
                    let time = report.time.map { $0.formatted(date: .omitted, time: .standard) + "  " } ?? ""
                    lines.append("\\n\(time)\(report.app): \(report.summary.isEmpty ? "crashed" : report.summary)")
                    lines += report.frames.map { "    " + $0 }
                }
                return .text(Self.clipped(lines.joined(separator: "\\n")))
            }
        ]
    }

    static func seconds(since start: ContinuousClock.Instant) -> String {
        let elapsed = ContinuousClock.now - start
        return String(format: "%.1f", Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18)
    }
}
