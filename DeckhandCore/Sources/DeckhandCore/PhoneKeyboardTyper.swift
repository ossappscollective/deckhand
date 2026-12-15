import Foundation

/// Types on a real iPhone by touching the keys of its on-screen keyboard. A layer of the keyboard (the letters, the numbers and signs) is
/// read once, two or three seconds, and kept for the burst of typing that follows (`forget` when anything else touches the phone, since
/// the keyboard may be gone). Which layer shows is followed from the touches: the layer key toggles, and the phone goes back to its letters
/// by itself after a space on the numbers. The shift key is looked at again after a sentence's end, where the phone may put it down. A
/// character no layer has is pasted.
public actor PhoneKeyboardTyper {
    public init() {}

    private struct Session {
        var letters: PhoneKeyboardLayout?
        var numbers: PhoneKeyboardLayout?
        var onLetters = true
        var shifted: Bool?
        var readAt: ContinuousClock.Instant

        var layout: PhoneKeyboardLayout? { onLetters ? letters : numbers }
    }

    private var sessions: [String: Session] = [:]
    private var busy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    /// How long a read keyboard is trusted without a touch of someone else's in between.
    private let freshness: Duration = .seconds(30)

    private static let logs = ProcessInfo.processInfo.environment["DECKHAND_PHONE_KEYBOARD_LOG"] != nil
    private static func log(_ message: String) {
        FileHandle.standardError.write(Data(("[phone keyboard] " + message + "\n").utf8))
    }

    public func forget(_ device: Device) { sessions[device.id] = nil }

    /// Reads the keyboard that shows, if there is one and it is not known yet, so that typing does not wait for it.
    public func preload(_ device: Device, session: SimulatorInputSession, screen: DeviceScreen) async throws {
        if busy { return }
        if let known = sessions[device.id], ContinuousClock.now - known.readAt < freshness, known.layout != nil { return }
        sessions[device.id] = nil
        if let read = try await read(device, screen: screen) { sessions[device.id] = read }
    }

    /// Types `text` (`\n` is return, `\u{8}` delete). `paste` is given what the keys cannot type, one character at a time and in order.
    public func type(_ text: String, on device: Device, session input: SimulatorInputSession, screen: DeviceScreen,
                     paste: @Sendable (String) async throws -> Void) async throws {
        // one text at a time, in the order they were given
        if busy { await withCheckedContinuation { waiting.append($0) } } else { busy = true }
        defer { if waiting.isEmpty { busy = false } else { waiting.removeFirst().resume() } }

        var remaining = text
        var switchedFor: Character?
        while !remaining.isEmpty {
            var state = try await current(device, screen: screen)
            guard let layout = state.layout else {
                // the layer that should show has not been seen: look at what shows
                sessions[device.id] = nil
                continue
            }
            let plan = PhoneKeyboard.plan(remaining, layout: layout, shifted: state.shifted)
            if Self.logs {
                Self.log("plan \(plan.touches.map(\.name)) consumed \(plan.consumed) stop \(plan.stop) shifted \(String(describing: plan.shifted)) "
                         + "onLetters \(state.onLetters) upper \(layout.isUppercase)")
            }
            for touch in plan.touches { try await press(touch.key, size: layout.size, session: input) }
            let typed = String(remaining.prefix(plan.consumed))
            remaining = String(remaining.dropFirst(plan.consumed))
            state.shifted = plan.shifted
            if plan.consumed > 0 { switchedFor = nil }
            // after a space the phone goes back to its letters from the numbers, the shift key down when a sentence has ended
            var predicted = false
            if !state.onLetters, plan.touches.contains(where: { $0.name == "space" }) {
                predicted = true
                state.onLetters = true
                state.shifted = typed.dropLast().last.map { ".!?\n".contains($0) } == true ? nil : false
            }
            sessions[device.id] = state
            // the layer it shows now is a guess (the phone goes back to its letters by itself): the next plan decides what is missing
            if predicted { continue }

            switch plan.stop {
            case .done:
                break
            case .lookAgain:
                // the labels of the keys say whether the phone put shift down: read them
                sessions[device.id]?.letters = nil
                if let read = try await read(device, screen: screen) { sessions[device.id] = read }
            case .missing(let character):
                guard switchedFor != character, let more = layout.more else {
                    // neither layer has it: what the keys cannot type is pasted, and the keyboard is looked at again
                    try await paste(String(character))
                    remaining = String(remaining.dropFirst())
                    sessions[device.id] = nil
                    switchedFor = nil
                    continue
                }
                try await press(more, size: layout.size, session: input)
                switchedFor = character
                var next = sessions[device.id] ?? state
                next.onLetters.toggle()
                next.shifted = next.onLetters ? false : next.shifted
                sessions[device.id] = next
                // the other layer is read the first time it is wanted, and not again
                if next.layout == nil, let read = try await read(device, screen: screen) {
                    var merged = read
                    if read.onLetters { merged.numbers = next.numbers } else { merged.letters = next.letters }
                    sessions[device.id] = merged
                }
            }
        }
    }

    /// What is known of the keyboard of `device`, read when it is not known or too old.
    private func current(_ device: Device, screen: DeviceScreen) async throws -> Session {
        if let session = sessions[device.id], ContinuousClock.now - session.readAt < freshness, session.layout != nil { return session }
        sessions[device.id] = nil
        guard let read = try await read(device, screen: screen) else {
            throw MCPToolError("No keyboard is up on \(device.name): tap a text field first.")
        }
        sessions[device.id] = read
        return read
    }

    /// Reads the keyboard that shows. Nil when there is none.
    private func read(_ device: Device, screen: DeviceScreen) async throws -> Session? {
        let tree = try await screen.tree(device)
        guard let layout = PhoneKeyboardLayout(tree: tree) else { return nil }
        var session = Session(onLetters: layout.hasLetters, shifted: layout.hasLetters ? layout.isUppercase : false, readAt: .now)
        if layout.hasLetters { session.letters = layout } else { session.numbers = layout }
        return session
    }

    private func press(_ key: PhoneKeyboardLayout.Key, size: ScreenSize, session: SimulatorInputSession) async throws {
        session.touch(.down, x: Double(key.x), y: Double(key.y), width: Double(size.width), height: Double(size.height))
        try await Task.sleep(for: .milliseconds(30))
        session.touch(.up, x: Double(key.x), y: Double(key.y), width: Double(size.width), height: Double(size.height))
        try await Task.sleep(for: .milliseconds(40))
    }
}
