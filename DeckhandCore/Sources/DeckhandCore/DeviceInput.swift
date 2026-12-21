import Foundation

/// The keys every device has, by name: what a model asks for, and what each platform calls it.
public enum DeviceKey: String, CaseIterable, Sendable {
    case home, back, appSwitcher = "app_switcher", lock, volumeUp = "volume_up", volumeDown = "volume_down"
    case enter, backspace, tab, escape, up, down, left, right

    /// The key an Android key code is, when it is one of these.
    public init?(androidCode: Int) {
        guard let key = Self.allCases.first(where: { $0.androidCode == androidCode }) else { return nil }
        self = key
    }

    /// The key a simulator's key code (`Enter`, `ArrowUp`) is, when it is one of these.
    public init?(simulatorCode: String) {
        switch simulatorCode {
        case "Enter": self = .enter
        case "Backspace": self = .backspace
        case "Tab": self = .tab
        case "Escape": self = .escape
        case "ArrowUp": self = .up
        case "ArrowDown": self = .down
        case "ArrowLeft": self = .left
        case "ArrowRight": self = .right
        default: return nil
        }
    }

    /// The key a button of a simulator's chrome is.
    public init?(button: SimulatorInputSession.Button) {
        switch button {
        case .home: self = .home
        case .lock: self = .lock
        case .appSwitcher: self = .appSwitcher
        case .volumeUp: self = .volumeUp
        case .volumeDown: self = .volumeDown
        case .action: return nil
        }
    }

    var androidCode: Int {
        switch self {
        case .home: 3
        case .back: 4
        case .appSwitcher: 187
        case .lock: 26
        case .volumeUp: 24
        case .volumeDown: 25
        case .enter: 66
        case .backspace: 67
        case .tab: 61
        case .escape: 111
        case .up: 19
        case .down: 20
        case .left: 21
        case .right: 22
        }
    }
}

/// What went through `DeviceInput`, for whoever records it.
public enum DeviceInputEvent: Sendable {
    /// `began` is when the gesture started, not when it was told of: a screen read after it is of what it led to.
    case tap(x: Int, y: Int, hold: Duration, began: Date)
    case swipe(from: (x: Int, y: Int), to: (x: Int, y: Int), duration: Duration, began: Date)
    case type(String)
    case key(DeviceKey)
}

/// Touch, keys and text for a running device, with no mirror open: `adb shell input` for Android, and Baguette's input
/// process for a simulator or an iPhone on a cable (one for each, kept while it runs, because starting one costs about a second;
/// an iPhone takes touches, and keys when Baguette has them for phones, `SimulatorInputSession.phoneKeys`).
/// Coordinates are screen pixels, the space of `DeviceScreen`'s pictures.
public final class DeviceInput: @unchecked Sendable {
    private let runner: any ShellRunner
    private let locateSDK: @Sendable () -> AndroidSDK?
    private let locateBaguette: @Sendable () -> String?
    private let screen: DeviceScreen
    private let lock = NSLock()
    private var sessions: [String: SimulatorInputSession] = [:]
    private var observer: (@Sendable (Device, DeviceInputEvent) -> Void)?
    private let phoneTyper = PhoneKeyboardTyper()

    /// Told of every tap, swipe, text and key that went through and worked: what a recording of an AI's session is made of.
    public func observe(_ handler: (@Sendable (Device, DeviceInputEvent) -> Void)?) {
        lock.withLock { observer = handler }
    }

    private func noted(_ device: Device, _ event: DeviceInputEvent) {
        lock.withLock { observer }?(device, event)
    }

    public init(runner: any ShellRunner = ProcessShellRunner(), screen: DeviceScreen,
                locateBaguette: @escaping @Sendable () -> String? = { SimulatorInputSession.locate() },
                locateSDK: @escaping @Sendable () -> AndroidSDK?) {
        self.runner = runner
        self.screen = screen
        self.locateBaguette = locateBaguette
        self.locateSDK = locateSDK
    }

    public func tap(_ device: Device, x: Int, y: Int, hold: Duration = .milliseconds(50)) async throws {
        let began = Date()
        switch (device.platform, device.isPhysical) {
        case (.android, _):
            if hold > .milliseconds(200) {
                // `input tap` has no length: a swipe that does not move is a long press
                try await android(device).swipe(from: (x, y), to: (x, y), duration: hold)
            } else {
                try await android(device).tap(x: x, y: y)
            }
        case (.ios, _):
            if device.isPhysical { await phoneTyper.forget(device) }
            try await onSimulator(device) { session, size in
                session.touch(.down, x: Double(x), y: Double(y), width: Double(size.width), height: Double(size.height))
                try await Task.sleep(for: hold)
                session.touch(.up, x: Double(x), y: Double(y), width: Double(size.width), height: Double(size.height))
                try await settle(session)
            }
        }
        noted(device, .tap(x: x, y: y, hold: hold, began: began))
    }

