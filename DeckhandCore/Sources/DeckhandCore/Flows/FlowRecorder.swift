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
    /// When the recording began: the first step has no step before it, and the screen to say what it touched is one read after this.
    private var startedAt: Date
    /// The screen as it was before the finger came, and when it began to be read: what says which element a point is. A read
    /// that began before the step before it ended may be of another screen, so it does not say.
    public var screen: ScreenTree? { reads.last?.tree }
    /// The reads of the screen made lately, each with when it began and when it was over. A tap is told by the last of them that
    /// began after the step before it had settled and was over before the tap began (one that was still going when a tap began may
    /// hold the screen the tap led to). The last of all is often too late for a tap that is told of a moment after it was done.
    private var reads: [(tree: ScreenTree, began: Date, ended: Date)] = []
    private static let readsKept = 24
    /// Taps that came before a read of the screen they were on had finished: the read says what they were, when it does.
    private var pending: [(index: Int, x: Double, y: Double, began: Date, after: Date)] = []
    /// How long a screen takes to settle after a step, and after a swipe (a list flings on), before a read of it can be trusted.
    /// A read of an Android screen waits for it to be still by itself, and takes a second or two, so it needs little.
    public var settleAfterStep: TimeInterval = 0.8
    public var settleAfterSwipe: TimeInterval = 1.6
    /// Whether a pause between steps is written down. A person's pauses are the time a screen took; an AI's are its thinking.
    public var notesPauses = true
    private var finger: (x: Double, y: Double, at: Date)?
    private var lastEnd: Date?
    private var typedAt: Date?
    /// How long a screen takes to settle after the last step: a swipe's list is still moving for a moment.
    private var settle: TimeInterval = 0

    public init(now: @escaping () -> Date = Date.init) {
        self.now = now
        startedAt = now()
    }

    /// The earliest a read of the screen shows the one the next step will be on: after the last step has settled.
    public var readyAt: Date { (lastEnd ?? startedAt).addingTimeInterval(settle) }

    /// Gives a read of the screen, and when it began and was over (now, when they are not said). Taps that were waiting for one take
    /// what it says.
    public mutating func setScreen(_ tree: ScreenTree?, startedAt began: Date? = nil, endedAt ended: Date? = nil) {
        guard let tree else {
            reads = []
            return
        }
        let started = began ?? now()
        let ended = ended ?? now()
        reads.append((tree, started, ended))
        if reads.count > Self.readsKept { reads.removeFirst(reads.count - Self.readsKept) }
        pending.removeAll { entry in
            // a read that was not over before the tap began may be of the screen the tap led to, and so may every read after it
            if ended > entry.began { return true }
            // one that began before the step before it had settled may be of another screen: a later one may do
            guard started >= entry.after else { return false }
            guard steps.indices.contains(entry.index) else { return true }
            let found = Self.target(of: tree, entry.x, entry.y)
            switch steps[entry.index] {
            case .tap(let target) where !target.hasElement && target.x == entry.x && target.y == entry.y:
                steps[entry.index] = .tap(found)
            case .longPress(let target) where !target.hasElement && target.x == entry.x && target.y == entry.y:
                steps[entry.index] = .longPress(found)
            default: break
            }
            return true
        }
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
                add(.longPress(FlowTarget(x: start.x, y: start.y)), began: start.at, at: (start.x, start.y))
            } else {
                add(.tap(FlowTarget(x: start.x, y: start.y)), began: start.at, at: (start.x, start.y))
            }
        }
    }

    /// A gesture that is already whole: what an AI did, or a script.
    /// `began` is when it was done, which is not when it is told of: a screen that was read after is of what it led to.
    public mutating func tap(x: Double, y: Double, hold: TimeInterval = 0, began: Date? = nil) {
        let target = FlowTarget(x: x, y: y)
        add(hold >= Self.longPress ? .longPress(target) : .tap(target), began: began ?? now(), at: (x, y))
    }

    public mutating func swipe(fromX: Double, fromY: Double, toX: Double, toY: Double, duration: TimeInterval, began: Date? = nil) {
        add(.swipe(fromX: fromX, fromY: fromY, toX: toX, toY: toY, durationMs: min(max(Int(duration * 1000), 100), 3000)),
            began: began ?? now())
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
        settle = settleAfterStep
    }

    public mutating func key(_ key: DeviceKey) {
        let time = now()
        // a deleted letter is one that was never typed
        if key == .backspace, case .type(let before)? = steps.last, let typedAt, time.timeIntervalSince(typedAt) <= Self.typingGap {
            let shorter = String(before.dropLast())
            if shorter.isEmpty { steps.removeLast() } else { steps[steps.count - 1] = .type(shorter) }
            self.typedAt = time
            lastEnd = time
            settle = settleAfterStep
            return
        }
        add(.key(key), began: time)
    }

    public mutating func launch(app: String) {
        add(.launch(app: app), began: now())
    }

    /// Takes a step back out: the last one was a mistake.
    /// A call of a tool inside the app, as it went through.
    public mutating func appCall(_ step: FlowStep) {
        add(step, began: now())
    }

    public mutating func removeLast() {
        if !steps.isEmpty { steps.removeLast() }
        pending.removeAll { $0.index >= steps.count }
        typedAt = nil
    }

    public mutating func reset() {
        steps = []
        finger = nil
        lastEnd = nil
        typedAt = nil
        pending = []
        reads = []
        settle = 0
        startedAt = now()
    }

    /// Replaces the steps with those of a flow that was edited, and goes on from there.
    public mutating func replace(_ steps: [FlowStep]) {
        self.steps = steps
        pending = []
        typedAt = nil
    }

    /// What is at a point of a screen, with the point kept where the finger was: only what it said is added.
    static func target(of screen: ScreenTree, _ x: Double, _ y: Double) -> FlowTarget {
        guard screen.size.width > 0, screen.size.height > 0 else { return FlowTarget(x: x, y: y) }
        var found = screen.target(atX: Int(x * Double(screen.size.width)), y: Int(y * Double(screen.size.height)))
        found.x = x
        found.y = y
        return found
    }

    private mutating func add(_ step: FlowStep, began: Date, at point: (x: Double, y: Double)? = nil) {
        let previousEnd = readyAt
        var step = step
        var waiting = false
        if let point {
            // the screen says what was touched only when it was read after the step before, and so shows the screen it was on
            if let read = reads.last(where: { $0.began >= previousEnd && $0.ended <= began }) {
                let target = Self.target(of: read.tree, point.x, point.y)
                switch step {
                case .longPress: step = .longPress(target)
                default: step = .tap(target)
                }
            } else {
                waiting = true
            }
        }
        if notesPauses, let lastEnd {
            let gap = began.timeIntervalSince(lastEnd)
            if gap >= Self.waitAfter, !steps.isEmpty {
                // half seconds: the pause was not exact, and the next screen is waited for, not timed
                let ms = min(Int((gap * 2).rounded()) * 500, Self.longestWait)
                steps.append(.wait(ms: ms))
            }
        }
        steps.append(step)
        if waiting, let point { pending.append((steps.count - 1, point.x, point.y, began, previousEnd)) }
        typedAt = nil
        if case .type = step { typedAt = began }
        lastEnd = now()
        if case .swipe = step { settle = settleAfterSwipe } else { settle = settleAfterStep }
    }
}
