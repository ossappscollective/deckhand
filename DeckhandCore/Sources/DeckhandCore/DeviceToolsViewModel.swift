import Foundation
import Observation

@MainActor
@Observable
public final class DeviceToolsViewModel {
    public struct Message: Equatable, Sendable {
        public let text: String
        public let isError: Bool
        /// Set when the failure is a program the user can install.
        public let missingTool: OptionalTool?

        public init(text: String, isError: Bool, missingTool: OptionalTool? = nil) {
            self.text = text
            self.isError = isError
            self.missingTool = missingTool
        }
    }

    public enum AppsState: Equatable, Sendable {
        case idle
        case loading
        case loaded
    }

    public private(set) var apps: [InstalledApp] = []
    public private(set) var appsState: AppsState = .idle
    public private(set) var appsError: String?
    /// What a long action is doing and on which device, for a progress shown over the device.
    public struct Activity: Equatable, Sendable {
        public var deviceId: String
        public var title: String
        public var detail: String?
        /// Finished share of several steps; nil when there is only one and its length is not known.
        public var fraction: Double?
    }
    /// The progress of each device that has one, by device id.
    public private(set) var activities: [String: Activity] = [:]
    /// The result of the last action on each device, by device id.
    public private(set) var messages: [String: Message] = [:]
    /// The latest result of any device, or of an action on several.
    public private(set) var message: Message?
    /// How many actions are running on each device.
    private var working: [String: Int] = [:]
    /// Called after a device was rotated, so a mirror that does not follow the rotation by itself can restart.
    public var didRotate: ((Device, _ clockwise: Bool) -> Void)?
    /// Called with the file of a screenshot taken by `screenshotToCorner`, in place of showing it in the Finder.
    public var onScreenshotCaptured: ((String) -> Void)?
    private var screenshotToCorner = false
    private var orientations: [String: SimulatorOrientation] = [:]
    /// The devices whose mirror draws a dot where it is touched, for recordings. On Android the system's own touches are on too.
    public private(set) var tapsShown: Set<String> = []

    public func showsTaps(on device: Device) -> Bool { tapsShown.contains(device.id) }

    private func setTapsShown(_ enabled: Bool, on device: Device) -> String {
        if enabled { tapsShown.insert(device.id) } else { tapsShown.remove(device.id) }
        return enabled ? "Showing taps" : "Taps hidden"
    }

    /// How a simulator is held, as far as Deckhand knows: it cannot be asked.
    public func orientation(of device: Device) -> SimulatorOrientation { orientations[device.id] ?? .portrait }
    public private(set) var recordings: [String: String] = [:]
    private var recordingStarts: [String: Date] = [:]

    private let runner: any ShellRunner
    private let locateSDK: @Sendable () -> AndroidSDK?
    private let helperAPK: @Sendable () -> String?
    private let captureDirectory: @Sendable () -> String
    private let terminalApp: @Sendable () -> TerminalApp
    private let recordingFormat: @Sendable () -> RecordingFormat
    private let makesGIF: @Sendable () -> Bool
    private let converter: VideoConverter
    private let finalizeDelay: Duration
    private var includeSystemApps = false
    private let locateBaguette: @Sendable () -> String?
    /// Where the program that reads the names of an Android's apps is carried.
    private let androidInspector: AndroidInspector?
    private let keepAwakeService: KeepAwake
    private let keepAwakeInterval: @Sendable () -> Duration
    private let keepAwakeDuration: @Sendable () -> Duration
    /// Presses a key (a W3C `KeyboardEvent.code`) on a phone, and says whether the phone took it.
    private let press: @Sendable (Device, String) async -> Bool
    /// When the hold on each iPhone is up, by device id.
    private var awakeUntil: [String: Date] = [:]