    /// The shortest Android holds before a drag: its own long-press time, which `input draganddrop` waits for, is about 400 ms.
    static let androidMinimumHold = Duration.milliseconds(500)

    /// A finger that moves from one point to another. With a `hold` it presses first and drags after: the long press that moves
    /// an icon, reorders a list or starts a drag and drop. Android holds for the system's long-press time whatever `hold` is
    /// (it only chooses to press first), and a swipe that is slower than that is a long press as well.
    public func swipe(_ device: Device, from: (x: Int, y: Int), to: (x: Int, y: Int), duration: Duration,
                      hold: Duration = .zero) async throws {
        let began = Date()
        switch (device.platform, device.isPhysical) {
        case (.android, _):
            if hold > .zero {
                try await android(device).dragAndDrop(from: from, to: to, duration: max(hold, Self.androidMinimumHold) + duration)
            } else {
                try await android(device).swipe(from: from, to: to, duration: duration)
            }
        case (.ios, _):
            if device.isPhysical { await phoneTyper.forget(device) }
            try await onSimulator(device) { session, size in
                let width = Double(size.width), height = Double(size.height)
                // a drag is a finger that moves: the steps are what scrolling and flicking measure their speed from
                let steps = max(6, min(40, Int(duration / .milliseconds(16))))
                session.touch(.down, x: Double(from.x), y: Double(from.y), width: width, height: height)
                if hold > .zero { try await Task.sleep(for: hold) }
                for step in 1...steps {
                    let fraction = Double(step) / Double(steps)
                    session.touch(.move, x: Double(from.x) + Double(to.x - from.x) * fraction,
                                  y: Double(from.y) + Double(to.y - from.y) * fraction, width: width, height: height)
                    try await Task.sleep(for: duration / steps)
                }
                session.touch(.up, x: Double(to.x), y: Double(to.y), width: width, height: height)
                try await settle(session)
            }
        }
        noted(device, .swipe(from: from, to: to, duration: duration, began: began))
    }

    public func type(_ device: Device, text: String) async throws {
        switch (device.platform, device.isPhysical) {
        case (.android, _):
            guard text.unicodeScalars.allSatisfy({ $0.isASCII }) else {
                throw MCPToolError("Android's input command types ASCII only. Put the text in the field some other way.")
            }
            try await android(device).type(text)
        case (.ios, true):
            let (session, _) = try await simulator(device)
            // the phone's own keyboard through Baguette's HID keys: fast, and no keyboard to read
            if await session.phoneKeys(text) {
                await phoneTyper.forget(device)
                break
            }
            // an older Baguette gives a phone touches only: the text is typed by touching the keys of its keyboard (read once), and
            // what the keys do not have (an emoji, a letter the keyboard lacks) goes through the pasteboard and the Paste of the field's menu
            guard let baguette = locateBaguette() else { throw MissingToolError(.baguette, for: "Typing on an iPhone") }
            let (runner, screen) = (self.runner, self.screen)
            try await phoneTyper.type(text, on: device, session: session, screen: screen, paste: { piece in
                try await PhonePaste.paste(piece, on: device, session: session, screen: screen, runner: runner, baguette: baguette)
            })
        case (.ios, false):
            try await onSimulator(device) { session, _ in
                // Baguette types US-ASCII; anything else goes through the pasteboard
                if text.unicodeScalars.allSatisfy({ $0.isASCII }) { session.type(text) } else { session.paste(text) }
                try await settle(session)
            }
        }
        noted(device, .type(text))
    }

