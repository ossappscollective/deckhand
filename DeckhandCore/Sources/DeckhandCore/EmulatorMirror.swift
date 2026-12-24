import Accelerate
import CoreMedia
import CoreVideo
import Foundation

/// Turns the emulator's RGBA pictures into pixel buffers that an `AVSampleBufferDisplayLayer` shows as they are: no
/// encoder on the device or the Mac, and no decoder.
final class RGBAFrameConverter {
    private var pool: CVPixelBufferPool?
    private var size = (width: 0, height: 0)
    private var format: CMVideoFormatDescription?

    /// The pictures alive at once. One is shown, a few wait in the display, and one waits for the display to wake up: a
    /// picture that cannot get a buffer is left out, instead of the pool growing for as long as the display holds them.
    static let maxBuffers = 8

    /// How long a picture waits for a buffer to come back when all of them are out. The emulator sends nothing while its
    /// screen stays as it is, so a picture that is left out can be the last one: better to hold the reader (the emulator
    /// waits for it) than to show an old screen. Zero leaves the picture out at once.
    var patience: TimeInterval = 0

    func frame(width: Int, height: Int, rgba: UnsafeRawBufferPointer) -> VideoFrame? {
        guard width > 0, height > 0, rgba.count == width * height * 4, let base = rgba.baseAddress,
              prepare(width: width, height: height), let pool, let format else { return nil }

        var buffer: CVPixelBuffer?
        let limit = [kCVPixelBufferPoolAllocationThresholdKey: Self.maxBuffers] as CFDictionary
        let deadline = Date(timeIntervalSinceNow: patience)
        var created = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(kCFAllocatorDefault, pool, limit, &buffer)
        while created == kCVReturnWouldExceedAllocationThreshold, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.005)
            created = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(kCFAllocatorDefault, pool, limit, &buffer)
        }
        guard created == kCVReturnSuccess,
              let buffer,
              CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess,
              let destination = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        // the display wants BGRA; the emulator sends RGBA
        var source = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: base), height: vImagePixelCount(height),
                                   width: vImagePixelCount(width), rowBytes: width * 4)
        var target = vImage_Buffer(data: destination, height: vImagePixelCount(height), width: vImagePixelCount(width),
                                   rowBytes: CVPixelBufferGetBytesPerRow(buffer))
        let swapped = vImagePermuteChannels_ARGB8888(&source, &target, [2, 1, 0, 3], vImage_Flags(kvImageNoFlags))
        CVPixelBufferUnlockBaseAddress(buffer, [])
        guard swapped == kvImageNoError else { return nil }

        var sample: CMSampleBuffer?
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .invalid, decodeTimeStamp: .invalid)
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: buffer,
                                                       formatDescription: format, sampleTiming: &timing,
                                                       sampleBufferOut: &sample) == noErr, let sample else { return nil }
        markDisplayImmediately(sample)
        return VideoFrame(sampleBuffer: sample, width: width, height: height)
    }

    /// Buffers are recycled through a pool; a new size (the screen turned) makes a new pool.
    private func prepare(width: Int, height: Int) -> Bool {
        if pool != nil, size == (width, height) { return true }
        let attributes: [CFString: Any] = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                                           kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: height,
                                           kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any]]
        var newPool: CVPixelBufferPool?
        guard CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attributes as CFDictionary, &newPool) == kCVReturnSuccess,
              let newPool else { return false }
        var sample: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, newPool, &sample) == kCVReturnSuccess, let sample else {
            return false
        }
        var description: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: sample,
                                                           formatDescriptionOut: &description) == noErr else { return false }
        pool = newPool
        format = description
        size = (width, height)
        return true
    }
}

/// Live view of an emulator's screen, pulled from the emulator's own gRPC server (`streamScreenshot`) instead of an
/// encoder running inside the emulated device. The emulator's software H.264 encoder shares the guest's CPU and
/// stutters under load; the framebuffer it already has does not. Input is not part of this: see `ScrcpySession`.
public final class EmulatorFrameStream: @unchecked Sendable {
    private let serial: String
    private let maxDimension: Int
    private let locate: @Sendable (String) -> EmulatorEndpoint?
    private let lock = NSLock()
    private var thread: Thread?
    private var call: GrpcCall?
    private var stopped = false