    public init(runner: any ShellRunner = ProcessShellRunner(),
                finalizeDelay: Duration = .seconds(1),
                captureDirectory: @escaping @Sendable () -> String = { NSHomeDirectory() + "/Desktop" },
                terminalApp: @escaping @Sendable () -> TerminalApp = { .terminal },
                recordingFormat: @escaping @Sendable () -> RecordingFormat = { .mp4VeryFast },
                makesGIF: @escaping @Sendable () -> Bool = { false },
                locateFFmpeg: @escaping @Sendable () -> String? = { VideoConverter.locate() },
                helperAPK: @escaping @Sendable () -> String? = { nil },
                locateBaguette: @escaping @Sendable () -> String? = { SimulatorInputSession.locate() },
                keepAwake: KeepAwake = .shared,
                keepAwakeInterval: @escaping @Sendable () -> Duration = { KeepAwakeSetting.interval },
                keepAwakeDuration: @escaping @Sendable () -> Duration = { KeepAwakeSetting.duration },
                press: (@Sendable (Device, String) async -> Bool)? = nil,
                androidInspector: AndroidInspector? = nil,
                locateSDK: @escaping @Sendable () -> AndroidSDK?) {
        self.runner = runner
        self.androidInspector = androidInspector
        self.locateBaguette = locateBaguette
        keepAwakeService = keepAwake
        self.keepAwakeInterval = keepAwakeInterval
        self.keepAwakeDuration = keepAwakeDuration
        // an answer is waited for, and a refusal does not count as the phone having no keys: typing on it goes on
        self.press = press ?? { device, code in
            guard let baguette = locateBaguette(),
                  let session = try? await InputSessionPool.shared.session(for: device.id, executable: baguette, runner: runner)
            else { return false }
            return await session.sendAwaitingAnswer(["type": "key", "code": code], upTo: .seconds(5))
        }
        self.recordingFormat = recordingFormat
        self.makesGIF = makesGIF
        converter = VideoConverter(runner: runner, locate: locateFFmpeg)
        self.finalizeDelay = finalizeDelay
        self.captureDirectory = captureDirectory
        self.terminalApp = terminalApp
        self.helperAPK = helperAPK
        self.locateSDK = locateSDK
    }

    /// Where the last recording of a device was saved: the MP4 when an Android one was converted, and not the WebM it started as.
    public func lastRecording(of device: Device) -> String? { savedRecordings[device.id] }
    private var savedRecordings: [String: String] = [:]

    public func isRecording(_ device: Device) -> Bool {
        recordings[device.id] != nil
    }

    /// When the recording of `device` started, for the clock over its picture.
    public func recordingStart(of device: Device) -> Date? { recordingStarts[device.id] }

    /// Whether anything is running on any device.
    public var isWorking: Bool { !working.isEmpty }

    public func isWorking(on device: Device) -> Bool { working[device.id] != nil }

    /// The accessibility settings that are on for a device now.
    public func accessibility(of device: Device) async -> Set<AccessibilityOption> {
        switch (device.platform, device.isPhysical) {
        case (.ios, false): await SimulatorTools(runner: runner).accessibility(device)
        case (.android, _): await (try? emulatorTools())?.accessibility(device) ?? []
        case (.ios, true): []
        }
    }

    public func activity(for device: Device) -> Activity? { activities[device.id] }

    /// What the last action on `device` said, while it is still worth showing.
    public func message(for device: Device) -> Message? { messages[device.id] }

    private func begin(on device: Device) {
        working[device.id, default: 0] += 1
        messages[device.id] = nil
        message = nil
    }

    private func end(on device: Device) {
        working[device.id] = (working[device.id] ?? 1) > 1 ? (working[device.id] ?? 1) - 1 : nil
        if working[device.id] == nil { activities[device.id] = nil }
    }

    private func say(_ result: Message, on device: Device) {
        messages[device.id] = result
        message = result
    }

    /// Forget everything fetched for the previously inspected device.
    public func reset() {
        apps = []
        appsState = .idle
        appsError = nil
        message = nil
        messages = [:]
        includeSystemApps = false
    }

    public func dismissMessage() {
        message = nil
        messages = [:]
    }

    public func dismissMessage(for device: Device) {
        if let shown = messages.removeValue(forKey: device.id), shown == message { message = nil }
    }

    /// Fetches installed apps. Called only when the user opens the Apps section.
    public func loadApps(for device: Device, includeSystem: Bool? = nil) async {
        if let includeSystem { includeSystemApps = includeSystem }
        appsState = .loading
        appsError = nil
        do {
            apps = try await listApps(device)
        } catch {
            apps = []
            appsError = Self.friendlyMessage(error)
        }
        appsState = .loaded
    }

