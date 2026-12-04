import Foundation
import Observation

/// What is armed right now (a simulator can be armed with no camera running: see `keepReady`), kept where the quit
/// handler can reach it without the main actor.
final class ArmedCamera: @unchecked Sendable {
    static let shared = ArmedCamera()

    private let lock = NSLock()
    private var entries: [String: (dylib: String, injection: SimulatorInjection)] = [:]

    func set(_ udid: String, _ dylib: String, _ injection: SimulatorInjection) {
        lock.withLock { entries[udid] = (dylib, injection) }
    }

    func clear(_ udid: String) {
        lock.withLock { entries[udid] = nil }
    }

    /// Returns false when disarming any failed, so the caller can keep the owner and report it.
    @discardableResult
    func disarmAll() -> Bool {
        let all = lock.withLock { entries }
        var allDone = true
        for (udid, entry) in all {
            do {
                try entry.injection.disarm(entry.dylib, on: udid)
                clear(udid)
            } catch {
                allDone = false
            }
        }
        return allDone
    }
}

/// An app that looked for the camera in a simulator, and what to offer about it.
public struct CameraPrompt: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        /// No camera is running: offer to start one, and to restart the app so it sees it.
        case start
        /// The camera is running but the app began before it did, so it has not seen it: offer to restart the app.
        case relaunch
    }

    public let deviceId: String
    public let request: CameraRequest
    public let kind: Kind
}

/// When a process began, for telling an app that started before the camera did from one that started after.
public enum ProcessStart {
    public static func date(ofPid pid: Int) -> Date? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(Int32(pid), PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return Date(timeIntervalSince1970: Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1e6)
    }
}

/// Feeds a Mac webcam, a still or a looping video into the iOS apps of one simulator.
///
/// The camera only exists for apps launched after `start`: dyld honours the injected library at exec time.
@MainActor
@Observable
public final class VirtualCameraViewModel {
    public enum Phase: Equatable, Sendable {
        case idle
        case starting
        case streaming
    }

    public private(set) var phase: Phase = .idle
    public private(set) var activeDeviceId: String?
    public private(set) var source: CameraSource?
    public private(set) var framesPerSecond: Double = 0
    public private(set) var error: String?
    /// A stop that failed: the simulator may still inject the library, so another start is refused until it succeeds.
    public private(set) var cleanupRequired = false
    public private(set) var webcams: [WebcamInfo] = []
    public private(set) var isLibraryAvailable: Bool
    /// An app in a simulator is looking for the camera and none is running: the view offers to start one.
    public private(set) var prompt: CameraPrompt?
    /// Deckhand may not read the Mac's cameras: the view sends the person to System Settings.
    public private(set) var needsMacCameraAccess = false
    /// The source last started, offered again when an app asks for the camera.
    public private(set) var lastSource: CameraSource?

    public var flags = CameraFlags() {
        didSet { renderer?.flags = flags }
    }

    private let dylib: VirtualCameraDylib
    private let injection: SimulatorInjection
    private let bufferPath: String
    private let makeProducer: @Sendable (CameraSource) -> any CameraFrameProducing
    private let listWebcams: @Sendable () -> [WebcamInfo]
    private var producer: (any CameraFrameProducing)?
    private var buffer: SharedFrameBuffer?
    private var renderer: FrameRenderer?
    /// Simulators the library is armed in, with the library and when: an app that began after that sees the camera.
    private var armed: [String: (library: String, at: Date)] = [:]
    /// Simulators that keep the library armed with no camera running, so a camera started later reaches the apps
    /// already open in them.
    private var keepReadyIds = Set<String>()
    private var rateTask: Task<Void, Never>?
    private var watchers: [String: CameraRequestWatcher] = [:]
    /// The app of each simulator that asked last, so a camera started by hand can offer to restart it.
    private var lastRequests: [String: CameraRequest] = [:]
    private let processStarted: @Sendable (Int) -> Date?
    private var declinedApps = Set<String>()

