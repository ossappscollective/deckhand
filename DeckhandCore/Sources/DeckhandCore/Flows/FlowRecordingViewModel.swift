import Foundation
import Observation

/// A recording of what is done on one device, and the flow that comes of it. The mirror of the window and the tools an AI
/// calls both put what they do here, so a session of either is one list that can be edited, played again and exported.
@MainActor
@Observable
public final class FlowRecordingViewModel {
    public private(set) var device: Device?
    /// `ios` or `android`: what the steps were recorded on, which stays when a saved flow is loaded.
    public private(set) var platform: String?
    public private(set) var isRecording = false
    public private(set) var isPlaying = false
    /// The step being played.
    public private(set) var playing: Int?
    public private(set) var steps: [FlowStep] = []
    public var name = "Recorded flow"
    /// The app the flow is about; the export starts it.
    public var app: String?
    public private(set) var message: String?
    public private(set) var isError = false

    private var recorder = FlowRecorder()
    private var screen: DeviceScreen?
    private var input: DeviceInput?
    private var launch: (@Sendable (String, Device) async throws -> Void)?
    private var callApp: (@Sendable (Device, String, [JSONValue]) async throws -> JSONValue?)?
    private var foreground: (@Sendable (Device) async -> String?)?
    private var reader: AndroidHierarchy?
    /// Whether the screen of an Android device is read through the connected reader (milliseconds) and not `uiautomator dump`.
    private var isFast = false
    private var polling: Task<Void, Never>?
    private var refreshing: Task<Void, Never>?
    private var isReading = false
    private var readsAgain = false
    private var playTask: Task<Void, Never>?

    public init() {}

    /// What recording and playing need: set once by whoever builds the app's services.
    public func attach(screen: DeviceScreen, input: DeviceInput, reader: AndroidHierarchy? = nil,
                       launch: @escaping @Sendable (String, Device) async throws -> Void,
                       callApp: (@Sendable (Device, String, [JSONValue]) async throws -> JSONValue?)? = nil,
                       foreground: @escaping @Sendable (Device) async -> String?) {
        self.callApp = callApp
        self.reader = reader
        self.screen = screen
        self.input = input
        self.launch = launch
        self.foreground = foreground
        // what an AI does through the tools is recorded too
        input.observe { [weak self] device, event in
            Task { @MainActor in await self?.noted(event, on: device) }
        }
    }

    public var flow: Flow {
        Flow(name: name, platform: platform, app: app, steps: steps)
    }

    public var maestro: String { MaestroExport.yaml(flow) }

    public var flowJSON: String { (try? flow.json()).flatMap { String(data: $0, encoding: .utf8) } ?? "{}" }

    // MARK: Recording

    /// Starts a new recording, with nothing in it, of one device.
    public func start(on device: Device, app: String? = nil) {
        stop()
        recorder.reset()
        // an Android read waits for the screen to be still by itself; Baguette's takes it as it is
        recorder.settleAfterStep = device.platform == .android ? 0.3 : 0.8
        recorder.settleAfterSwipe = device.platform == .android ? 0.8 : 1.6
        isFast = false
        steps = []
        self.device = device
        platform = device.platform.rawValue
        self.app = app
        isRecording = true
        message = nil
        Task { [weak self] in
            // the app in front is the one the flow is about, unless one was named
            if app == nil, let foreground = self?.foreground, let front = await foreground(device) {
                guard let self, self.isRecording, self.device?.id == device.id, self.app == nil else { return }
                self.app = front
            }
        }
        Task { [weak self] in await self?.beginReading(device) }
    }

    /// Android is read through a reader that stays connected, when one can be started: the screen then costs milliseconds and is
    /// read four times a second, so a tap finds a read of the screen it was on whatever the pace. Without it, a read costs two
    /// seconds, and a tap that comes sooner than that after the one before has none.
    private func beginReading(_ device: Device) async {
        if device.platform == .android, let reader {
            do {
                try await reader.start(device)
                guard isRecording, self.device?.id == device.id else {
                    reader.stop(device)
                    return
                }
                isFast = true
                recorder.settleAfterStep = 0.6
                recorder.settleAfterSwipe = 1.2
            } catch {
                guard isRecording else { return }
                show("Reading the screen the slow way (\(error)): a tap that follows another within two seconds stays a point.", error: false)
            }
        }
        guard isRecording, self.device?.id == device.id else { return }
        refreshScreen()
    }

    public func stop() {
        isRecording = false
        refreshing?.cancel()
        refreshing = nil
        polling?.cancel()
        polling = nil
        isReading = false
        readsAgain = false
        if isFast, let device { reader?.stop(device) }
        isFast = false
    }

    public func clear() {
        recorder.reset()
        steps = []
        message = nil
    }

    private func accepts(_ device: Device) -> Bool {
        isRecording && !isPlaying && self.device?.id == device.id
    }