    public func perform(_ tool: DeviceTool, on device: Device) async {
        guard tool.isSupported(for: device) else {
            say(Message(text: "Not available for \(device.platform == .ios ? "iOS" : "Android")", isError: true), on: device)
            return
        }
        begin(on: device)
        defer { end(on: device) }
        if let title = tool.activityTitle { activities[device.id] = Activity(deviceId: device.id, title: title, detail: device.name, fraction: nil) }
        do {
            if let text = try await run(tool, on: device) { say(Message(text: text, isError: false), on: device) }
            if shouldReloadApps(after: tool) { await loadApps(for: device) }
        } catch {
            say(Self.failure(error), on: device)
        }
    }

    /// Does the same to several devices at once. Each runs on its own, so one that fails does not stop the others;
    /// the result is one message for the group, which names what failed and what was skipped.
    public func perform(_ tool: DeviceTool, on devices: [Device]) async {
        guard devices.count > 1 else {
            if let device = devices.first { await perform(tool, on: device) }
            return
        }
        let capable = devices.filter { tool.isSupported(for: $0) && tool.fits($0) }
        let skipped = devices.filter { !(tool.isSupported(for: $0) && tool.fits($0)) }
        guard !capable.isEmpty else {
            message = Message(text: "Not available for \(Self.names(skipped))", isError: true)
            return
        }
        // tasks started here stay on the main actor, and run side by side while their commands wait
        let running = capable.map { device in Task { await perform(tool, on: device) } }
        for task in running { await task.value }
        message = Self.summary(of: capable.map { ($0, messages[$0.id]) }, skipped: skipped)
    }

    private static func names(_ devices: [Device]) -> String { devices.map(\.name).joined(separator: ", ") }

    /// One message for what several devices said: the same text with the number of devices when they all agree and
    /// succeeded, otherwise how many worked and why the others did not.
    static func summary(of results: [(device: Device, message: Message?)], skipped: [Device]) -> Message {
        let failed = results.filter { $0.message?.isError == true }
        let skippedNote = skipped.isEmpty ? "" : " · skipped \(names(skipped))"
        guard failed.isEmpty else {
            let first = failed[0]
            let more = failed.count > 1 ? " (+\(failed.count - 1) more)" : ""
            let reason = first.message?.text ?? "failed"
            return Message(text: "\(results.count - failed.count) of \(results.count) · \(first.device.name): \(reason)\(more)\(skippedNote)",
                           isError: true, missingTool: first.message?.missingTool)
        }
        let texts = Set(results.compactMap { $0.message?.text })
        if texts.count == 1, results.allSatisfy({ $0.message != nil }), let text = texts.first {
            return Message(text: results.count > 1 ? "\(text) · \(results.count) devices\(skippedNote)" : text + skippedNote, isError: false)
        }
        return Message(text: "Done on \(results.count) devices\(skippedNote)", isError: false)
    }

    /// Handles files dropped on a device: installs apps, adds media, copies everything else.
    public func drop(_ paths: [String], on device: Device) async {
        guard !paths.isEmpty else { return }
        begin(on: device)
        defer { end(on: device) }
        var done = 0
        var failures: [String] = []
        for (index, path) in paths.enumerated() {
            let name = (path as NSString).lastPathComponent
            let tool: DeviceTool
            switch FileDrop.action(for: path, on: device) {
            case .install: tool = .install(path)
            case .push: tool = .pushFile(path)
            case .copyToFiles: tool = .copyToFiles(path)
            case .addMedia: tool = .addMedia(path)
            case .unsupported(let reason):
                failures.append("\(name): \(reason)")
                continue
            }
            let several = paths.count > 1
            activities[device.id] = Activity(deviceId: device.id, title: tool.activityTitle ?? "Copying \(name)",
                                             detail: several ? "\(device.name) · file \(index + 1) of \(paths.count)" : device.name,
                                             fraction: several ? Double(index) / Double(paths.count) : nil)
            do {
                _ = try await run(tool, on: device)
                done += 1
            } catch {
                failures.append("\(name): \(Self.friendlyMessage(error))")
            }
        }
        if appsState == .loaded, done > 0 { await loadApps(for: device) }
        if let failure = failures.first {
            say(Message(text: failures.count > 1 ? "\(failure) (+\(failures.count - 1) more)" : failure, isError: true), on: device)
        } else {
            say(Message(text: done == 1 ? "Dropped 1 file" : "Dropped \(done) files", isError: false), on: device)
        }
    }

    private func shouldReloadApps(after tool: DeviceTool) -> Bool {
        switch tool {
        case .uninstall: true
        case .install: appsState == .loaded
        default: false
        }
    }