    public init(dylib: VirtualCameraDylib = VirtualCameraDylib(),
                injection: SimulatorInjection = SimulatorInjection(),
                bufferPath: String = SharedFrameLayout.path,
                makeProducer: @escaping @Sendable (CameraSource) -> any CameraFrameProducing = CameraProducers.make,
                listWebcams: @escaping @Sendable () -> [WebcamInfo] = WebcamInfo.available,
                processStarted: @escaping @Sendable (Int) -> Date? = ProcessStart.date(ofPid:)) {
        self.processStarted = processStarted
        self.dylib = dylib
        self.injection = injection
        self.bufferPath = bufferPath
        self.makeProducer = makeProducer
        self.listWebcams = listWebcams
        isLibraryAvailable = dylib.isAvailable
    }

    public func refreshAvailability() {
        isLibraryAvailable = dylib.isAvailable
    }

    /// Fills the camera picker. Called only when the Camera section opens.
    public func loadWebcams() {
        webcams = listWebcams()
    }

    public func isActive(on device: Device) -> Bool {
        activeDeviceId == device.id && phase != .idle
    }

    /// `offerRelaunch` is off when the caller restarts the app itself.
    public func start(on device: Device, source: CameraSource, offerRelaunch: Bool = true) async {
        guard phase == .idle, !cleanupRequired else {
            error = cleanupRequired ? "The last camera could not be stopped. Stop it again first." : "A camera is already running"
            return
        }
        guard device.platform == .ios, !device.isPhysical, device.state == .running else {
            error = "Start an iOS simulator first"
            return
        }
        if case .webcam = source, !(await hasMacCameraAccess()) { return }
        phase = .starting
        error = nil
        activeDeviceId = device.id
        self.source = source
        lastSource = source
        if prompt?.deviceId == device.id { prompt = nil }
        do {
            let buffer = try SharedFrameBuffer(path: bufferPath)
            self.buffer = buffer
            let renderer = FrameRenderer(buffer: buffer, flags: flags)
            self.renderer = renderer
            try await arm(device.id)

            let producer = makeProducer(source)
            self.producer = producer
            try await producer.start { image in renderer.render(image) }
            phase = .streaming
            startRateLoop(renderer)
            // an app that began before the library was armed has not seen the camera: it has to start again
            if offerRelaunch, let request = lastRequests[device.id], !sawCamera(request, on: device.id) {
                prompt = CameraPrompt(deviceId: device.id, request: request, kind: .relaunch)
            }
        } catch {
            self.error = ErrorMessage.friendly(error)
            await stop()
        }
    }

    public func stop() async {
        let failure = error
        rateTask?.cancel()
        rateTask = nil
        producer?.stop()
        producer = nil
        renderer = nil
        buffer?.close()
        buffer = nil
        framesPerSecond = 0
        if prompt?.kind == .relaunch { prompt = nil }

        var cleanupError: String?
        // a simulator kept ready stays armed: apps already open there get the next camera without a restart
        if let udid = activeDeviceId, armed[udid] != nil, !keepReadyIds.contains(udid) {
            do {
                try await disarm(udid)
            } catch {
                cleanupError = "Could not remove the camera from the simulator: \(ErrorMessage.friendly(error)). Stop again to retry."
            }
        }
        if let cleanupError {
            cleanupRequired = true
            error = cleanupError
        } else {
            cleanupRequired = false
            error = failure
            activeDeviceId = nil
            source = nil
        }
        phase = .idle
    }

    // MARK: Ready

    /// Arms the library in this simulator with no camera running, and keeps it armed while the simulator is shown. Apps
    /// that start from now on get a camera that shows nothing until one is started here, and the camera started then
    /// reaches them with no restart. Without this the library is armed only while a camera runs, and an app has to
    /// start after that.
    public func keepReady(on device: Device) async {
        guard device.platform == .ios, !device.isPhysical, device.state == .running, isLibraryAvailable,
              !cleanupRequired else { return }
        keepReadyIds.insert(device.id)
        if armed[device.id] == nil { SharedFrameBuffer.clear(path: bufferPath) }
        do {
            try await arm(device.id)
        } catch {
            keepReadyIds.remove(device.id)
            self.error = ErrorMessage.friendly(error)
        }
    }

    /// Takes the library out of this simulator unless a camera is running in it.
    public func releaseReady(_ deviceId: String) async {
        keepReadyIds.remove(deviceId)
        guard armed[deviceId] != nil, !(activeDeviceId == deviceId && phase != .idle) else { return }
        do {
            try await disarm(deviceId)
        } catch {
            cleanupRequired = true
            activeDeviceId = deviceId
            self.error = "Could not remove the camera from the simulator: \(ErrorMessage.friendly(error)). Stop to retry."
        }
    }

