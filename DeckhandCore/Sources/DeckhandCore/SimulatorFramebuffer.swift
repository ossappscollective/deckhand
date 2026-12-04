import CoreMedia
import CoreVideo
import Foundation
import IOSurface
import ObjectiveC

/// Where the private frameworks that carry a simulator's screen are.
enum SimulatorKitPaths {
    /// CoreSimulator lives outside Xcode; the place moved between Xcode versions.
    static let coreSimulator = [
        "/Library/Developer/PrivateFrameworks/CoreSimulator.framework/CoreSimulator",
        "/Library/PrivateFrameworks/CoreSimulator.framework/CoreSimulator"
    ]

    /// SimulatorKit is inside Xcode: under the developer directory up to Xcode 26, and in `SharedFrameworks` next to
    /// it from Xcode 27.
    static func simulatorKit(developerDirectory: String) -> [String] {
        let developer = developerDirectory as NSString
        let contents = developer.deletingLastPathComponent as NSString
        let suffix = "SimulatorKit.framework/SimulatorKit"
        return [developer.appendingPathComponent("Library/PrivateFrameworks/\(suffix)"),
                contents.appendingPathComponent("SharedFrameworks/\(suffix)")]
    }
}

/// Picks which of a simulator's framebuffer planes is the screen: the largest one. Others are overlays, or the
/// second panel of a foldable.
enum FramebufferPick {
    static func index(of sizes: [(width: Int, height: Int)]) -> Int? {
        var best: Int?
        var area = 0
        for (index, size) in sizes.enumerated() where size.width * size.height > area {
            best = index
            area = size.width * size.height
        }
        return best
    }
}

/// Turns the simulator's own framebuffer (an `IOSurface` in GPU memory) into frames for an
/// `AVSampleBufferDisplayLayer`, without copying a pixel.
final class IOSurfaceFrameConverter {
    private var format: CMVideoFormatDescription?
    private var formatKey = (width: 0, height: 0, pixelFormat: OSType(0))

    func frame(surface: IOSurfaceRef) -> VideoFrame? {
        let width = IOSurfaceGetWidth(surface)
        let height = IOSurfaceGetHeight(surface)
        guard width > 0, height > 0 else { return nil }
        var buffer: Unmanaged<CVPixelBuffer>?
        guard CVPixelBufferCreateWithIOSurface(kCFAllocatorDefault, surface, nil, &buffer) == kCVReturnSuccess,
              let pixels = buffer?.takeRetainedValue() else { return nil }

        let key = (width: width, height: height, pixelFormat: CVPixelBufferGetPixelFormatType(pixels))
        if format == nil || key != formatKey {
            var description: CMVideoFormatDescription?
            guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixels,
                                                               formatDescriptionOut: &description) == noErr,
                  let description else { return nil }
            format = description
            formatKey = key
        }
        guard let format else { return nil }

        var sample: CMSampleBuffer?
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .invalid, decodeTimeStamp: .invalid)
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixels,
                                                       formatDescription: format, sampleTiming: &timing,
                                                       sampleBufferOut: &sample) == noErr, let sample else { return nil }
        markDisplayImmediately(sample)
        return VideoFrame(sampleBuffer: sample, width: width, height: height)
    }
}

/// Live view of an iOS simulator taken from the simulator's own framebuffer, through the private SimulatorKit the
/// Simulator app and Device Hub draw with: the simulator says when it composed a frame, and Deckhand shows that
/// surface as it is. Nothing is encoded or decoded, and no helper program runs. The private classes may change with
/// an Xcode; when they do, `start` ends with a message and the caller uses another engine (`SimulatorMirrorSession`).
public final class SimulatorFrameStream: @unchecked Sendable {
    private let udid: String
    private let queue = DispatchQueue(label: "deckhand.simulator.frames", qos: .userInteractive)
    private let lock = NSLock()
    private var stopped = false

    // touched on `queue` only
    private var descriptors: [NSObject] = []
    private var registrations: [(descriptor: NSObject, uuid: NSUUID)] = []
    private var idleTimer: DispatchSourceTimer?
    private var capturePending = false
    private var emptyCaptures = 0
    private var produced = false
    private let converter = IOSurfaceFrameConverter()
    private var onFrame: (@Sendable (VideoFrame) -> Void)?
    private var onEnd: (@Sendable (String?) -> Void)?

    /// How often a screen that does not change is shown again, so the pane is never left black, and a gone simulator
    /// is noticed.
    private static let idleInterval: DispatchTimeInterval = .milliseconds(200)
    private static let emptyCapturesBeforeEnd = 25