    public func press(_ device: Device, key: DeviceKey) async throws {
        switch (device.platform, device.isPhysical) {
        case (.android, _):
            try await android(device).press(keyCode: key.androidCode)
        case (.ios, true):
            let (session, _) = try await simulator(device)
            let text = key == .enter ? "\n" : "\u{8}"
            if let code = Self.keyCode(of: key), await session.phoneKey(code: code) {
                await phoneTyper.forget(device)
                break
            }
            // without keys of its own, a phone has the keys of its keyboard on the screen: Return and Backspace through them, nothing else
            guard key == .enter || key == .backspace else { throw Self.noKeys }
            let (runner, screen) = (self.runner, self.screen)
            guard let baguette = locateBaguette() else { throw MissingToolError(.baguette, for: "Pressing a key on an iPhone") }
            try await phoneTyper.type(text, on: device, session: session, screen: screen, paste: { piece in
                try await PhonePaste.paste(piece, on: device, session: session, screen: screen, runner: runner, baguette: baguette)
            })
        case (.ios, false):
            guard key != .back else {
                throw MCPToolError("iOS has no Back key. Tap the app's own back button, or swipe in from the left edge.")
            }
            try await onSimulator(device) { session, _ in
                switch key {
                case .home: session.press(.home)
                case .lock: session.press(.lock)
                case .appSwitcher: session.press(.appSwitcher)
                case .volumeUp: session.press(.volumeUp)
                case .volumeDown: session.press(.volumeDown)
                case .enter: session.key(code: "Enter")
                case .backspace: session.key(code: "Backspace")
                case .tab: session.key(code: "Tab")
                case .escape: session.key(code: "Escape")
                case .up: session.key(code: "ArrowUp")
                case .down: session.key(code: "ArrowDown")
                case .left: session.key(code: "ArrowLeft")
                case .right: session.key(code: "ArrowRight")
                case .back: break
                }
                try await settle(session)
            }
        }
        noted(device, .key(key))
    }

    /// Ends the input process of a device, or of all of them (when Deckhand quits).
    public func stop(_ device: Device? = nil) {
        if let device, device.isPhysical { Task { await InputSessionPool.shared.end(device.id) } }
        let ended = lock.withLock { () -> [SimulatorInputSession] in
            guard let device else {
                defer { sessions = [:] }
                return Array(sessions.values)
            }
            return sessions.removeValue(forKey: device.id).map { [$0] } ?? []
        }
        ended.forEach { $0.stop() }
    }

    /// The W3C `KeyboardEvent.code` of a key a keyboard has (not the phone's own buttons).
    private static func keyCode(of key: DeviceKey) -> String? {
        switch key {
        case .enter: "Enter"
        case .backspace: "Backspace"
        case .tab: "Tab"
        case .escape: "Escape"
        case .up: "ArrowUp"
        case .down: "ArrowDown"
        case .left: "ArrowLeft"
        case .right: "ArrowRight"
        case .home, .back, .lock, .appSwitcher, .volumeUp, .volumeDown: nil
        }
    }

    private static let noKeys = MCPToolError(
        "This Baguette gives a real iPhone or iPad touches only: no keys or buttons from the Mac, except Return and Backspace, which "
        + "touch the on-screen keyboard (it has to be up), and type_text works the same way. A Baguette with keys for phones "
        + "(see Deckhand's guide) types as a keyboard does, with Tab, Escape and the arrows too.")

    private func android(_ device: Device) throws -> AndroidInput {
        guard let sdk = locateSDK() else {
            throw ShellError(command: "android", exitCode: 1, stderr: AndroidSDK.notFound)
        }
        guard let serial = device.serial else {
            throw ShellError(command: "adb", exitCode: 1, stderr: "\(device.name) is not running")
        }
        return AndroidInput(runner: runner, sdk: sdk, serial: serial)
    }

    private func simulator(_ device: Device) async throws -> (SimulatorInputSession, ScreenSize) {
        guard let baguette = locateBaguette() else { throw MissingToolError(.baguette, for: "Touching a simulator or an iPhone") }
        let size = try await screen.size(of: device)
        // a phone has one input process for everything that touches it: the mirror's too
        if device.isPhysical { return (try await InputSessionPool.shared.session(for: device.id, executable: baguette, runner: runner), size) }
        if let session = lock.withLock({ sessions[device.id] }), session.isAlive { return (session, size) }
        let session = SimulatorInputSession(executable: baguette, udid: device.id, runner: runner)
        try await session.start()
        lock.withLock { sessions[device.id] = session }
        return (session, size)
    }

    /// Runs a gesture on a simulator's input process, and when Baguette refuses it, once more on a fresh one. An input process outlives
    /// the boot it was started for (the simulator was restarted from Simulator.app, Xcode or Deckhand's menu): it keeps running, and
    /// answers `{"ok":false}` to everything, for good, because the failure it reports is kept. A phone's process is the pool's, and is left.
    private func onSimulator(_ device: Device, _ gesture: (SimulatorInputSession, ScreenSize) async throws -> Void) async throws {
        let (session, size) = try await simulator(device)
        do {
            try await gesture(session, size)
        } catch where session.failure != nil && !device.isPhysical {
            stop(device)
            let (fresh, size) = try await simulator(device)
            try await gesture(fresh, size)
        }
    }

    /// Baguette answers each gesture on its own time; a short wait lets the app react before the next call looks.
    private func settle(_ session: SimulatorInputSession) async throws {
        try await Task.sleep(for: .milliseconds(80))
        if let failure = session.failure { throw MCPToolError("The device did not take the input: \(failure)") }
    }
}