    public func isReady(_ deviceId: String) -> Bool {
        armed[deviceId] != nil && !(activeDeviceId == deviceId && phase != .idle)
    }

    private func arm(_ udid: String) async throws {
        // the simulator forgets what was armed when it shuts down: believe it, not the record
        if let entry = armed[udid] {
            let stillArmed = (try? await Task.detached { [injection] in try injection.isArmed(entry.library, on: udid) }.value) ?? false
            if stillArmed { return }
            armed[udid] = nil
            ArmedCamera.shared.clear(udid)
        }
        let library = try dylib.install()
        try await Task.detached { [injection] in try injection.arm(library, on: udid) }.value
        armed[udid] = (library, Date())
        ArmedCamera.shared.set(udid, library, injection)
    }

    private func disarm(_ udid: String) async throws {
        guard let entry = armed[udid] else { return }
        try await Task.detached { [injection] in try injection.disarm(entry.library, on: udid) }.value
        armed[udid] = nil
        ArmedCamera.shared.clear(udid)
    }

    /// Whether the app began after the library was armed, so it has the camera.
    private func sawCamera(_ request: CameraRequest, on udid: String) -> Bool {
        guard let armedAt = armed[udid]?.at, let began = processStarted(request.pid) else { return false }
        return began >= armedAt
    }

    // MARK: Apps asking for the camera

    /// Starts or stops listening for apps of this simulator that look for a camera.
    public func watchRequests(on device: Device) {
        guard device.platform == .ios, !device.isPhysical, device.state == .running else {
            stopWatching(device.id)
            return
        }
        guard watchers[device.id] == nil else { return }
        let watcher = CameraRequestWatcher(udid: device.id)
        watchers[device.id] = watcher
        watcher.start { [weak self] request in
            Task { @MainActor in self?.received(request, on: device.id) }
        }
    }

    public func stopWatching(_ deviceId: String) {
        watchers.removeValue(forKey: deviceId)?.stop()
        lastRequests[deviceId] = nil
        if prompt?.deviceId == deviceId { prompt = nil }
    }

    /// `declineApp` keeps the question from coming back for that app until Deckhand quits.
    public func dismissPrompt(declineApp: Bool = false) {
        if declineApp, let prompt { declinedApps.insert(prompt.request.bundleId ?? prompt.request.appName) }
        prompt = nil
    }

    /// What to offer when an app asks: the last source, else the Mac's default camera.
    public func suggestedSource() -> CameraSource? {
        if let lastSource { return lastSource }
        let cameras = webcams.isEmpty ? listWebcams() : webcams
        return (cameras.first(where: \.isDefault) ?? cameras.first).map { CameraSource.webcam(deviceUID: $0.id) }
    }

    public func acknowledgeMacCameraAccess() {
        needsMacCameraAccess = false
    }

    private func received(_ request: CameraRequest, on deviceId: String) {
        guard watchers[deviceId] != nil, !cleanupRequired else { return }
        lastRequests[deviceId] = request
        guard !declinedApps.contains(request.bundleId ?? request.appName) else { return }
        if phase == .idle {
            prompt = CameraPrompt(deviceId: deviceId, request: request, kind: .start)
        } else if activeDeviceId == deviceId, phase == .streaming, !sawCamera(request, on: deviceId) {
            prompt = CameraPrompt(deviceId: deviceId, request: request, kind: .relaunch)
        }
    }

    /// Asks the system once; when the answer is no, says so instead of arming a camera that cannot produce a picture.
    private func hasMacCameraAccess() async -> Bool {
        if await CameraAccess.request() { return true }
        error = CameraSourceError.cameraDenied.description
        needsMacCameraAccess = true
        return false
    }

    /// For quitting the app: removes the injection even though no run loop is left to await anything.
    public nonisolated static func disarmForQuit() {
        ArmedCamera.shared.disarmAll()
    }

    private func startRateLoop(_ renderer: FrameRenderer) {
        rateTask = Task { [weak self] in
            var last = ContinuousClock.now
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                let now = ContinuousClock.now
                let seconds = Double((now - last).components.seconds) + Double((now - last).components.attoseconds) / 1e18
                last = now
                self?.framesPerSecond = Double(renderer.takeFrameCount()) / max(seconds, 0.001)
            }
        }
    }
}