    /// The finger of the mirror: fractions of the picture, from its top left.
    public func pointer(_ phase: FlowRecorder.Phase, x: Double, y: Double, on device: Device) {
        guard accepts(device) else { return }
        recorder.pointer(phase, x: x, y: y)
        changed()
    }

    public func typed(_ text: String, on device: Device) {
        guard accepts(device) else { return }
        recorder.type(text)
        changed()
    }

    public func pressed(_ key: DeviceKey, on device: Device) {
        guard accepts(device) else { return }
        recorder.key(key)
        changed()
    }

    /// What went through `DeviceInput`: pixels of the screen, which are given back as fractions of it.
    func noted(_ event: DeviceInputEvent, on device: Device) async {
        guard accepts(device), let screen else { return }
        let size = (try? await screen.size(of: device)) ?? ScreenSize(width: 0, height: 0)
        guard accepts(device) else { return }
        // what is done through the tools is an AI's, whose pauses are not the screen's
        recorder.notesPauses = false
        defer { recorder.notesPauses = true }
        func fraction(_ value: Int, of length: Int) -> Double { length > 0 ? min(max(Double(value) / Double(length), 0), 1) : 0 }
        switch event {
        case .tap(let x, let y, let hold, let began):
            recorder.tap(x: fraction(x, of: size.width), y: fraction(y, of: size.height), hold: hold.seconds, began: began)
        case .swipe(let from, let to, let duration, let began):
            recorder.swipe(fromX: fraction(from.x, of: size.width), fromY: fraction(from.y, of: size.height),
                           toX: fraction(to.x, of: size.width), toY: fraction(to.y, of: size.height), duration: duration.seconds,
                           began: began)
        case .type(let text): recorder.type(text)
        case .key(let key): recorder.key(key)
        }
        changed()
    }

    /// A tool that an assistant called inside the app of the device being recorded, as a step. With `expecting`, a check of its answer.
    public func noteAppCall(tool: String, args: [JSONValue], on device: Device, equals: JSONValue? = nil, contains: String? = nil) {
        guard accepts(device) else { return }
        recorder.notesPauses = false
        defer { recorder.notesPauses = true }
        recorder.appCall(equals != nil || contains != nil
            ? .assertCall(tool: tool, args: args, equals: equals, contains: contains) : .call(tool: tool, args: args))
        changed()
    }

    private func changed() {
        guard recorder.steps != steps else { return }
        let grew = recorder.steps.count > steps.count
        steps = recorder.steps
        // the screen after a step is the one the next is on; letters added to a text are not a new screen
        if grew { refreshScreen() }
    }