    public init(udid: String) {
        self.udid = udid
    }

    /// Whether this Mac has the frameworks to stream from.
    public static func isAvailable() -> Bool {
        loadFrameworks() == nil
    }

    /// `onEnd` gets a message when the stream could not start or died; nil after `stop()`.
    public func start(onFrame: @escaping @Sendable (VideoFrame) -> Void, onEnd: @escaping @Sendable (String?) -> Void) {
        lock.withLock { stopped = false }
        queue.async { [self] in
            self.onFrame = onFrame
            self.onEnd = onEnd
            if let message = wire() { finish(message) }
        }
    }

    public func stop() {
        lock.withLock { stopped = true }
        queue.async { [self] in tearDown() }
    }

    private var isStopped: Bool { lock.withLock { stopped } }

    // MARK: Frameworks

    private static let loadLock = NSLock()
    private nonisolated(unsafe) static var loadResult: String??

    /// Loads CoreSimulator and SimulatorKit once; the problem, or nil.
    private static func loadFrameworks() -> String? {
        loadLock.withLock {
            if let loadResult { return loadResult }
            let result = loadFrameworksNow()
            loadResult = .some(result)
            return result
        }
    }

    private static func loadFrameworksNow() -> String? {
        guard SimulatorKitPaths.coreSimulator.contains(where: { dlopen($0, RTLD_NOW | RTLD_GLOBAL) != nil })
        else { return "CoreSimulator is not on this Mac" }
        for developer in developerDirectories() {
            for path in SimulatorKitPaths.simulatorKit(developerDirectory: developer)
            where FileManager.default.fileExists(atPath: path) && dlopen(path, RTLD_NOW | RTLD_GLOBAL) != nil {
                loadedDeveloperDirectory = developer
                return nil
            }
        }
        return "SimulatorKit was not found in Xcode"
    }

    private nonisolated(unsafe) static var loadedDeveloperDirectory = ""

    /// The selected Xcode first, then the ones in /Applications.
    private static func developerDirectories() -> [String] {
        var directories: [String] = []
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select")
        process.arguments = ["-p"]
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        if (try? process.run()) != nil {
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            if let selected = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !selected.isEmpty {
                directories.append(selected)
            }
        }
        let applications = (try? FileManager.default.contentsOfDirectory(atPath: "/Applications")) ?? []
        for name in applications.sorted() where name.hasPrefix("Xcode") && name.hasSuffix(".app") {
            directories.append("/Applications/\(name)/Contents/Developer")
        }
        return directories
    }

    // MARK: Wiring

