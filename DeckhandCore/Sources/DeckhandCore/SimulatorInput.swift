import Foundation

/// Touch, buttons and keys for an iOS simulator, through Baguette's `baguette input` (it drives the private
/// SimulatorKit HID surface Apple offers no public way to reach). One long-lived process per simulator: starting
/// one costs about a second.
public final class SimulatorInputSession: @unchecked Sendable {
    public enum Phase: String, Sendable { case down, move, up }

    public enum Button: String, Sendable {
        case home, lock
        case appSwitcher = "app-switcher"
        case volumeUp = "volume-up"
        case volumeDown = "volume-down"
        case action
    }

    private let executable: String
    private let udid: String
    private let runner: any ShellRunner
    private let settleAfterHeal: Duration
    private let lock = NSLock()
    private var process: Process?
    private var input: FileHandle?
    private var lastError: String?
    private var touchEdge: String?
    /// One entry for every gesture sent and not yet acknowledged, in order: Baguette answers each with one line. A gesture that
    /// is waited for has the continuation that gets its answer.
    private var unacknowledged: [(id: Int, waiter: CheckedContinuation<Bool, Never>?)] = []
    private var nextAckID = 0
    private var keysAccepted: Bool?

    private static let executablePaths = ["/opt/homebrew/bin/baguette", "/usr/local/bin/baguette"]

    public init(executable: String, udid: String, runner: any ShellRunner = ProcessShellRunner(),
                settleAfterHeal: Duration = .seconds(4)) {
        self.executable = executable
        self.udid = udid
        self.runner = runner
        self.settleAfterHeal = settleAfterHeal
    }

