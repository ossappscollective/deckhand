import Foundation

/// Turns what happens on a device into steps: a finger that goes down and up in the same place is a tap, or a press and hold
/// when it stays; one that moves is a swipe. Letters typed one after the other are one text. A pause longer than a moment is
/// a wait, because the screen the next step needs may take that long to come.
public struct FlowRecorder {
    public private(set) var steps: [FlowStep] = []

    /// What a gap is called a wait, and the least and most a wait is.
    public static let waitAfter: TimeInterval = 1.5
    public static let longestWait = 10_000
    /// How long a finger stays for a press and hold, and how far it may move and still be a tap (a fraction of the screen).
    public static let longPress: TimeInterval = 0.6
    public static let slop = 0.025
    /// Typing that goes on after this many seconds is a new text.
    public static let typingGap: TimeInterval = 3

    private let now: () -> Date
    /// The screen as it was before the finger came: what says which element a point is.
    public var screen: ScreenTree?
    /// Whether a pause between steps is written down. A person's pauses are the time a screen took; an AI's are its thinking.
    public var notesPauses = true
    private var finger: (x: Double, y: Double, at: Date)?
    private var lastEnd: Date?
    private var typedAt: Date?

    public init(now: @escaping () -> Date = Date.init) {
        self.now = now
    }

    public enum Phase: Sendable { case down, move, up }

    /// The finger of the mirror, in fractions of the screen.
    public mutating func pointer(_ phase: Phase, x: Double, y: Double) {
        switch phase {
        case .down:
            finger = (x, y, now())
        case .move:
            break
        case .up:
            guard let start = finger else { return }
            finger = nil
            let end = (x: x, y: y)
            let held = now().timeIntervalSince(start.at)
            let distance = max(abs(end.x - start.x), abs(end.y - start.y))
            if distance > Self.slop {
                add(.swipe(fromX: start.x, fromY: start.y, toX: end.x, toY: end.y,
                           durationMs: min(max(Int(held * 1000), 100), 3000)), began: start.at)
            } else if held >= Self.longPress {
                add(.longPress(target(start.x, start.y)), began: start.at)
            } else {
                add(.tap(target(start.x, start.y)), began: start.at)
            }
        }
    }

    /// A gesture that is already whole: what an AI did, or a script.
    public mutating func tap(x: Double, y: Double, hold: TimeInterval = 0) {
        let began = now()
        add(hold >= Self.longPress ? .longPress(target(x, y)) : .tap(target(x, y)), began: began)
    }

    public mutating func swipe(fromX: Double, fromY: Double, toX: Double, toY: Double, duration: TimeInterval) {
        add(.swipe(fromX: fromX, fromY: fromY, toX: toX, toY: toY, durationMs: min(max(Int(duration * 1000), 100), 3000)),
            began: now())
    }

    public mutating func type(_ text: String) {
        guard !text.isEmpty else { return }
        let time = now()
        if case .type(let before)? = steps.last, let typedAt, time.timeIntervalSince(typedAt) <= Self.typingGap {
            steps[steps.count - 1] = .type(before + text)
        } else {
            add(.type(text), began: time)
        }
        typedAt = time
        lastEnd = time
    }

    public mutating func key(_ key: DeviceKey) {
        let time = now()
        // a deleted letter is one that was never typed
        if key == .backspace, case .type(let before)? = steps.last, let typedAt, time.timeIntervalSince(typedAt) <= Self.typingGap {
            let shorter = String(before.dropLast())
            if shorter.isEmpty { steps.removeLast() } else { steps[steps.count - 1] = .type(shorter) }
            self.typedAt = time
            lastEnd = time
            return
        }
        add(.key(key), began: time)
    }

    public mutating func launch(app: String) {
        add(.launch(app: app), began: now())
    }

    /// Takes a step back out: the last one was a mistake.
    public mutating func removeLast() {
        if !steps.isEmpty { steps.removeLast() }
        typedAt = nil
    }

    public mutating func reset() {
        steps = []
        finger = nil
        lastEnd = nil
        typedAt = nil
    }

    /// Replaces the steps with those of a flow that was edited, and goes on from there.
    public mutating func replace(_ steps: [FlowStep]) {
        self.steps = steps
        typedAt = nil
    }

    private func target(_ x: Double, _ y: Double) -> FlowTarget {
        guard let screen, screen.size.width > 0, screen.size.height > 0 else { return FlowTarget(x: x, y: y) }
        var found = screen.target(atX: Int(x * Double(screen.size.width)), y: Int(y * Double(screen.size.height)))
        // the point stays where the finger was: only what it said is added
        found.x = x
        found.y = y
        return found
    }

    private mutating func add(_ step: FlowStep, began: Date) {
        if notesPauses, let lastEnd {
            let gap = began.timeIntervalSince(lastEnd)
            if gap >= Self.waitAfter, !steps.isEmpty {
                // half seconds: the pause was not exact, and the next screen is waited for, not timed
                let ms = min(Int((gap * 2).rounded()) * 500, Self.longestWait)
                steps.append(.wait(ms: ms))
            }
        }
        steps.append(step)
        typedAt = nil
        if case .type = step { typedAt = began }
        lastEnd = now()
    }
}