    /// Finds the simulator's screen and subscribes to it; a message when that cannot be done.
    private func wire() -> String? {
        if let problem = Self.loadFrameworks() { return problem }
        guard let device = Self.device(udid: udid) else { return "The simulator is not known to CoreSimulator" }
        guard let io = device.perform(NSSelectorFromString("io"))?.takeUnretainedValue() as? NSObject else {
            return "The simulator has no display to read"
        }
        var found = Self.framebufferDescriptors(io: io)
        if found.isEmpty {
            io.perform(NSSelectorFromString("updateIOPorts"))
            found = Self.framebufferDescriptors(io: io)
        }
        guard !found.isEmpty else { return "The simulator has no framebuffer yet" }
        descriptors = found

        let registerSelector = NSSelectorFromString("registerScreenCallbacksWithUUID:callbackQueue:frameCallback:" +
                                                    "surfacesChangedCallback:propertiesChangedCallback:")
        for descriptor in found {
            guard descriptor.responds(to: registerSelector),
                  let implementation = class_getMethodImplementation(type(of: descriptor), registerSelector) else {
                return "This Xcode does not offer the simulator's screen callbacks"
            }
            let uuid = NSUUID()
            let changed: @convention(block) () -> Void = { [weak self] in self?.requestCapture() }
            let unchanged: @convention(block) () -> Void = {}
            typealias Register = @convention(c) (AnyObject, Selector, AnyObject, AnyObject, AnyObject, AnyObject, AnyObject) -> Void
            unsafeBitCast(implementation, to: Register.self)(descriptor, registerSelector, uuid, queue,
                                                              changed as AnyObject, changed as AnyObject,
                                                              unchanged as AnyObject)
            registrations.append((descriptor, uuid))
        }

        // surfaces often exist only after the callbacks are registered, and a still screen sends nothing
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: Self.idleInterval)
        timer.setEventHandler { [weak self] in self?.requestCapture() }
        timer.resume()
        idleTimer = timer
        return nil
    }

    private static let deviceLock = NSLock()

    /// SimulatorKit reads a device's ports through file handles it closes as it goes, so one lookup at a time.
    private static func device(udid: String) -> NSObject? {
        deviceLock.withLock {
            guard let contextClass = NSClassFromString("SimServiceContext"),
                  let metaclass = object_getClass(contextClass) else { return nil }
            let contextSelector = NSSelectorFromString("sharedServiceContextForDeveloperDir:error:")
            guard let contextImplementation = class_getMethodImplementation(metaclass, contextSelector) else { return nil }
            typealias ContextFunction = @convention(c) (AnyClass, Selector, AnyObject, AutoreleasingUnsafeMutablePointer<NSError?>) -> AnyObject?
            var error: NSError?
            guard let context = unsafeBitCast(contextImplementation, to: ContextFunction.self)(
                contextClass, contextSelector, loadedDeveloperDirectory as NSString, &error) as? NSObject else { return nil }

            let setSelector = NSSelectorFromString("defaultDeviceSetWithError:")
            guard let setImplementation = class_getMethodImplementation(type(of: context), setSelector) else { return nil }
            typealias SetFunction = @convention(c) (AnyObject, Selector, AutoreleasingUnsafeMutablePointer<NSError?>) -> AnyObject?
            guard let set = unsafeBitCast(setImplementation, to: SetFunction.self)(context, setSelector, &error) as? NSObject,
                  let devices = set.value(forKey: "availableDevices") as? [NSObject] else { return nil }
            return devices.first { ($0.value(forKey: "UDID") as? NSUUID)?.uuidString == udid }
        }
    }

    private static func framebufferDescriptors(io: NSObject) -> [NSObject] {
        deviceLock.withLock {
            guard let ports = io.value(forKey: "deviceIOPorts") as? [NSObject] else { return [] }
            let identifier = NSSelectorFromString("portIdentifier")
            let descriptorSelector = NSSelectorFromString("descriptor")
            let surfaceSelector = NSSelectorFromString("framebufferSurface")
            return ports.compactMap { port in
                guard port.responds(to: identifier),
                      let name = port.perform(identifier)?.takeUnretainedValue(),
                      "\(name)" == "com.apple.framebuffer.display",
                      port.responds(to: descriptorSelector),
                      let descriptor = port.perform(descriptorSelector)?.takeUnretainedValue() as? NSObject,
                      descriptor.responds(to: surfaceSelector) else { return nil }
                return descriptor
            }
        }
    }

    // MARK: Capturing

    /// Asks for the current picture unless a request is already waiting: the simulator can compose faster than the
    /// pictures are taken, and each one costs a round trip to CoreSimulator.
    private func requestCapture() {
        guard !capturePending, !isStopped else { return }
        capturePending = true
        queue.async { [self] in
            capturePending = false
            autoreleasepool { capture() }
        }
    }

    private func capture() {
        guard !isStopped, onFrame != nil else { return }
        let selector = NSSelectorFromString("framebufferSurface")
        var surfaces: [IOSurfaceRef] = []
        for descriptor in descriptors {
            guard let object = descriptor.perform(selector)?.takeUnretainedValue() else { continue }
            surfaces.append(unsafeDowncast(object, to: IOSurfaceRef.self))
        }
        let sizes = surfaces.map { (width: IOSurfaceGetWidth($0), height: IOSurfaceGetHeight($0)) }
        guard let index = FramebufferPick.index(of: sizes), let frame = converter.frame(surface: surfaces[index]) else {
            emptyCaptures += 1
            if emptyCaptures >= Self.emptyCapturesBeforeEnd {
                finish(produced ? "The simulator stopped streaming its screen" : "The simulator did not deliver any picture")
            }
            return
        }
        emptyCaptures = 0
        produced = true
        onFrame?(frame)
    }

    private func finish(_ message: String) {
        let end = onEnd
        let wasStopped = isStopped
        tearDown()
        if !wasStopped { end?(message) }
    }

    private func tearDown() {
        idleTimer?.cancel()
        idleTimer = nil
        let unregister = NSSelectorFromString("unregisterScreenCallbacksWithUUID:")
        for registration in registrations where registration.descriptor.responds(to: unregister) {
            registration.descriptor.perform(unregister, with: registration.uuid)
        }
        registrations.removeAll()
        descriptors.removeAll()
        onFrame = nil
        onEnd = nil
    }
}