    private func run(_ tool: DeviceTool, on device: Device) async throws -> String? {
        switch (device.platform, device.isPhysical) {
        case (.ios, true): try await runPhysicalIOS(tool, on: device)
        case (.ios, false): try await runIOS(tool, on: device)
        case (.android, _): try await runAndroid(tool, on: device)
        }
    }

    private func listApps(_ device: Device) async throws -> [InstalledApp] {
        switch (device.platform, device.isPhysical) {
        case (.ios, true): try await PhysicalIOSTools(runner: runner).listApps(device, includeSystem: includeSystemApps)
        case (.ios, false): try await SimulatorTools(runner: runner).listApps(device, includeSystem: includeSystemApps)
        case (.android, _): try await emulatorTools().listApps(device, includeSystem: includeSystemApps)
        }
    }

    private func runIOS(_ tool: DeviceTool, on device: Device) async throws -> String? {
        var tools = SimulatorTools(runner: runner)
        tools.terminal = terminalApp()
        switch tool {
        case .screenshot: return try await finishCapture(try await tools.screenshot(device, directory: screenshotDirectory()))
        case .startRecording: return try await beginRecording(device, path: try await tools.startRecording(device, directory: captureDirectory()))
        case .stopRecording: return try await endRecording(device) { _ in try await tools.stopRecording(device); return nil }
        case .appearance(let dark): try await tools.setAppearance(device, dark: dark); return dark ? "Dark mode on" : "Light mode on"
        case .toggleAppearance: return try await tools.toggleAppearance(device) ? "Dark mode on" : "Light mode on"
        case .textSize(let larger): try await tools.changeTextSize(device, larger: larger); return larger ? "Larger text" : "Smaller text"
        case .openURL(let url): try await tools.openURL(device, url); return "Opened URL"
        case .addMedia(let path): try await tools.addMedia(device, path: path); return "Added \((path as NSString).lastPathComponent)"
        case .copyToFiles(let path):
            try await tools.copyToFiles(device, path: path)
            return "Copied \((path as NSString).lastPathComponent) to Files › On My iPhone"
        case .install(let source): try await tools.install(device, source: source); return "Installed app"
        case .location(let latitude, let longitude): try await tools.setLocation(device, latitude: latitude, longitude: longitude); return "Location set"
        case .clearLocation: try await tools.clearLocation(device); return "Location cleared"
        case .statusBar(let clean): try await tools.setCleanStatusBar(device, clean: clean); return clean ? "Status bar set to 9:41" : "Status bar restored"
        case .rotate, .rotateLeft:
            // the simulator cannot be asked how it is held: assume what was last set here, unless its screen says otherwise (it was
            // turned in Simulator.app, or before Deckhand started: asking for the turn it already has would change nothing)
            let clockwise = tool == .rotate
            var held = orientations[device.id] ?? .portrait
            if let landscape = try? await tools.isLandscape(device), landscape != (held != .portrait) {
                held = landscape ? .landscapeRight : .portrait
            }
            let next = held.turned(clockwise: clockwise)
            try await tools.setOrientation(device, next)
            orientations[device.id] = next
            didRotate?(device, clockwise)
            return nil
        case .showTaps(let enabled): return setTapsShown(enabled, on: device)
        case .softKeyboard(let show):
            try tools.setSoftKeyboard(device, show: show)
            return show ? "The keyboard shows when a field has the focus (tap one that has it already)" : "A hardware keyboard is connected again"
        case .accessibility(let option, let enabled):
            try await tools.setAccessibility(device, option, enabled: enabled)
            return "\(option.title) \(enabled ? "on" : "off")" + (option == .increaseContrast ? "" : ". Apps that are running read it again when they start")
        case .reboot: try await tools.reboot(device); return "Rebooted"
        case .clearData(let app): try await tools.clearData(device, app: app); return "Cleared data of \(app)"
        case .shell, .scrcpy, .animations, .pushFile, .share, .keepAwake: return nil
        case .logs: try await tools.openLogs(device); return nil
        case .revealStorage: try await tools.revealStorage(device); return nil
        case .launch(let app): try await tools.launch(device, app: app); return nil
        case .relaunch(let app): try await tools.relaunch(device, app: app); return "Relaunched \(app)"
        case .stopApp(let app): try await tools.terminate(device, app: app); return nil
        case .uninstall(let app): try await tools.uninstall(device, app: app); return "Uninstalled \(app)"
        case .revealAppData(let app): try await tools.revealAppData(device, app: app); return nil
        case .extractApp(let app, let directory): return "Copied to \(try await tools.extractApp(device, app: app, to: directory))"
        }
    }

