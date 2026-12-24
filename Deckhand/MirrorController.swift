import AVFoundation
import AppKit
import DeckhandCore
import CoreMediaIO

/// Drives the optional live view of the selected device. One source runs at a time.
@MainActor
@Observable
final class MirrorController {
    enum State: Equatable {
        case idle
        case starting
        case live
        case failed(String)
    }

    enum Content {
        case none
        case video
        case image(NSImage)
        case capture(AVCaptureSession)
    }

    private(set) var state: State = .idle
    private(set) var content: Content = .none
    /// Pixel size of the picture the device sends (a simulator's native, portrait one), for sending touches.
    private(set) var frameSize: CGSize?
    /// How a simulator is held. Its stream is always the native portrait picture, which Simulator.app turns when it
    /// draws it: so does the mirror.
    private(set) var simOrientation = SimulatorOrientation.portrait
    /// Where the view finds how the simulator is held, and how it shows a turn.
    var orientationProvider: ((Device) -> SimulatorOrientation)?
    /// Where the view finds whether to draw a dot under the finger.
    var showsTapsProvider: ((Device) -> Bool)?
    var showsTaps: Bool { device.flatMap { showsTapsProvider?($0) } ?? false }
    var rotationAnimator: ((_ clockwise: Bool, _ contentRotation: CGFloat?) -> Void)?
    private let frameState = FrameState()

    /// How the guest of an emulator holds its screen: 0 upright, 1 and 3 turned a quarter, 2 upside down (`Surface.ROTATION_*`).
    /// The emulator streams the framebuffer, whose shape stays that of the screen when the guest turns: its picture is on its side.
    private(set) var guestRotation = 0
    private var rotationTask: Task<Void, Never>?

    /// The picture as shown, which is `frameSize` turned on its side for a screen held in landscape.
    var displaySize: CGSize? {
        guard let size = frameSize else { return nil }
        return abs(contentRotation) == CGFloat.pi / 2 ? CGSize(width: size.height, height: size.width) : size
    }

    /// How much the picture is turned to be upright, counterclockwise in radians.
    var contentRotation: CGFloat {
        if device?.platform == .android { return emulatorContentRotation }
        return switch simOrientation {
        case .portrait: 0
        case .landscapeRight: .pi / 2
        case .landscapeLeft: -.pi / 2
        }
    }

    /// The turn that stands an emulator's picture upright: none when the guest is upright or the picture is already in the shape
    /// of the turned screen (it came from the emulator turned, or from an engine that follows the rotation by itself).
    private var emulatorContentRotation: CGFloat {
        guard engine == "emulator", guestRotation % 2 == 1, let frame = frameSize else { return 0 }
        let naturallyLandscape = screenSize.map { $0.width > $0.height } ?? false
        let guestIsLandscape = !naturallyLandscape
        guard guestIsLandscape != (frame.width > frame.height) else { return 0 }
        return guestRotation == 1 ? CGFloat.pi / 2 : -CGFloat.pi / 2
    }

    /// Which way the screen turned, and whether a new frame already shows it: see `present`.
    private final class FrameState: @unchecked Sendable {
        private let lock = NSLock()
        private var landscape: Bool?
        private var pending: Bool?

        func expect(clockwise: Bool) { lock.withLock { pending = clockwise } }
        func reset() { lock.withLock { landscape = nil; pending = nil } }

        /// The direction of the turn when this frame is the first one in the other orientation.
        func flip(to isLandscape: Bool) -> Bool? {
            lock.withLock {
                defer { landscape = isLandscape }
                guard let was = landscape, was != isLandscape else { return nil }
                defer { pending = nil }
                return pending ?? true
            }
        }
    }
    private(set) var device: Device?

    nonisolated let displayLayer: AVSampleBufferDisplayLayer
    /// Hands the pictures to the layer without letting them pile up while it is not drawn, and tells the main actor their size.
    nonisolated private let presenter: FramePresenter
    nonisolated private let sizes = FrameSizeRelay()

    init() {
        let layer = AVSampleBufferDisplayLayer()
        displayLayer = layer
        presenter = FramePresenter(display: layer)
    }

    private var android: AndroidMirrorSession?
    private var scrcpy: ScrcpySession?
    private var emulatorStream: EmulatorFrameStream?
    private var simInput: SimulatorInputSession?
    private var simStream: SimulatorMirrorSession?
    private var simFrames: SimulatorFrameStream?
    /// Why a simulator cannot be touched yet ("Preparing input…", or the Baguette install hint).
    private(set) var inputNotice: String?
    /// Why a phone's live stream did not start, while its picture comes from what macOS captures (touches still go through Baguette).
    private var streamNote: String?
    /// A program that would improve this mirror and is not installed: scrcpy for Android, Baguette for a simulator.
    private(set) var missingTool: OptionalTool?
    /// The Baguette of this Mac has no keys for a phone (it touches the on-screen keyboard instead): a newer one types at once.
    private(set) var phoneNeedsNewerBaguette = false
    private let clipboard = ClipboardSync()
    private var generation = 0
    /// What is feeding the Android picture: "emulator" (its own gRPC server), "scrcpy" or "adb".
    private(set) var engine: String?
    /// The stream profile of an Android device, kept for each device; changing it starts the stream again.
    private(set) var quality = MirrorQuality.automatic
    private static var cachedScrcpy: ScrcpyInstall??
    private var pollTask: Task<Void, Never>?
    /// What reads the keyboard of a phone and types on it, and the typing that is waiting its turn.
    private let phoneTyper = PhoneKeyboardTyper()
    private var phoneScreenReader: DeviceScreen?
    private var phoneTyping: Task<Void, Never>?
    private var simInputIsShared = false
    /// Whether the person has typed on the phone in this mirror: from then on the keyboard is read after each touch of theirs, behind
    /// the picture, so that it is known when they type (a touch may have raised it or taken it away).
    private var phoneTypingUsed = false
    private var keyboardRead: Task<Void, Never>?
    private var captureSession: AVCaptureSession?
    private var input: AndroidInput?
    private var screenSize: AndroidMirrorSession.Geometry?
    private var dragStart: (point: CGPoint, time: ContinuousClock.Instant)?