    /// Where Baguette is: `DECKHAND_BAGUETTE` (a build of it that is not installed) first, then Homebrew's.
    public static func locate(environment: [String: String] = ProcessInfo.processInfo.environment,
                              exists: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }) -> String? {
        if let path = environment["DECKHAND_BAGUETTE"], exists(path) { return path }
        return executablePaths.first(where: exists)
    }

    /// True when Xcode 27's Device Hub has attached to the simulator: input then reports success and lands nowhere.
    public func isInputShadowed() async -> Bool {
        let output = try? await runner.run("/usr/bin/xcrun", ["simctl", "spawn", udid, "notifyutil", "-g",
                                                              "com.apple.coredevice.dtuhidd.active"])
        return output?.split(separator: " ").last.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) == "1" } ?? false
    }

    /// Starts the input process, first reclaiming the input surface when Device Hub shadows it
    /// (that restarts SpringBoard, which `baguette boot` does as well).
    public func start() async throws {
        if await isInputShadowed() {
            try await runner.run(executable, ["heal", "--udid", udid])
            // SpringBoard is restarting: touches sent before it is back are dropped
            try await Task.sleep(for: settleAfterHeal)
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["input", "--udid", udid]
        // How an iPhone reads the keys Baguette sends it (`PhoneKeyboardLayout`)
        var environment = ProcessInfo.processInfo.environment
        environment["BAGUETTE_PHONE_KEYBOARD"] = PhoneKeyboardSetting.current.baguetteName
        process.environment = environment
        let stdin = Pipe()
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
        stdout.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil } else { self?.noteAcks(data) }
        }
        stderr.fileHandleForReading.readabilityHandler = { handle in
            if handle.availableData.isEmpty { handle.readabilityHandler = nil }
        }
        try process.run()
        ChildProcesses.shared.track(process)
        lock.withLock {
            self.process = process
            input = stdin.fileHandleForWriting
        }
    }

    public func stop() {
        let (process, input) = lock.withLock { (self.process, self.input) }
        try? input?.close()
        if let process, process.isRunning { process.terminate() }
        if let process { ChildProcesses.shared.untrack(process) }
        lock.withLock {
            self.process = nil
            self.input = nil
        }
    }

    /// Whether the input process is still there to take gestures: it ends when the simulator shuts down.
    public var isAlive: Bool { lock.withLock { process?.isRunning ?? false } }

    /// The last failure Baguette reported for a gesture, if any.
    public var failure: String? { lock.withLock { lastError } }

    // MARK: Input

    /// Coordinates may be in any unit as long as `width` and `height` use the same one.
    public func touch(_ phase: Phase, x: Double, y: Double, width: Double, height: Double) {
        var message: [String: Any] = ["type": "touch1-\(phase.rawValue)", "x": x, "y": y, "width": width, "height": height]
        // a touch that starts in a band along an edge is a system gesture (home indicator, Lock Screen, Notification Center),
        // and Baguette wants the edge on every event of it: with the edge on the first one only, the drag is an ordinary
        // swipe on the app and the home indicator does nothing
        let edge: String? = lock.withLock {
            if phase == .down {
                touchEdge = y >= height * 0.97 ? "bottom" : y <= height * 0.02 ? "top" : nil
            }
            defer { if phase == .up { touchEdge = nil } }
            return touchEdge
        }
        if let edge { message["edge"] = edge }
        send(message)
    }

    /// Two fingers at once, for a pinch, a rotation or a two-finger scroll: both are down, move and lift together.
    public func touch2(_ phase: Phase, first: (x: Double, y: Double), second: (x: Double, y: Double), width: Double, height: Double) {
        send(Self.touch2Message(phase, first: first, second: second, width: width, height: height))
    }

    static func touch2Message(_ phase: Phase, first: (x: Double, y: Double), second: (x: Double, y: Double),
                              width: Double, height: Double) -> [String: Any] {
        ["type": "touch2-\(phase.rawValue)", "x1": first.x, "y1": first.y, "x2": second.x, "y2": second.y,
         "width": width, "height": height]
    }

    public func press(_ button: Button) {
        send(["type": "button", "button": button.rawValue])
    }

    public func key(code: String, modifiers: [String] = []) {
        var message: [String: Any] = ["type": "key", "code": code]
        if !modifiers.isEmpty { message["modifiers"] = modifiers }
        send(message)
    }

    /// Printable US-ASCII; anything else belongs in `paste`.
    public func type(_ text: String) {
        send(["type": "type", "text": text])
    }

    /// Whether this Baguette has keys for the phone: nil until one was tried.
    public var phoneKeysAccepted: Bool? { lock.withLock { keysAccepted } }

    /// Types on a real iPhone's keyboard through Baguette (`text` is printable US-ASCII, or one Return `"\n"` or Backspace
    /// `"\u{8}"`), and says whether the phone took it: an older Baguette gives a phone touches only and answers that it can't
    /// do keys, and the caller touches the on-screen keyboard instead. Only the first answer is waited for.
    public func phoneKeys(_ text: String) async -> Bool {
        switch text {
        case "\n": return await phoneKey(code: "Enter")
        case "\u{8}": return await phoneKey(code: "Backspace")
        default:
            guard SimulatorKeyMap.isTypable(text) else { return false }
            return await sendToPhone(["type": "type", "text": text])
        }
    }

    /// One key of a real iPhone's keyboard by its W3C `KeyboardEvent.code` (`Enter`, `Tab`, `ArrowUp`…), under the same terms as `phoneKeys`.
    /// `modifiers` (`shift`, `option`, `command`) are held around it: Shift with an arrow selects, Option moves by a word, Command to
    /// the start or end of the line.
    public func phoneKey(code: String, modifiers: [String] = []) async -> Bool {
        var message: [String: Any] = ["type": "key", "code": code]
        if !modifiers.isEmpty { message["modifiers"] = modifiers }
        return await sendToPhone(message)
    }

    private func sendToPhone(_ message: [String: Any]) async -> Bool {
        if lock.withLock({ keysAccepted }) == false { return false }
        if lock.withLock({ keysAccepted }) == true {
            send(message)
            return true
        }
        let accepted = await sendAwaitingAnswer(message, upTo: .seconds(5))
        lock.withLock { keysAccepted = accepted }
        return accepted
    }

    /// Sends a gesture and waits for the answer to it, false when Baguette refuses it or does not answer in time.
    func sendAwaitingAnswer(_ message: [String: Any], upTo limit: Duration) async -> Bool {
        guard let data = encode(message), let input = lock.withLock({ input }) else { return false }
        let id = lock.withLock { () -> Int in nextAckID += 1; return nextAckID }
        return await withCheckedContinuation { continuation in
            lock.withLock { unacknowledged.append((id, continuation)) }
            Task { [weak self] in
                try? await Task.sleep(for: limit)
                self?.giveUpWaiting(for: id)
            }
            try? input.write(contentsOf: data)
        }
    }

    private func giveUpWaiting(for id: Int) {
        let waiter = lock.withLock { () -> CheckedContinuation<Bool, Never>? in
            guard let index = unacknowledged.firstIndex(where: { $0.id == id }), let waiter = unacknowledged[index].waiter else { return nil }
            unacknowledged[index].waiter = nil
            return waiter
        }
        waiter?.resume(returning: false)
    }

    /// Puts any unicode on the simulator's pasteboard and presses Cmd+V.
    public func paste(_ text: String) {
        send(["type": "paste", "text": text])
    }

    /// Copies the focused field's selection to the Mac clipboard.
    public func copy() {
        send(["type": "copy"])
    }

    func encode(_ message: [String: Any]) -> Data? {
        guard var data = try? JSONSerialization.data(withJSONObject: message, options: [.sortedKeys]) else { return nil }
        data.append(0x0a)
        return data
    }

    private func send(_ message: [String: Any]) {
        guard let data = encode(message), let input = lock.withLock({ input }) else { return }
        let id = lock.withLock { () -> Int in nextAckID += 1; return nextAckID }
        lock.withLock { unacknowledged.append((id, nil)) }
        try? input.write(contentsOf: data)
    }

    private func noteAcks(_ data: Data) {
        for line in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline) {
            let ok = !line.contains("\"ok\":false")
            if !ok { lock.withLock { lastError = String(line) } }
            let answered = lock.withLock { () -> CheckedContinuation<Bool, Never>? in
                unacknowledged.isEmpty ? nil : unacknowledged.removeFirst().waiter
            }
            answered?.resume(returning: ok)
        }
    }
}

/// W3C `KeyboardEvent.code` names for the Mac keys that are not plain text.
public enum SimulatorKeyMap {
    public static let special: [UInt16: String] = [
        36: "Enter", 76: "Enter", 51: "Backspace", 117: "Delete", 48: "Tab", 53: "Escape",
        123: "ArrowLeft", 124: "ArrowRight", 125: "ArrowDown", 126: "ArrowUp"
    ]

    /// Letters that Cmd turns into an edit shortcut the simulator should receive as keystrokes.
    public static func shortcutCode(for character: String) -> String? {
        guard character.count == 1, let scalar = character.unicodeScalars.first,
              ("a"..."z").contains(Character(scalar)) else { return nil }
        return "Key" + character.uppercased()
    }

    /// True when `type` can send it; everything else is pasted.
    public static func isTypable(_ text: String) -> Bool {
        !text.isEmpty && text.unicodeScalars.allSatisfy { $0.isASCII && $0.value >= 32 && $0.value != 127 }
    }
}