    /// Looks at the screen a moment after each step, so that the next tap says what it was on. A read takes a second or two on
    /// Android, and taps come faster: a read in the middle is let finish, not thrown away, and one more follows when it has.
    private func refreshScreen() {
        guard screen != nil, device != nil else { return }
        if isFast {
            startPolling()
            return
        }
        guard !isReading else {
            readsAgain = true
            return
        }
        isReading = true
        refreshing = Task { [weak self] in
            // not before the last step has settled: what is read then is the screen the next step is on
            // (a step that comes while it waits moves the time, so it is looked at again)
            while let ready = self?.recorder.readyAt, ready.timeIntervalSinceNow > 0, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(ready.timeIntervalSinceNow))
            }
            guard let self, !Task.isCancelled, let screen = self.screen, let device = self.device else { return }
            let began = Date()
            let tree = try? await screen.tree(device)
            guard !Task.isCancelled else { return }
            self.isReading = false
            if self.isRecording, let tree {
                self.recorder.setScreen(tree, startedAt: began, endedAt: Date())
                self.steps = self.recorder.steps
            }
            if self.readsAgain, self.isRecording {
                self.readsAgain = false
                self.refreshScreen()
            }
        }
    }

    /// With the reader connected the screen is read all the time, each read with the moment it was made: a tap is told what it was
    /// on by the last read that was made after the step before it and before it. Only reads of the reader count: a slow read says
    /// nothing of the moment it began, and a reader that ended is started again, or given up for the slow way.
    private func startPolling() {
        guard polling == nil else { return }
        polling = Task { [weak self] in
            var failures = 0
            while let self, !Task.isCancelled, self.isRecording, let screen = self.screen, let device = self.device {
                if let reader = self.reader, !reader.isRunning(device) {
                    if (try? await reader.start(device)) == nil {
                        failures += 1
                        if failures >= 3 {
                            self.fallBackToSlowReads()
                            return
                        }
                        try? await Task.sleep(for: .seconds(1))
                        continue
                    }
                }
                let began = Date()
                if let tree = await screen.fastTree(device), !Task.isCancelled {
                    failures = 0
                    self.recorder.setScreen(tree, startedAt: began, endedAt: Date())
                    self.steps = self.recorder.steps
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    /// The reader cannot be kept: from here a read costs two seconds, and the margins are the slow way's.
    private func fallBackToSlowReads() {
        isFast = false
        polling = nil
        recorder.settleAfterStep = 0.3
        recorder.settleAfterSwipe = 0.8
        show("The screen reader stopped and could not be started again: reading the slow way, so a tap that follows another within two seconds stays a point.", error: false)
        refreshScreen()
    }

    // MARK: Editing

    public func remove(at index: Int) {
        guard steps.indices.contains(index) else { return }
        var kept = steps
        kept.remove(at: index)
        replace(kept)
    }

    /// Puts a step where another is now: `destination` is an index of the list as it is, as for a drag in a list.
    public func move(from source: Int, to destination: Int) {
        guard steps.indices.contains(source), destination >= 0, destination <= steps.count else { return }
        var moved = steps
        let step = moved.remove(at: source)
        moved.insert(step, at: destination > source ? destination - 1 : destination)
        replace(moved)
    }

    public func insert(_ step: FlowStep, at index: Int) {
        var changed = steps
        changed.insert(step, at: min(max(index, 0), changed.count))
        replace(changed)
    }

    public func update(_ step: FlowStep, at index: Int) {
        guard steps.indices.contains(index) else { return }
        var changed = steps
        changed[index] = step
        replace(changed)
    }

    private func replace(_ new: [FlowStep]) {
        steps = new
        recorder.replace(new)
    }

    // MARK: Playing

    /// Does the steps again on a device, from a step on.
    public func play(on device: Device, from first: Int = 0) {
        guard !isPlaying, let screen, let input, let launch else { return }
        let steps = steps
        guard !steps.isEmpty else {
            show("Nothing is recorded.", error: true)
            return
        }
        isPlaying = true
        message = nil
        let player = FlowPlayer(input: input, screen: screen, launch: launch, callApp: callApp)
        let opening = opening(for: steps, from: first)
        playTask = Task { [weak self] in
            // elements are looked for on the screen: with the reader that takes no time
            let started = await self?.startReaderForPlaying(device) ?? false
            do {
                if let opening, let self { try await launch(opening, device); try await self.waitUntilInFront(opening, on: device) }
                try await player.play(steps, on: device, from: first) { index in
                    Task { @MainActor in self?.playing = index }
                }
                self?.show("Played \(steps.count - first) steps on \(device.name).", error: false)
            } catch is CancellationError {
                self?.show("Stopped.", error: false)
            } catch {
                self?.show(String(describing: error), error: true)
            }
            if started { self?.reader?.stop(device) }
            self?.isPlaying = false
            self?.playing = nil
        }
    }

    /// Whether the reader was started for a playing: one that is running already is the recording's, and is left to it.
    private func startReaderForPlaying(_ device: Device) async -> Bool {
        guard device.platform == .android, let reader, !reader.isRunning(device) else { return false }
        return (try? await reader.start(device)) != nil
    }

    public func stopPlaying() { playTask?.cancel() }

    /// A flow of an app that does not start it itself is played with the app started, as the exported test does.
    private func opening(for steps: [FlowStep], from first: Int) -> String? {
        guard first == 0, let app, !steps.contains(where: { if case .launch = $0 { true } else { false } }),
              steps.contains(where: \.touchesScreen) else { return nil }
        return app
    }

    /// Waits until `app` is the app in front, as far as two seconds, instead of a fixed second: a flow that starts an app that is
    /// ready sooner does not wait, and one that is slower is carried by the player's own wait for the element it taps.
    private func waitUntilInFront(_ app: String, on device: Device) async throws {
        guard let foreground else {
            try await Task.sleep(for: .seconds(1))
            return
        }
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            guard let front = await foreground(device) else {
                // the device does not say which app is in front: a second, as before
                try await Task.sleep(for: .seconds(1))
                return
            }
            if front == app { return }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    /// Plays and waits for the end, with the same result: what the MCP tool answers with.
    public func playAndWait(on device: Device) async throws -> Int {
        guard let screen, let input, let launch else { throw FlowError.notRecording }
        let steps = steps
        let player = FlowPlayer(input: input, screen: screen, launch: launch, callApp: callApp)
        isPlaying = true
        let started = await startReaderForPlaying(device)
        defer {
            if started { reader?.stop(device) }
            isPlaying = false
            playing = nil
        }
        if let opening = opening(for: steps, from: 0) {
            try await launch(opening, device)
            try await waitUntilInFront(opening, on: device)
        }
        try await player.play(steps, on: device) { index in
            Task { @MainActor in self.playing = index }
        }
        return steps.count
    }

    // MARK: Files

    /// Takes the steps of a flow that was saved, in place of the ones here.
    public func load(_ flow: Flow) {
        stop()
        recorder.reset()
        recorder.replace(flow.steps)
        steps = flow.steps
        name = flow.name
        app = flow.app
        platform = flow.platform
        message = nil
    }

    public func show(_ text: String, error: Bool) {
        message = text
        isError = error
    }
}

extension Duration {
    var seconds: TimeInterval {
        Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}