    var supportsInput: Bool {
        guard state == .live else { return false }
        return device?.platform == .android ? (scrcpy != nil || input != nil) : simInput != nil
    }

    func start(_ device: Device) {
        stop()
        if self.device?.id != device.id { frameState.reset() }
        self.device = device
        quality = Self.storedQuality(for: device)
        simOrientation = device.platform == .ios && !device.isPhysical ? orientationProvider?(device) ?? .portrait : .portrait
        state = .starting
        switch (device.platform, device.isPhysical) {
        case (.android, _): startAndroid(device)
        case (.ios, false): startSimulator(device)
        case (.ios, true): startIOSDevice(device)
        }
    }

    /// A rotation was asked for. The adb stream (`screenrecord`) keeps recording at the size it started with, so it
    /// needs a new stream; scrcpy announces the new size itself, and a simulator's stream never changes size.
    func rotated(_ rotated: Device, clockwise: Bool) {
        guard device?.id == rotated.id else { return }
        if rotated.platform == .ios, !rotated.isPhysical {
            simOrientation = orientationProvider?(rotated) ?? .portrait
            rotationAnimator?(clockwise, contentRotation)
            return
        }
        if engine == "emulator" {
            // the picture does not turn by itself: ask how the guest holds its screen now, rather than wait for the next look
            Task { [weak self] in await self?.readGuestRotation() }
            return
        }
        frameState.expect(clockwise: clockwise)
        guard engine == "adb" else { return }
        let token = generation
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(700))
            guard let self, self.generation == token else { return }
            self.stop()
            self.start(rotated)
        }
    }

    /// Shows a frame. The first one in the other orientation is shown in the same turn of the main thread as the
    /// start of the turning animation, or the new picture would show for a moment before it starts to turn.
    nonisolated private func present(_ frame: VideoFrame) {
        let layer = displayLayer
        if layer.status == .failed { layer.flush() }
        if let clockwise = frameState.flip(to: frame.width > frame.height), !Thread.isMainThread {
            DispatchQueue.main.sync {
                MainActor.assumeIsolated { self.rotationAnimator?(clockwise, nil) }
                presenter.present(frame)
            }
        } else {
            presenter.present(frame)
        }
        // one hop to the main actor for however many frames arrive while it is busy, and none while the size stays: a hop per
        // frame that held on to the frame kept a pixel buffer alive for each of them
        if sizes.note(width: frame.width, height: frame.height) {
            Task { @MainActor [weak self] in
                guard let self, let size = self.sizes.take() else { return }
                self.didReceive(width: size.width, height: size.height)
            }
        }
    }

    private static func qualityKey(_ device: Device) -> String { MirrorQuality.storageKey(serial: device.serial ?? device.id) }

    private static func storedQuality(for device: Device) -> MirrorQuality {
        let defaults = UserDefaults.standard
        // the key of the first version had the port in it
        let stored = defaults.string(forKey: qualityKey(device)) ?? defaults.string(forKey: "mirrorQuality.\(device.serial ?? device.id)")
        return MirrorQuality(rawValue: stored ?? "") ?? .automatic
    }

    /// Remembers the profile of a device and starts its stream again with it.
    func setQuality(_ quality: MirrorQuality) {
        guard let device, quality != self.quality else { return }
        UserDefaults.standard.set(quality.rawValue, forKey: Self.qualityKey(device))
        self.quality = quality
        start(device)
    }

    func stop() {
        generation += 1
        android?.stop()
        android = nil
        scrcpy?.stop()
        scrcpy = nil
        emulatorStream?.stop()
        emulatorStream = nil
        // a phone's input process is shared: it ends with the phone, or when the assistant's tools end it
        if !simInputIsShared { simInput?.stop() }
        simInput = nil
        simInputIsShared = false
        simStream?.stop()
        simStream = nil
        simFrames?.stop()
        simFrames = nil
        inputNotice = nil
        streamNote = nil
        missingTool = nil
        phoneNeedsNewerBaguette = false
        clipboard.stop()
        engine = nil
        screenSize = nil
        dragStart = nil
        pollTask?.cancel()
        pollTask = nil
        rotationTask?.cancel()
        rotationTask = nil
        guestRotation = 0
        captureSession?.stopRunning()
        captureSession = nil
        input = nil
        presenter.reset()
        sizes.reset()
        displayLayer.flushAndRemoveImage()
        content = .none
        frameSize = nil
        state = .idle
    }

    // MARK: Android

    private func startAndroid(_ device: Device) {
        guard let sdk = Preferences.locateSDK(), let serial = device.serial else {
            state = .failed(AndroidSDK.notFound)
            return
        }
        content = .video
        let token = generation
        Task { [weak self] in
            let install = await Self.scrcpyInstall()
            guard let self, self.generation == token else { return }
            if EmulatorFrameStream.isAvailable(serial: serial) {
                self.startEmulatorStream(sdk: sdk, serial: serial, install: install, token: token)
            } else {
                self.startScrcpyOrScreenrecord(sdk: sdk, serial: serial, install: install, token: token)
            }
        }
    }

    private func startScrcpyOrScreenrecord(sdk: AndroidSDK, serial: String, install: ScrcpyInstall?, token: Int) {
        if let install {
            startScrcpy(sdk: sdk, serial: serial, install: install, token: token)
        } else {
            missingTool = .scrcpy
            startScreenrecord(sdk: sdk, serial: serial)
        }
    }

    /// An emulator's picture comes from its own gRPC server, which stays smooth where the encoder inside the emulated
    /// device stutters. Touch, keys and the clipboard still go through scrcpy (control only), or adb without it.
    private func startEmulatorStream(sdk: AndroidSDK, serial: String, install: ScrcpyInstall?, token: Int) {
        let stream = EmulatorFrameStream(serial: serial)
        emulatorStream = stream
        engine = "emulator"
        // touches are measured in the screen's own pixels, which the scaled picture does not tell
        Task { [weak self] in
            let size = await AndroidMirrorSession(sdk: sdk, serial: serial).screenSize()
            guard let self, self.generation == token else { return }
            self.screenSize = size
            self.syncTouchSize()
        }
        if let install {
            startScrcpyControl(sdk: sdk, serial: serial, install: install, token: token)
        } else {
            missingTool = .scrcpy
            useAdbInput(sdk: sdk, serial: serial)
        }
        watchGuestRotation(token: token)
        stream.start(onFrame: { [weak self] frame in
            self?.present(frame)
        }, onEnd: { [weak self] message in
            Task { @MainActor in
                guard let self, self.emulatorStream === stream, self.generation == token else { return }
                stream.stop()
                self.emulatorStream = nil
                if self.state == .live {
                    self.state = .failed(message ?? "The stream ended")
                } else {
                    // no picture from the emulator (an old one, gRPC switched off): use the engines of a phone
                    self.releaseInput()
                    self.startScrcpyOrScreenrecord(sdk: sdk, serial: serial, install: install, token: token)
                }
            }
        })
    }

    /// Looks at how the guest holds its screen as long as the picture comes from the emulator: an app can turn it by itself.
    private func watchGuestRotation(token: Int) {
        rotationTask?.cancel()
        rotationTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.generation == token else { return }
                await self.readGuestRotation()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func readGuestRotation() async {
        guard let device, engine == "emulator", let sdk = Preferences.locateSDK(),
              let turn = try? await EmulatorTools(runner: ProcessShellRunner(), sdk: sdk).currentRotation(device),
              (0...3).contains(turn), self.device?.id == device.id, engine == "emulator", turn != guestRotation else { return }
        let clockwise = (turn - guestRotation + 4) % 4 == 3
        let wasTurned = contentRotation
        guestRotation = turn
        syncTouchSize()
        if contentRotation != wasTurned { rotationAnimator?(clockwise, contentRotation) }
    }

    private func startScrcpyControl(sdk: AndroidSDK, serial: String, install: ScrcpyInstall, token: Int) {
        let session = ScrcpySession(sdk: sdk, serial: serial, install: install, video: false)
        scrcpy = session
        let syncs = Preferences.syncClipboard
        if syncs { clipboard.startAndroid(session) }
        session.startControl(onEnd: { [weak self] _ in
            Task { @MainActor in
                guard let self, self.scrcpy === session, self.generation == token else { return }
                // the picture goes on; touch and keys fall back to adb
                self.releaseInput()
                self.useAdbInput(sdk: sdk, serial: serial)
            }
        }, onClipboard: { [weak self] text in
            guard syncs else { return }
            Task { @MainActor in self?.clipboard.receive(fromDevice: text) }
        })
    }

    private func useAdbInput(sdk: AndroidSDK, serial: String) {
        input = AndroidInput(sdk: sdk, serial: serial)
    }

    private func releaseInput() {
        clipboard.stop()
        scrcpy?.stop()
        scrcpy = nil
        input = nil
    }

    /// scrcpy with no video of its own takes touches in the screen's real pixels, in the orientation shown.
    private func syncTouchSize() {
        guard engine == "emulator", let size = deviceSize() else { return }
        scrcpy?.updateScreenSize(width: Int(size.width), height: Int(size.height))
    }

    private static func scrcpyInstall() async -> ScrcpyInstall? {
        if let cached = cachedScrcpy, let found = cached { return found }
        // only a hit is remembered, so installing scrcpy takes effect when the mirror next starts
        return await ScrcpyInstall.locate(runner: ProcessShellRunner()).map { found in
            cachedScrcpy = .some(found)
            return found
        }
    }

    private func startScrcpy(sdk: AndroidSDK, serial: String, install: ScrcpyInstall, token: Int) {
        let profile = quality.profile(serial: serial)
        let session = ScrcpySession(sdk: sdk, serial: serial, install: install, maxSize: profile.maxSize,
                                    bitRate: profile.bitRate, maxFps: profile.maxFps)
        scrcpy = session
        engine = "scrcpy"
        let layer = displayLayer
        let syncs = Preferences.syncClipboard
        if syncs { clipboard.startAndroid(session) }
        session.start(onFrame: { [weak self] frame in
            self?.present(frame)
        }, onEnd: { [weak self] message in
            Task { @MainActor in
                guard let self, self.scrcpy === session, self.generation == token else { return }
                self.clipboard.stop()
                session.stop()
                self.scrcpy = nil
                if self.state == .live {
                    self.state = .failed(message ?? "The stream ended")
                } else {
                    // scrcpy could not start (version mismatch, device refused): use the adb stream instead
                    self.startScreenrecord(sdk: sdk, serial: serial)
                }
            }
        }, onClipboard: { [weak self] text in
            guard syncs else { return }
            Task { @MainActor in self?.clipboard.receive(fromDevice: text) }
        })
    }

    private func startScreenrecord(sdk: AndroidSDK, serial: String) {
        let session = AndroidMirrorSession(sdk: sdk, serial: serial)
        android = session
        input = AndroidInput(sdk: sdk, serial: serial)
        engine = "adb"
        let layer = displayLayer
        session.start(onFrame: { [weak self] frame in
            self?.present(frame)
        }, onEnd: { [weak self] message in
            Task { @MainActor in
                guard let self, self.android === session else { return }
                self.state = .failed(message ?? "The stream ended")
            }
        })
        Task { [weak self] in
            let size = await session.screenSize()
            if self?.android === session { self?.screenSize = size }
        }
    }

    private func didReceive(width: Int, height: Int) {
        if state != .live { state = .live }
        let size = CGSize(width: width, height: height)
        if frameSize != size {
            frameSize = size
            syncTouchSize()
        }
    }

    // MARK: Simulator

    private func startSimulator(_ device: Device) {
        if Preferences.syncClipboard { clipboard.startSimulator(device) }
        startSimulatorInput(device)
        if SimulatorFrameStream.isAvailable() {
            startSimulatorFrames(device)
        } else {
            startSimulatorEncodedStream(device)
        }
    }

    /// The simulator's own framebuffer, shown as it is: nothing encoded, nothing decoded.
    private func startSimulatorFrames(_ device: Device) {
        let frames = SimulatorFrameStream(udid: device.id)
        simFrames = frames
        engine = "framebuffer"
        content = .video
        let token = generation
        frames.start(onFrame: { [weak self] frame in
            self?.present(frame)
        }, onEnd: { [weak self] message in
            Task { @MainActor in
                guard let self, self.simFrames === frames, self.generation == token else { return }
                frames.stop()
                self.simFrames = nil
                if self.state == .live {
                    self.state = .failed(message ?? "The stream ended")
                } else {
                    self.startSimulatorEncodedStream(device)   // this Xcode does not allow it: Baguette's stream instead
                }
            }
        })
    }

    private func startSimulatorEncodedStream(_ device: Device) {
        if let executable = SimulatorInputSession.locate() {
            startSimulatorStream(device, executable: executable)
        } else {
            startSimulatorPolling(device)
        }
    }

    /// Baguette's H.264 stream: up to 60 fps instead of a screenshot every few hundred milliseconds.
    private func startSimulatorStream(_ device: Device, executable: String, fallback: ((Device, String?) -> Void)? = nil) {
        let session = SimulatorMirrorSession(executable: executable, udid: device.id)
        simStream = session
        engine = "baguette"
        content = .video
        let layer = displayLayer
        let token = generation
        session.start(onFrame: { [weak self] frame in
            self?.present(frame)
        }, onEnd: { [weak self] message in
            Task { @MainActor in
                guard let self, self.simStream === session, self.generation == token else { return }
                session.stop()
                self.simStream = nil
                if self.state == .live {
                    self.state = .failed(message ?? "The stream ended")
                } else {
                    // Baguette could not stream: a simulator falls back to screenshots, a phone to what macOS shows of it
                    if let fallback { fallback(device, message) } else { self.startSimulatorPolling(device) }
                }
            }
        })
    }

    private func startSimulatorPolling(_ device: Device) {
        engine = "screenshots"
        let tools = SimulatorTools(runner: ProcessShellRunner())
        pollTask = Task { [weak self] in
            var failures = 0
            while !Task.isCancelled {
                do {
                    let data = try await tools.captureFrame(device)
                    if let image = NSImage(data: data) {
                        self?.show(image: image)
                        failures = 0
                    }
                } catch {
                    failures += 1
                    if failures >= 3 {
                        self?.state = .failed(ErrorMessage.friendly(error))
                        return
                    }
                }
                try? await Task.sleep(for: .milliseconds(150))
            }
        }
    }

    /// Touch and keys go through Baguette; without it the simulator stays view-only.
    private func startSimulatorInput(_ device: Device) {
        guard let executable = SimulatorInputSession.locate() else {
            inputNotice = "View only. For touch and keyboard: \(OptionalTool.baguette.installCommand)"
            missingTool = .baguette
            return
        }
        inputNotice = "Preparing input…"
        let shared = device.isPhysical
        let session = SimulatorInputSession(executable: executable, udid: device.id)
        let token = generation
        Task { [weak self] in
            do {
                // a phone's input process is one for the mirror and the assistant's tools alike
                let session = shared ? try await InputSessionPool.shared.session(for: device.id, executable: executable) : session
                if !shared { try await session.start() }
                guard let self, self.generation == token else { if !shared { session.stop() }; return }
                self.simInputIsShared = shared
                self.simInput = session
                self.inputNotice = self.streamNote
            } catch {
                if !shared { session.stop() }
                guard let self, self.generation == token else { return }
                self.inputNotice = "Input unavailable: \(ErrorMessage.friendly(error))"
            }
        }
    }

    /// What a phone with no buttons does with its edges.
    enum PhoneGesture { case home, appSwitcher, controlCenter, notifications }

    /// The buttons a phone does not give Baguette are swipes from its edges: up from the bottom goes Home (slowly and held, to the app
    /// switcher), down from the top right is Control Center, down from the top left the notifications.
    func perform(_ gesture: PhoneGesture) {
        guard let simInput, let size = frameSize, size.width > 0, size.height > 0 else { return }
        let (width, height) = (Double(size.width), Double(size.height))
        Task {
            func drag(from: (x: Double, y: Double), to: (x: Double, y: Double), steps: Int, step: Duration, hold: Duration = .zero) async {
                simInput.touch(.down, x: from.x * width, y: from.y * height, width: width, height: height)
                for index in 1...steps {
                    let fraction = Double(index) / Double(steps)
                    simInput.touch(.move, x: (from.x + (to.x - from.x) * fraction) * width,
                                   y: (from.y + (to.y - from.y) * fraction) * height, width: width, height: height)
                    try? await Task.sleep(for: step)
                }
                if hold > .zero { try? await Task.sleep(for: hold) }
                simInput.touch(.up, x: to.x * width, y: to.y * height, width: width, height: height)
            }
            switch gesture {
            case .home: await drag(from: (0.5, 0.995), to: (0.5, 0.55), steps: 12, step: .milliseconds(15))
            case .appSwitcher: await drag(from: (0.5, 0.995), to: (0.5, 0.62), steps: 24, step: .milliseconds(25), hold: .milliseconds(500))
            case .controlCenter: await drag(from: (0.9, 0.005), to: (0.9, 0.45), steps: 14, step: .milliseconds(15))
            case .notifications: await drag(from: (0.2, 0.005), to: (0.2, 0.45), steps: 14, step: .milliseconds(15))
            }
        }
    }

    func press(_ button: SimulatorInputSession.Button) {
        if let known = DeviceKey(button: button) { onInput?(.key(known)) }
        simInput?.press(button)
    }

    private func show(image: NSImage) {
        content = .image(image)
        frameSize = image.size
        state = .live
    }

    // MARK: Physical iOS

    /// A phone on a cable: Baguette streams its screen and takes touches through CoreDevice (the phone has to be unlocked, with its
    /// developer disk image mounted). Without Baguette, or when it cannot, macOS shows the screen of the phone and nothing touches it.
    private func startIOSDevice(_ device: Device) {
        guard let executable = SimulatorInputSession.locate() else {
            inputNotice = "View only. To touch the phone: \(OptionalTool.baguette.installCommand)"
            missingTool = .baguette
            startIOSDeviceCapture(device)
            return
        }
        startSimulatorInput(device)
        startSimulatorStream(device, executable: executable, fallback: { [weak self] device, message in
            self?.noteStreamFailure(message)
            self?.startIOSDeviceCapture(device)
        })
        // the first read of a phone's screen is the slowest (its size, its accessibility service waking up): done now, behind the
        // picture, so that the first key typed does not wait for it
        let screen = phoneScreen(runner: ProcessShellRunner(), baguette: executable)
        Task { _ = try? await screen.tree(device) }
    }

    /// Baguette's stream needs private parts of Xcode's CoreDevice that some Xcode versions do not have: the picture then comes from
    /// macOS, and the person is told why, since the touches do not depend on it.
    private func noteStreamFailure(_ message: String?) {
        let reason = message.map { ": \($0)" } ?? ""
        streamNote = "Baguette cannot stream this phone\(reason). The picture is what macOS captures; touches still go through Baguette."
        if simInput != nil { inputNotice = streamNote }
    }

    private func startIOSDeviceCapture(_ device: Device) {
        // macOS exposes the screen of a USB-connected iOS device as a capture device once this is switched on
        var address = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyAllowScreenCaptureDevices),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
        var allow: UInt32 = 1
        CMIOObjectSetPropertyData(CMIOObjectID(kCMIOObjectSystemObject), &address, 0, nil,
                                  UInt32(MemoryLayout<UInt32>.size), &allow)

        pollTask = Task { [weak self] in
            guard await AVCaptureDevice.requestAccess(for: .video) else {
                self?.state = .failed("Allow camera access for Deckhand in System Settings → Privacy & Security")
                return
            }
            for _ in 0..<10 {
                if Task.isCancelled { return }
                if let capture = Self.captureDevice(for: device) {
                    self?.attach(capture)
                    return
                }
                try? await Task.sleep(for: .milliseconds(500))
            }
            // no USB capture (a cable, an unlocked phone): a picture every moment instead, from the screenshot of devicectl
            self?.startPhonePolling(device)
        }
    }

    /// The screen of a phone macOS offers as a capture device. Its id is not the phone's UDID (it was, once), so the name tells which.
    private nonisolated static func captureDevice(for device: Device) -> AVCaptureDevice? {
        let discovery = AVCaptureDevice.DiscoverySession(deviceTypes: [.external], mediaType: .muxed, position: .unspecified)
        let found = discovery.devices
        return found.first { $0.uniqueID == device.id } ?? found.first { $0.localizedName == device.name }
    }

    private func startPhonePolling(_ device: Device) {
        engine = "screenshots"
        let tools = PhysicalIOSTools(runner: ProcessShellRunner())
        pollTask = Task { [weak self] in
            var failures = 0
            while !Task.isCancelled {
                do {
                    let data = try await tools.captureFrame(device)
                    if let image = NSImage(data: data) {
                        self?.show(image: image)
                        failures = 0
                    }
                } catch {
                    failures += 1
                    if failures >= 3 {
                        self?.state = .failed("The screen of this phone cannot be read: " + ErrorMessage.friendly(error)
                                              + ". A USB cable gives a live picture; the phone has to be unlocked.")
                        return
                    }
                }
                try? await Task.sleep(for: .milliseconds(300))
            }
        }
    }

    private func attach(_ capture: AVCaptureDevice) {
        do {
            let session = AVCaptureSession()
            session.addInput(try AVCaptureDeviceInput(device: capture))
            captureSession = session
            // the size is what the touches are measured against: without it they are dropped
            let dimensions = CMVideoFormatDescriptionGetDimensions(capture.activeFormat.formatDescription)
            if dimensions.width > 0, dimensions.height > 0 {
                frameSize = CGSize(width: CGFloat(dimensions.width), height: CGFloat(dimensions.height))
            }
            content = .capture(session)
            state = .live
            Task.detached { session.startRunning() }
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    // MARK: Input (Android)

    func press(_ key: AndroidInput.Key) {
        if let known = DeviceKey(androidCode: key.rawValue) { onInput?(.key(known)) }
        if let scrcpy {
            scrcpy.press(key)
        } else if let input {
            Task { try? await input.press(key) }
        }
    }

    /// Handles a key typed while the mirror has focus. Returns false when the key is not for the device.
    func handleKey(_ event: NSEvent) -> Bool {
        guard supportsInput else { return false }
        if let device, device.platform == .ios, device.isPhysical, let simInput { return handlePhoneKey(event, simInput, device) }
        if let simInput { return handleSimulatorKey(event, simInput) }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if !flags.contains(.control),
           let arrow = AndroidKeyMap.arrow(event.keyCode, shift: flags.contains(.shift), option: flags.contains(.option),
                                           command: flags.contains(.command)) {
            press(keyCode: arrow.keyCode, meta: arrow.meta)
            return true
        }
        if flags.contains(.command) {
            let character = event.charactersIgnoringModifiers?.lowercased() ?? ""
            switch character {
            case "v": return pasteFromMac()
            case "c": press(keyCode: AndroidKeyMap.copy)
            case "x": press(keyCode: AndroidKeyMap.cut)
            default:
                // the other shortcuts (A select all, Z undo, Shift Z redo…) are Ctrl and the letter
                guard let letter = AndroidKeyMap.letter(character) else { return false }
                press(keyCode: letter, meta: AndroidKeyMap.metaCtrl | (flags.contains(.shift) ? AndroidKeyMap.metaShift : 0))
            }
            return true
        }
        if let code = AndroidKeyMap.special[event.keyCode] {
            press(keyCode: code)
            return true
        }
        guard !flags.contains(.control), let characters = event.characters, !characters.isEmpty,
              characters.unicodeScalars.allSatisfy({ $0.value >= 32 && !(0xF700...0xF8FF).contains($0.value) && $0.value != 127 })
        else { return false }
        type(characters)
        return true
    }

    /// What is typed on the Mac is typed on the phone through Baguette's keys, or, with an older Baguette that gives a phone touches
    /// only, on the phone's keyboard on its screen, key by key (read once, a few seconds, when the typing starts). ⌘V pastes the Mac's
    /// text into the field.
    private func handlePhoneKey(_ event: NSEvent, _ session: SimulatorInputSession, _ device: Device) -> Bool {
        guard let baguette = SimulatorInputSession.locate() else { return false }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let text: String
        var isPaste = false
        // the keys a keyboard has that are not text: the arrows, Tab and Escape (a phone with keys of its own takes them)
        var phoneKeyCode: String?
        var phoneKeyModifiers: [String] = []
        let isArrow = (123...126).contains(event.keyCode)
        if !flags.contains(.control), let code = Self.phoneKeyCodes[event.keyCode],
           isArrow || flags.isDisjoint(with: [.command, .option]) {
            phoneKeyCode = code
            // Shift selects with an arrow, Option moves by a word, Command to the start or end of the line (up and down: of the text)
            phoneKeyModifiers = Self.modifierNames(flags)
            text = ""
        } else if flags.contains(.command) {
            let character = event.charactersIgnoringModifiers?.lowercased() ?? ""
            if character == "v" {
                guard let pasted = NSPasteboard.general.string(forType: .string), !pasted.isEmpty else { return false }
                text = pasted
                isPaste = true
            } else if let first = character.first, character.count == 1,
                      let code = PhoneKeyboardSetting.current.keyCode(forLetter: first) {
                // the other shortcuts (A, C, X, Z…): the key of the phone's layout that types the letter, with Command
                phoneKeyCode = code
                phoneKeyModifiers = Self.modifierNames(flags.subtracting(.option))
                text = ""
            } else {
                return false
            }
        } else if flags.contains(.control) {
            return false
        } else if event.keyCode == 36 || event.keyCode == 76 {
            text = "\n"
        } else if event.keyCode == 51 {
            text = "\u{8}"
        } else if let characters = event.characters, !characters.isEmpty,
                  characters.unicodeScalars.allSatisfy({ $0.value >= 32 && !(0xF700...0xF8FF).contains($0.value) && $0.value != 127 }) {
            text = characters
        } else {
            return false
        }
        // one after the other, in the order they were typed
        let token = generation
        let previous = phoneTyping
        phoneTyping = Task { [weak self] in
            await previous?.value
            guard let self, self.generation == token else { return }
            let runner = ProcessShellRunner()
            let screen = self.phoneScreen(runner: runner, baguette: baguette)
            let paste: @Sendable (String) async throws -> Void = { piece in
                try await PhonePaste.paste(piece, on: device, session: session, screen: screen, runner: runner, baguette: baguette)
            }
            if let phoneKeyCode {
                if await !session.phoneKey(code: phoneKeyCode, modifiers: phoneKeyModifiers) { self.noteMissingPhoneKeys(of: session) }
                return
            }
            // a Baguette with keys for the phone types as a keyboard does, at once
            if !isPaste, await session.phoneKeys(text) { return }
            self.noteMissingPhoneKeys(of: session)
            self.inputNotice = isPaste ? "Pasting into the phone…"
                : self.phoneNeedsNewerBaguette ? "Typing key by key: a newer Baguette types at once…" : "Typing on the phone's keyboard…"
            self.phoneTypingUsed = true
            do {
                if isPaste {
                    try await paste(text)
                } else {
                    try await self.phoneTyper.type(text, on: device, session: session, screen: screen, paste: paste)
                }
                if self.generation == token { self.inputNotice = nil }
            } catch {
                if self.generation == token { self.inputNotice = ErrorMessage.friendly(error) }
            }
        }
        return true
    }

    /// A phone that refused its keys says that this Baguette has none: the mirror offers the update.
    private func noteMissingPhoneKeys(of session: SimulatorInputSession) {
        if session.phoneKeysAccepted == false { phoneNeedsNewerBaguette = true }
    }

    /// What is held, as Baguette names the modifiers (Shift, Option, Command).
    private static func modifierNames(_ flags: NSEvent.ModifierFlags) -> [String] {
        [(NSEvent.ModifierFlags.shift, "shift"), (.option, "option"), (.command, "command")].filter { flags.contains($0.0) }.map(\.1)
    }

    /// Mac key codes of the keys that move or leave a field, by the W3C `KeyboardEvent.code` Baguette sends the phone.
    private static let phoneKeyCodes: [UInt16: String] = [
        48: "Tab", 53: "Escape", 123: "ArrowLeft", 124: "ArrowRight", 125: "ArrowDown", 126: "ArrowUp"
    ]

    private func scheduleKeyboardRead(_ device: Device) {
        keyboardRead?.cancel()
        guard let baguette = SimulatorInputSession.locate(), let session = simInput else { return }
        let token = generation
        let screen = phoneScreen(runner: ProcessShellRunner(), baguette: baguette)
        keyboardRead = Task { [weak self] in
            // the keyboard takes a moment to come up after the touch that raised it
            try? await Task.sleep(for: .milliseconds(1200))
            guard !Task.isCancelled, let self, self.generation == token else { return }
            try? await self.phoneTyper.preload(device, session: session, screen: screen)
        }
    }

    private func phoneScreen(runner: any ShellRunner, baguette: String) -> DeviceScreen {
        if let phoneScreenReader { return phoneScreenReader }
        let screen = DeviceScreen(runner: runner, streamer: ProcessByteStreamer(), locateBaguette: { baguette },
                                  reader: nil, locateSDK: { Preferences.locateSDK() })
        phoneScreenReader = screen
        return screen
    }

    private func handleSimulatorKey(_ event: NSEvent, _ input: SimulatorInputSession) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        // an arrow with Shift (select), Option (by a word) or Command (to the end of the line or the text)
        if !flags.contains(.control), (123...126).contains(event.keyCode), let code = SimulatorKeyMap.special[event.keyCode],
           !flags.isDisjoint(with: [.shift, .option, .command]) {
            input.key(code: code, modifiers: Self.modifierNames(flags))
            return true
        }
        if flags.contains(.command) {
            let character = event.charactersIgnoringModifiers?.lowercased() ?? ""
            switch character {
            case "v":
                guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else { return false }
                clipboard.noteSent(text)
                onInput?(.text(text))
                input.paste(text)
            case "c":
                input.copy()
            default:
                guard let code = SimulatorKeyMap.shortcutCode(for: character) else { return false }
                input.key(code: code, modifiers: flags.contains(.shift) ? ["command", "shift"] : ["command"])   // Shift Z is redo
            }
            return true
        }
        if let code = SimulatorKeyMap.special[event.keyCode] {
            if let known = DeviceKey(simulatorCode: code) { onInput?(.key(known)) }
            input.key(code: code)
            return true
        }
        guard !flags.contains(.control), let characters = event.characters, !characters.isEmpty,
              characters.unicodeScalars.allSatisfy({ $0.value >= 32 && !(0xF700...0xF8FF).contains($0.value) && $0.value != 127 })
        else { return false }
        onInput?(.text(characters))
        if SimulatorKeyMap.isTypable(characters) {
            input.type(characters)
        } else {
            clipboard.noteSent(characters)
            input.paste(characters)   // `type` is US-ASCII only
        }
        return true
    }

    private func press(keyCode: Int, meta: Int = 0) {
        if meta == 0, let known = DeviceKey(androidCode: keyCode) { onInput?(.key(known)) }
        if let scrcpy {
            scrcpy.press(keyCode: keyCode, meta: meta)
        } else if let input {
            Task { try? await input.press(keyCode: keyCode, meta: meta) }
        }
    }

    private func type(_ text: String) {
        onInput?(.text(text))
        if let scrcpy {
            scrcpy.type(text)
        } else if let input {
            Task { try? await input.type(text) }
        }
    }

    /// Cmd+V: puts the Mac clipboard on the device and pastes it (scrcpy only).
    private func pasteFromMac() -> Bool {
        guard let scrcpy, let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else { return false }
        clipboard.noteSent(text)
        onInput?(.text(text))
        scrcpy.setClipboard(text, paste: true)
        return true
    }

    enum PointerPhase { case down, move, up }

    /// What the person does at the mirror, told to whoever records it: the finger in fractions of the picture, text, and keys.
    enum Input {
        case pointer(PointerPhase, CGPoint)
        case text(String)
        case key(DeviceKey)
    }

    var onInput: ((Input) -> Void)?

    /// A picture the design tools lay over the mirror in its own layers, and blend with it.
    var difference: MirrorDifference?
    var differencePath: String?

    /// Points are normalised to the picture: (0, 0) top left, (1, 1) bottom right.
    func pointer(_ phase: PointerPhase, at point: CGPoint) {
        onInput?(.pointer(phase, point))
        // a touch of the person's may take the keyboard away: it is read again before it is typed on
        if phase == .down, let device, device.isPhysical, device.platform == .ios { Task { await phoneTyper.forget(device) } }
        if phase == .up, phoneTypingUsed, let device, device.isPhysical, device.platform == .ios { scheduleKeyboardRead(device) }
        if let simInput, let size = frameSize {
            let mapped: SimulatorInputSession.Phase = switch phase {
            case .down: .down
            case .move: .move
            case .up: .up
            }
            let native = nativePoint(point)
            simInput.touch(mapped, x: native.x * size.width, y: native.y * size.height, width: size.width, height: size.height)
            return
        }
        if let scrcpy {
            let action: ScrcpySession.TouchAction = switch phase {
            case .down: .down
            case .move: .move
            case .up: .up
            }
            scrcpy.touch(action, x: point.x, y: point.y)
            return
        }
        switch phase {
        case .down:
            dragStart = (point, ContinuousClock.now)
        case .move:
            break
        case .up:
            guard let start = dragStart else { return }
            dragStart = nil
            finishGesture(from: start.point, to: point, duration: ContinuousClock.now - start.time)
        }
    }

    /// Whether the mirror can put two fingers on the screen: a simulator can, and so can an Android device when scrcpy carries the
    /// touches (`adb shell input` has no second finger).
    var supportsMultiTouch: Bool { state == .live && (simInput != nil || scrcpy != nil) }

    /// Two fingers at once, as shares of the picture. A pair goes down, moves and lifts together; it is not written down by a
    /// recording, which has steps for one finger only.
    func multiTouch(_ phase: PointerPhase, _ pair: TouchPair) {
        if let simInput, let size = frameSize {
            let mapped: SimulatorInputSession.Phase = switch phase {
            case .down: .down
            case .move: .move
            case .up: .up
            }
            let first = nativePoint(pair.first), second = nativePoint(pair.second)
            simInput.touch2(mapped, first: (first.x * size.width, first.y * size.height),
                            second: (second.x * size.width, second.y * size.height), width: size.width, height: size.height)
        } else if let scrcpy {
            let action: ScrcpySession.TouchAction = switch phase {
            case .down: .down
            case .move: .move
            case .up: .up
            }
            // the second finger lifts first, so the device sees the pair end the way a hand does
            let fingers = phase == .up ? [(1, pair.second), (0, pair.first)] : [(0, pair.first), (1, pair.second)]
            for (finger, point) in fingers { scrcpy.touch(action, x: point.x, y: point.y, finger: finger) }
        }
    }

    /// A point of the picture as shown, in the picture a simulator sends: its own, portrait one.
    private func nativePoint(_ point: CGPoint) -> CGPoint {
        switch simOrientation {
        case .portrait: point
        case .landscapeRight: CGPoint(x: 1 - point.y, y: point.x)
        case .landscapeLeft: CGPoint(x: point.y, y: 1 - point.x)
        }
    }

    private func finishGesture(from start: CGPoint, to end: CGPoint, duration: Duration) {
        guard let input, let target = deviceSize() else { return }
        func map(_ point: CGPoint) -> (x: Int, y: Int) {
            (Int((point.x * target.width).rounded()), Int((point.y * target.height).rounded()))
        }
        let moved = hypot((end.x - start.x) * target.width, (end.y - start.y) * target.height)
        Task {
            if moved < 12 && duration < .milliseconds(450) {
                try? await input.tap(x: map(end).x, y: map(end).y)
            } else {
                try? await input.swipe(from: map(start), to: map(end), duration: max(duration, .milliseconds(80)))
            }
        }
    }

    /// Screen size in the orientation currently shown.
    private func deviceSize() -> CGSize? {
        guard let screen = screenSize else { return displaySize }
        guard let frame = displaySize else { return CGSize(width: screen.width, height: screen.height) }
        let landscape = frame.width > frame.height
        let shortSide = Double(min(screen.width, screen.height))
        let longSide = Double(max(screen.width, screen.height))
        return landscape ? CGSize(width: longSide, height: shortSide) : CGSize(width: shortSide, height: longSide)
    }
}

extension AVSampleBufferDisplayLayer: FrameDisplay {
    public func enqueue(_ frame: VideoFrame) { enqueue(frame.sampleBuffer) }
}