    private func runPhysicalIOS(_ tool: DeviceTool, on device: Device) async throws -> String? {
        let tools = PhysicalIOSTools(runner: runner)
        switch tool {
        case .screenshot: return try await finishCapture(try await tools.screenshot(device, directory: screenshotDirectory()))
        case .startRecording: return try await beginRecording(device, path: try await tools.startRecording(device, directory: captureDirectory()))
        case .stopRecording: return try await endRecording(device) { _ in try await tools.stopRecording(device); return nil }
        case .install(let source): try await tools.install(device, source: source); return "Installed app"
        case .launch(let app): try await tools.launch(device, app: app); return nil
        case .uninstall(let app): try await tools.uninstall(device, app: app); return "Uninstalled \(app)"
        case .stopApp(let app): try await tools.terminate(device, app: app); return nil
        case .appearance(let dark): try await tools.setAppearance(device, dark: dark); return dark ? "Dark mode on" : "Light mode on"
        case .openURL(let url): try await tools.openURL(device, url); return "Opened URL"
        case .location(let latitude, let longitude): try await tools.setLocation(device, latitude: latitude, longitude: longitude); return "Location set"
        case .clearLocation: try await tools.clearLocation(device); return "Location cleared"
        case .reboot: try await tools.reboot(device); return "Rebooting"
        case .keepAwake(let enabled, let minutes): return try await keepAwake(device, enabled: enabled, minutes: minutes)
        default: return nil
        }
    }

    /// Whether Deckhand is pressing a key on `device` to keep it from locking.
    public func isKeepingAwake(_ device: Device) -> Bool { keepingAwakeUntil(device) != nil }

    /// When the hold on `device` is up, while there is one.
    public func keepingAwakeUntil(_ device: Device) -> Date? { awakeUntil[device.id].flatMap { $0 > Date() ? $0 : nil } }

    /// Starts or ends the hold that keeps an iPhone from locking: Shift pressed on it at an interval, which types nothing and counts as
    /// someone being there. It does not wake a phone that is already locked (that takes its passcode), and the phone's own Auto-Lock
    /// setting is left as it is.
    private func keepAwake(_ device: Device, enabled: Bool, minutes: Int?) async throws -> String {
        guard enabled else {
            await keepAwakeService.stop(device.id)
            awakeUntil[device.id] = nil
            return "\(device.name) may lock again"
        }
        guard locateBaguette() != nil else { throw MissingToolError(.baguette, for: "Keeping an iPhone awake") }
        let (interval, duration) = (keepAwakeInterval(), minutes.map { KeepAwakeSetting.duration(stored: $0) } ?? keepAwakeDuration())
        let (press, id) = (self.press, device.id)
        let hold = await keepAwakeService.start(id, every: interval, for: duration, ping: { await press(device, "ShiftLeft") },
                                                 onEnd: { [weak self] in Task { @MainActor in self?.awakeUntil[id] = nil } })
        guard let hold else { throw KeepAwakeRefused(device: device.name) }
        awakeUntil[id] = hold.until
        return "Keeping \(device.name) awake until \(hold.until.formatted(date: .omitted, time: .shortened)), a key pressed every \(interval.components.seconds) seconds"
    }

