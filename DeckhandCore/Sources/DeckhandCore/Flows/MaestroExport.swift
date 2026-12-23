import Foundation

/// A flow as a Maestro file (https://maestro.mobile.dev): the same on iOS and Android, run by `maestro test`.
public enum MaestroExport {
    public static func yaml(_ flow: Flow) -> String {
        var lines: [String] = []
        if flow.name.isEmpty == false { lines.append("# \(flow.name.replacingOccurrences(of: "\n", with: " "))") }
        lines.append("appId: \(quoted(flow.app ?? "com.example.app"))" + (flow.app == nil ? "  # the id of the app" : ""))
        lines.append("---")
        // an app that is already open is the one that is tested: the flow starts it, as a test does
        if flow.app != nil, !flow.steps.contains(where: { if case .launch = $0 { true } else { false } }) {
            lines.append("- launchApp")
        }
        for step in flow.steps { lines += command(for: step) }
        return lines.joined(separator: "\n") + "\n"
    }

    static func command(for step: FlowStep) -> [String] {
        switch step {
        case .launch(let app):
            return ["- launchApp:", "    appId: \(quoted(app))"]
        case .tap(let target):
            return pointing("tapOn", target)
        case .longPress(let target):
            return pointing("longPressOn", target)
        case .swipe(let fromX, let fromY, let toX, let toY, let duration):
            return ["- swipe:", "    start: \(percent(fromX)), \(percent(fromY))", "    end: \(percent(toX)), \(percent(toY))",
                    "    duration: \(duration)"]
        case .type(let text):
            return ["- inputText: \(quoted(text))"]
        case .key(let key):
            guard let name = keyName(key) else { return ["# \(key.rawValue) has no Maestro command"] }
            return ["- pressKey: \(name)"]
        case .wait(let ms):
            // Maestro waits for what it needs by itself: until the screen has stopped moving is the nearest to a pause
            return ["- waitForAnimationToEnd:", "    timeout: \(ms)"]
        case .call, .assertCall:
            // a function inside the app: Maestro cannot reach it, so it stays a note for the person who reads the test
            return ["# \(step.summary.replacingOccurrences(of: "\n", with: " ")) (inside the app: no Maestro command)"]
        }
    }

    /// An element when there is one, because it survives a screen that is laid out another way; the point otherwise.
    private static func pointing(_ command: String, _ target: FlowTarget) -> [String] {
        if let id = target.id {
            // Android resource ids come as `com.example:id/login`; the part after the slash is what a test writes
            let short = id.split(separator: "/").last.map(String.init) ?? id
            return ["- \(command):", "    id: \(quoted(escaped(short)))"]
        }
        if let text = target.text {
            return ["- \(command): \(quoted(escaped(text)))"]
        }
        return ["- \(command):", "    point: \(quoted("\(percent(target.x)), \(percent(target.y))"))"]
    }

    /// Maestro reads a text and an id as a regular expression.
    static func escaped(_ text: String) -> String {
        var result = ""
        for character in text {
            if "\\.^$*+?()[]{}|".contains(character) { result.append("\\") }
            result.append(character)
        }
        return result
    }

    /// In single quotes only a quote needs care, and a backslash is itself.
    static func quoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "''").replacingOccurrences(of: "\n", with: " ") + "'"
    }

    private static func percent(_ fraction: Double) -> String {
        "\(min(max(Int((fraction * 100).rounded()), 0), 100))%"
    }

    private static func keyName(_ key: DeviceKey) -> String? {
        switch key {
        case .home: "Home"
        case .back: "Back"
        case .enter: "Enter"
        case .backspace: "Backspace"
        case .lock: "Lock"
        case .volumeUp: "Volume Up"
        case .volumeDown: "Volume Down"
        case .tab: "Tab"
        case .appSwitcher, .escape, .up, .down, .left, .right: nil
        }
    }
}