    private enum Ending {
        case stopped
        case failed(String, producedPicture: Bool)
    }

    /// `maxDimension` is the box (in pixels) the picture is scaled to fit in by the emulator; 0 keeps the screen's size.
    public init(serial: String, maxDimension: Int = 1600,
                locate: @escaping @Sendable (String) -> EmulatorEndpoint? = { EmulatorEndpoint.locate(serial: $0) }) {
        self.serial = serial
        self.maxDimension = maxDimension
        self.locate = locate
    }

    /// Whether this emulator has a gRPC server to stream from.
    public static func isAvailable(serial: String) -> Bool {
        EmulatorEndpoint.locate(serial: serial) != nil
    }

    /// `onEnd` gets a message when the stream could not start or kept dying; nil after `stop()`.
    public func start(onFrame: @escaping @Sendable (VideoFrame) -> Void, onEnd: @escaping @Sendable (String?) -> Void) {
        let thread = Thread { [self] in supervise(onFrame: onFrame, onEnd: onEnd) }
        thread.name = "deckhand.emulator.video"
        thread.qualityOfService = .userInteractive
        lock.withLock {
            stopped = false
            self.thread = thread
        }
        thread.start()
    }

    public func stop() {
        let call = lock.withLock {
            stopped = true
            return self.call
        }
        call?.cancel()
    }

    private var isStopped: Bool { lock.withLock { stopped } }

    /// Runs the stream, and runs it again after it drops (the emulator restarted, the connection broke). Before the
    /// first picture there is one retry only, so a device that cannot stream is left to the caller's fallback.
    private func supervise(onFrame: @escaping @Sendable (VideoFrame) -> Void, onEnd: @escaping @Sendable (String?) -> Void) {
        var policy = ReconnectPolicy()
        var everProduced = false
        var initialFailures = 0
        while !isStopped {
            let ending = runOnce(onFrame: onFrame)
            guard case .failed(let message, let produced) = ending, !isStopped else { return }
            everProduced = everProduced || produced
            let delay: Duration?
            if everProduced {
                delay = policy.delayAfterFailure()
            } else {
                initialFailures += 1
                delay = initialFailures < 2 ? .milliseconds(300) : nil
            }
            guard let delay else {
                onEnd(message)
                return
            }
            Thread.sleep(forTimeInterval: Double(delay.components.seconds) + Double(delay.components.attoseconds) / 1e18)
        }
    }

    private func runOnce(onFrame: @escaping @Sendable (VideoFrame) -> Void) -> Ending {
        guard let endpoint = locate(serial) else {
            return .failed("This emulator has no gRPC server to stream from", producedPicture: false)
        }
        let converter = RGBAFrameConverter()
        converter.patience = 0.25
        var produced = false
        let request = EmulatorProtobuf.imageFormat(.rgba8888, width: maxDimension, height: maxDimension)
        let handle: (UnsafeRawBufferPointer) -> Bool = { [self] message in
            guard let image = EmulatorProtobuf.parseImage(message), image.encoding == EmulatorProtobuf.ImageEncoding.rgba8888.rawValue,
                  image.pixels.upperBound <= message.count,
                  let frame = converter.frame(width: image.width, height: image.height,
                                              rgba: UnsafeRawBufferPointer(rebasing: message[image.pixels])) else {
                return !isStopped
            }
            produced = true
            onFrame(frame)
            return !isStopped
        }

        // a screen that does not change sends nothing: ask for the picture it has, so the pane is not left black
        let snapshot = GrpcCall(endpoint: endpoint)
        let stream = GrpcCall(endpoint: endpoint)
        let abandoned = lock.withLock {
            if stopped { return true }
            call = stream
            return false
        }
        if abandoned { return .stopped }
        try? snapshot.run(method: "getScreenshot", request: request, onMessage: handle)
        do {
            try stream.run(method: "streamScreenshot", request: request, onMessage: handle)
        } catch {
            if isStopped { return .stopped }
            return .failed(ErrorMessage.friendly(error), producedPicture: produced)
        }
        if isStopped { return .stopped }
        return .failed(produced ? "The emulator stopped streaming its screen" : "The emulator did not deliver any picture",
                       producedPicture: produced)
    }
}