    private func runAndroid(_ tool: DeviceTool, on device: Device) async throws -> String? {
        let tools = try emulatorTools()
        switch tool {
        case .screenshot: return try await finishCapture(try await tools.screenshot(device, directory: screenshotDirectory()))
        case .startRecording: return try await beginRecording(device, path: try await tools.startRecording(device, directory: captureDirectory()))
        case .stopRecording:
            return try await endRecording(device, makeMP4: true) { path in
                // a phone records files of three minutes that are brought here; an emulator's console writes the one file itself
                if device.isPhysical { return try await tools.stopPhoneRecording(device, saving: path) }
                try await tools.stopRecording(device)
                return nil
            }
        case .appearance(let dark): try await tools.setAppearance(device, dark: dark); return dark ? "Dark mode on" : "Light mode on"
        case .toggleAppearance: return try await tools.toggleAppearance(device) ? "Dark mode on" : "Light mode on"
        case .textSize(let larger): try await tools.changeTextSize(device, larger: larger); return larger ? "Larger text" : "Smaller text"
        case .openURL(let url): try await tools.openURL(device, url); return "Opened URL"
        case .share(let content, let app): try await tools.share(device, content, app: app); return "Shared \(content.kind)"
        case .install(let source): try await tools.install(device, source: source); return "Installed app"
        case .location(let latitude, let longitude): try await tools.setLocation(device, latitude: latitude, longitude: longitude); return "Location set"
        case .rotate: try await tools.rotate(device); didRotate?(device, true); return nil
        case .rotateLeft: try await tools.rotate(device, clockwise: false); didRotate?(device, false); return nil
        case .animations(let enabled): try await tools.setAnimations(device, enabled: enabled); return enabled ? "Animations on" : "Animations off"
        case .softKeyboard(let show): return try await tools.setSoftKeyboard(device, show: show)
        case .accessibility(let option, let enabled):
            try await tools.setAccessibility(device, option, enabled: enabled)
            return "\(option.title) \(enabled ? "on" : "off")"
        case .showTaps(let enabled): try await tools.setShowTaps(device, enabled: enabled); return setTapsShown(enabled, on: device)
        case .reboot: try await tools.reboot(device); return "Rebooting"
        case .shell: try await tools.openShell(device); return nil
        case .scrcpy: try await tools.openScrcpy(device); return nil
        case .logs: try await tools.openLogs(device); return nil
        case .revealStorage: try await tools.revealStorage(device); return nil
        case .launch(let app): try await tools.launch(device, app: app); return nil
        case .stopApp(let app): try await tools.forceStop(device, app: app); return nil
        case .uninstall(let app): try await tools.uninstall(device, app: app); return "Uninstalled \(app)"
        case .clearData(let app): try await tools.clearData(device, app: app); return "Cleared data of \(app)"
        case .pushFile(let path):
            let destination = try await tools.pushFile(device, path: path)
            return "Copied to \(destination)"
        case .extractApp(let app, let directory): return "Copied to \(try await tools.extractApp(device, app: app, to: directory))"
        case .clearLocation, .statusBar, .revealAppData, .addMedia, .copyToFiles, .relaunch, .keepAwake: return nil
        }
    }

    /// A screenshot that is handed to `onScreenshotCaptured` (a thumbnail in the corner to drag from) instead of being
    /// revealed in the Finder.
    public func screenshotToCorner(_ device: Device) async {
        screenshotToCorner = true
        await perform(.screenshot, on: device)
        screenshotToCorner = false
    }

    /// Where a screenshot goes: the capture folder, or for a thumbnail a temporary one that only lives as long as it is
    /// needed (the file is for dragging into another app, not for the Desktop).
    private func screenshotDirectory() -> String {
        guard screenshotToCorner, onScreenshotCaptured != nil else { return captureDirectory() }
        return ScreenshotCache.directory()
    }

    private func finishCapture(_ path: String) async throws -> String {
        if screenshotToCorner, let onScreenshotCaptured {
            onScreenshotCaptured(path)
            return "Screenshot taken"
        }
        try await reveal(path)
        return "Saved \((path as NSString).lastPathComponent)"
    }

    private func beginRecording(_ device: Device, path: String) async throws -> String {
        recordings[device.id] = path
        recordingStarts[device.id] = Date()
        return "Recording…"
    }

    /// Stops a recording. An Android emulator's is a WebM, which is turned into an MP4 (a twentieth of the size) when ffmpeg is there
    /// and the settings say so; what cannot be converted is kept as it is, and the message says why. A phone's is brought here in
    /// files of three minutes, which are joined when ffmpeg is there. A GIF is made too when the settings say so.
    private func endRecording(_ device: Device, makeMP4: Bool = false,
                              stop: (String) async throws -> [String]?) async throws -> String {
        guard var path = recordings[device.id] else {
            throw ShellError(command: "record", exitCode: 1, stderr: "\(device.name) is not being recorded")
        }
        let parts = try await stop(path)
        recordings[device.id] = nil
        recordingStarts[device.id] = nil
        try? await Task.sleep(for: finalizeDelay)
        var note = ""
        if let parts, parts.count > 1 {
            if converter.isAvailable {
                do {
                    try await converter.join(parts, into: path)
                } catch {
                    path = parts[0]
                    note = ". The \(parts.count) parts of three minutes could not be joined: \(Self.friendlyMessage(error))"
                }
            } else {
                path = parts[0]
                note = ". It is in \(parts.count) parts of three minutes, and ffmpeg joins them: \(OptionalTool.ffmpeg.installCommand)"
            }
        }
        let format = recordingFormat()
        if makeMP4, path.hasSuffix(".webm"), format != .webm {
            if converter.isAvailable {
                await waitUntilWritten(path)
                let before = Self.size(of: path)
                do {
                    path = try await converter.convert(path, as: format)
                    if let before, let after = Self.size(of: path), after < before {
                        note = " (\(Self.megabytes(after)), was \(Self.megabytes(before)))"
                    }
                } catch {
                    note = ". It could not be made an MP4: \(Self.friendlyMessage(error))"
                }
            } else {
                note = ". \(OptionalTool.ffmpeg.displayName) makes an MP4 of it, a twentieth of the size: \(OptionalTool.ffmpeg.installCommand)"
            }
        }
        if makesGIF(), converter.isAvailable {
            if let gif = try? await converter.gif(from: path) {
                note += (note.isEmpty ? " " : "; ") + "and \((gif as NSString).lastPathComponent)"
                    + (Self.size(of: gif).map { " (\(Self.megabytes($0)))" } ?? "")
            }
        }
        savedRecordings[device.id] = path
        try await reveal(path)
        return "Saved \((path as NSString).lastPathComponent)\(note)"
    }

    /// A GIF of a video that is on this Mac, next to it, shown in Finder.
    public func makeGIF(of video: String, width: Int = 320, fps: Int = 10) async throws -> String {
        guard converter.isAvailable else { throw MissingToolError(.ffmpeg, for: "Making a GIF") }
        let gif = try await converter.gif(from: video, width: width, fps: fps)
        try await reveal(gif)
        return gif
    }

    /// The same for the tools column, which says what it did under the device it is on.
    public func makeGIF(of video: String, on device: Device) async {
        begin(on: device)
        defer { end(on: device) }
        activities[device.id] = Activity(deviceId: device.id, title: "Making a GIF", detail: (video as NSString).lastPathComponent, fraction: nil)
        do {
            let gif = try await makeGIF(of: video)
            say(Message(text: "Saved \((gif as NSString).lastPathComponent)" + (Self.size(of: gif).map { " (\(Self.megabytes($0)))" } ?? ""),
                        isError: false), on: device)
        } catch {
            say(Self.failure(error), on: device)
        }
    }

    /// The emulator ends the file a moment after it is told to stop: it is let alone until its size has stopped changing.
    private func waitUntilWritten(_ path: String) async {
        var last = Self.size(of: path)
        for _ in 0..<40 {
            try? await Task.sleep(for: .milliseconds(250))
            let now = Self.size(of: path)
            if now == last { return }
            last = now
        }
    }

    private static func size(of path: String) -> Int? {
        (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int) ?? nil
    }

    private static func megabytes(_ bytes: Int) -> String {
        bytes >= 10_000_000 ? "\(bytes / 1_000_000) MB" : String(format: "%.1f MB", Double(bytes) / 1_000_000)
    }

    private func reveal(_ path: String) async throws {
        _ = try? await runner.run("/usr/bin/open", ["-R", path])
    }

    private func emulatorTools() throws -> EmulatorTools {
        guard let sdk = locateSDK() else {
            throw ShellError(command: "android", exitCode: 1, stderr: AndroidSDK.notFound)
        }
        var tools = EmulatorTools(runner: runner, sdk: sdk)
        tools.terminal = terminalApp()
        tools.helperAPK = helperAPK
        tools.appLabels = androidInspector.map { AndroidAppLabels(archive: $0, runner: runner) }
        tools.phoneRecordingSettle = finalizeDelay * 1.5
        return tools
    }

    static func friendlyMessage(_ error: Error) -> String { ErrorMessage.friendly(error) }

    static func failure(_ error: Error) -> Message {
        Message(text: friendlyMessage(error), isError: true, missingTool: (error as? MissingToolError)?.tool)
    }
}

/// An iPhone that did not take the key Deckhand presses to keep it awake.
struct KeepAwakeRefused: LocalizedError {
    let device: String
    var errorDescription: String? {
        "\(device) did not take the key. It needs to be unlocked, and a Baguette with keys for phones that knows the Shift key (Deckhand's guide, Tools)."
    }
}
