import AVFoundation
import CoreMedia
import Foundation
import Testing
@testable import DeckhandCore

// What keeps a live mirror from growing without bound while its display is not drawing, its main actor is busy, or its
// reader is slow.

/// A display that is ready or not as the test says, and keeps what it is given.
private final class FakeDisplay: FrameDisplay, @unchecked Sendable {
    private let lock = NSLock()
    private var ready = true
    private var handler: (@Sendable () -> Void)?
    private var queue: DispatchQueue?
    private(set) var shown: [VideoFrame] = []
    private(set) var requests = 0
    private(set) var stops = 0

    var isReadyForMoreMediaData: Bool { lock.withLock { ready } }

    /// Makes the first `enqueue` slow, as a busy display is: it is in the call for a while.
    private var slowFirst = false
    private(set) var inFirstEnqueue = false
    func makeFirstEnqueueSlow() { lock.withLock { slowFirst = true } }

    func enqueue(_ frame: VideoFrame) {
        let slow: Bool = lock.withLock {
            defer { slowFirst = false }
            if slowFirst { inFirstEnqueue = true }
            return slowFirst
        }
        if slow { Thread.sleep(forTimeInterval: 0.3) }
        lock.withLock { shown.append(frame) }
    }

    func requestMediaDataWhenReady(on queue: DispatchQueue, using handler: @escaping @Sendable () -> Void) {
        lock.withLock {
            requests += 1
            self.queue = queue
            self.handler = handler
        }
    }

    func stopRequestingMediaData() {
        lock.withLock {
            stops += 1
            handler = nil
        }
    }

    func setReady(_ value: Bool) { lock.withLock { ready = value } }

    /// The display wakes up: it is ready, and calls whoever asked to be told.
    func wakeUp() {
        let (queue, handler): (DispatchQueue?, (@Sendable () -> Void)?) = lock.withLock {
            ready = true
            return (queue, handler)
        }
        if let queue, let handler { queue.async(execute: handler) }
    }

    var count: Int { lock.withLock { shown.count } }
    var hasHandler: Bool { lock.withLock { handler != nil } }
}

/// A picture of its own pixels, as the emulator and the simulator make them.
private func pictureFrame(_ converter: RGBAFrameConverter, width: Int = 4, height: Int = 4) -> VideoFrame? {
    [UInt8](repeating: 7, count: width * height * 4).withUnsafeBytes { converter.frame(width: width, height: height, rgba: $0) }
}

private let sps: [UInt8] = [0x67, 0x42, 0xc0, 0x29, 0x8d, 0x68, 0x09, 0x00, 0xa1, 0xa4, 0x20, 0x20, 0x20, 0x20, 0xf0, 0x88, 0x46, 0xa0]
private let pps: [UInt8] = [0x68, 0xce, 0x01, 0xa8, 0x35, 0xc8]
private let delta: [UInt8] = [0x41, 0x9a, 0x00, 0x04, 0x05, 0x9f, 0xff, 0xff, 0x04, 0x51, 0x40, 0x80]

/// A compressed frame, which depends on the ones before it.
private func compressedFrame() -> VideoFrame? {
    var builder = H264FrameBuilder()
    _ = builder.push(sps)
    _ = builder.push(pps)
    return builder.push(delta)
}

private func settle(_ condition: @autoclosure () -> Bool) async -> Bool {
    for _ in 0..<200 {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}

// MARK: Presenter

@Test func aReadyDisplayTakesEveryFrameAtOnce() throws {
    let display = FakeDisplay()
    let presenter = FramePresenter(display: display)
    let converter = RGBAFrameConverter()
    for _ in 0..<5 { presenter.present(try #require(pictureFrame(converter))) }
    #expect(display.count == 5)
    #expect(display.requests == 0)
    #expect(presenter.droppedCount == 0)
}

@Test func aDisplayThatIsNotReadyGetsNothingAndKeepsOnlyTheNewestPicture() async throws {
    let display = FakeDisplay()
    display.setReady(false)
    let presenter = FramePresenter(display: display)
    let converter = RGBAFrameConverter()
    // a frame per tick for a minute of 60 pictures a second: the display keeps none, and one waits
    var newest: VideoFrame?
    for _ in 0..<3600 {
        newest = try #require(pictureFrame(converter))
        presenter.present(newest!)
    }
    #expect(display.count == 0)
    #expect(presenter.droppedCount == 3599)
    #expect(await settle(display.requests == 1))

    display.wakeUp()
    #expect(await settle(display.count == 1))
    #expect(display.shown.first.map { $0.sampleBuffer === newest!.sampleBuffer } == true)
    // and it stops asking once nothing waits
    #expect(await settle(display.stops == 1 && !display.hasHandler))
}

@Test func theBuffersOfWaitingPicturesGoBackToThePool() async throws {
    // each picture holds a pixel buffer of several megabytes: if they piled up, the pool would run dry
    let display = FakeDisplay()
    display.setReady(false)
    let presenter = FramePresenter(display: display)
    let converter = RGBAFrameConverter()
    for _ in 0..<(RGBAFrameConverter.maxBuffers * 4) {
        presenter.present(try #require(pictureFrame(converter), "the pool ran dry: pictures piled up"))
    }
}

@Test func compressedFramesAreNeverHeldBack() async throws {
    // leaving one out of an H.264 stream garbles the picture until the next key frame
    let display = FakeDisplay()
    display.setReady(false)
    let presenter = FramePresenter(display: display)
    for _ in 0..<4 { presenter.present(try #require(compressedFrame())) }
    #expect(display.count == 4)
    #expect(display.requests == 0)
}

@Test func aPictureThatArrivesWhileTheDisplayIsReadyReplacesTheOneThatWaited() async throws {
    let display = FakeDisplay()
    display.setReady(false)
    let presenter = FramePresenter(display: display)
    let converter = RGBAFrameConverter()
    presenter.present(try #require(pictureFrame(converter)))
    #expect(await settle(display.requests == 1))
    display.setReady(true)
    let newer = try #require(pictureFrame(converter))
    presenter.present(newer)
    #expect(display.count == 1)
    #expect(display.shown.first.map { $0.sampleBuffer === newer.sampleBuffer } == true)
    // the display calls back later: the old picture is not shown behind the new one
    display.wakeUp()
    #expect(await settle(display.stops == 1))
    #expect(display.count == 1)
}

@Test func aPictureThatWaitedIsNotOvertakenByANewerOneWhileItGoesIn() async throws {
    // the display wakes up and takes the waiting picture slowly; the next picture arrives meanwhile: it goes in after it,
    // or the old one would show last and stay when the screen stops changing
    let display = FakeDisplay()
    display.setReady(false)
    let presenter = FramePresenter(display: display)
    let converter = RGBAFrameConverter()
    presenter.present(try #require(pictureFrame(converter)))
    #expect(await settle(display.requests == 1))
    display.makeFirstEnqueueSlow()
    display.wakeUp()
    #expect(await settle(display.inFirstEnqueue))
    let newer = try #require(pictureFrame(converter))
    presenter.present(newer)
    #expect(await settle(display.count == 2))
    #expect(display.shown.last.map { $0.sampleBuffer === newer.sampleBuffer } == true)
}

@Test func aDisplayThatWakesUpAgainAfterTheMirrorWasResetShowsNothingOld() async throws {
    let display = FakeDisplay()
    display.setReady(false)
    let presenter = FramePresenter(display: display)
    let converter = RGBAFrameConverter()
    presenter.present(try #require(pictureFrame(converter)))
    #expect(await settle(display.requests == 1))
    presenter.reset()
    #expect(await settle(display.stops == 1))
    display.wakeUp()
    try await Task.sleep(for: .milliseconds(50))
    #expect(display.count == 0)
    // and the mirror that starts next gets its pictures held and shown again
    display.setReady(false)
    let next = try #require(pictureFrame(converter))
    presenter.present(next)
    #expect(await settle(display.requests == 2))
    display.wakeUp()
    #expect(await settle(display.count == 1))
}

@Test func aRealDisplayLayerThatIsNotDrawnTakesWhatItIsGiven() throws {
    // the layer of the app, off screen: it drains by itself, and holds a handful of frames at most
    let layer = AVSampleBufferDisplayLayer()
    let presenter = FramePresenter(display: LayerDisplay(layer))
    let converter = RGBAFrameConverter()
    for _ in 0..<200 { _ = pictureFrame(converter).map(presenter.present) }
    #expect(layer.sampleBufferRenderer.status != .failed)
}

private final class LayerDisplay: FrameDisplay, @unchecked Sendable {
    private let layer: AVSampleBufferDisplayLayer
    init(_ layer: AVSampleBufferDisplayLayer) { self.layer = layer }
    var isReadyForMoreMediaData: Bool { layer.isReadyForMoreMediaData }
    func enqueue(_ frame: VideoFrame) { layer.enqueue(frame.sampleBuffer) }
    func requestMediaDataWhenReady(on queue: DispatchQueue, using handler: @escaping @Sendable () -> Void) {
        layer.requestMediaDataWhenReady(on: queue, using: handler)
    }
    func stopRequestingMediaData() { layer.stopRequestingMediaData() }
}

// MARK: Pixel buffer pool

@Test func theConverterRunsOutOfBuffersInsteadOfGrowing() throws {
    let converter = RGBAFrameConverter()
    var held: [VideoFrame] = []
    for _ in 0..<RGBAFrameConverter.maxBuffers { held.append(try #require(pictureFrame(converter))) }
    // everything is held by a display that does not draw: the next picture is left out
    #expect(pictureFrame(converter) == nil)
    #expect(pictureFrame(converter) == nil)
    // and the moment one is let go, pictures flow again
    held.removeFirst()
    #expect(pictureFrame(converter) != nil)
}

@Test func aPictureWaitsForABufferToComeBackInsteadOfBeingLeftOut() async throws {
    let converter = RGBAFrameConverter()
    // the release is 100 ms away, but on a busy runner (the whole suite runs at once) its task can start seconds late
    converter.patience = 20
    var held: [VideoFrame] = []
    for _ in 0..<RGBAFrameConverter.maxBuffers { held.append(try #require(pictureFrame(converter))) }
    // the display lets go of a picture a moment later
    let release = Task.detached {
        try? await Task.sleep(for: .milliseconds(100))
        held.removeFirst()
    }
    #expect(pictureFrame(converter) != nil)
    await release.value
    // and a display that never does leaves it out after the wait
    converter.patience = 0.05
    var more: [VideoFrame] = []
    while let frame = pictureFrame(converter) { more.append(frame) }
    #expect(pictureFrame(converter) == nil)
}

// MARK: Size relay

@Test func manyFramesWhileTheMainActorIsBusyAskForOneHop() {
    let relay = FrameSizeRelay()
    var hops = 0
    for _ in 0..<10_000 where relay.note(width: 1080, height: 2400) { hops += 1 }
    #expect(hops == 1)
    #expect(relay.take() == .init(width: 1080, height: 2400))
    // told once, and the same size is no news
    #expect(!relay.note(width: 1080, height: 2400))
    #expect(relay.take() == nil)
}

@Test func aNewSizeIsNewsAndTheLatestOneIsTheOneTold() {
    let relay = FrameSizeRelay()
    #expect(relay.note(width: 1080, height: 2400))
    #expect(relay.take() == .init(width: 1080, height: 2400))
    #expect(relay.note(width: 2400, height: 1080))
    #expect(!relay.note(width: 1080, height: 2400))
    #expect(!relay.note(width: 2400, height: 1080))
    #expect(relay.take() == .init(width: 2400, height: 1080))
}

@Test func theFirstFrameOfANewMirrorIsNews() {
    let relay = FrameSizeRelay()
    _ = relay.note(width: 10, height: 20)
    _ = relay.take()
    relay.reset()
    #expect(relay.note(width: 10, height: 20))
    #expect(relay.take() == .init(width: 10, height: 20))
}

// MARK: Byte streams

@Test func aStreamWithALimitEndsInsteadOfBufferingAProcessThatIsFasterThanItsReader() async throws {
    let streamer = ProcessByteStreamer(maxBufferedChunks: 8)
    // 400 MB at the speed of a pipe, read by a consumer that has not started yet
    let stream = streamer.stream("/usr/bin/head", ["-c", "400000000", "/dev/zero"])
    try await Task.sleep(for: .milliseconds(400))
    var received = 0
    var overrun = false
    do {
        for try await chunk in stream { received += chunk.count }
    } catch is ByteStreamOverrun {
        overrun = true
    }
    #expect(overrun)
    // what was read is the start of the stream, at most what the limit allows, nowhere near what was written
    #expect(received <= 8 * 1_048_576)
}

@Test func aStreamWithALimitDeliversAFastReadersBytesInOrderAndWhole() async throws {
    let streamer = ProcessByteStreamer(maxBufferedChunks: 512)
    var received = 0
    for try await chunk in streamer.stream("/usr/bin/head", ["-c", "100000", "/dev/zero"]) { received += chunk.count }
    #expect(received == 100_000)
}

@Test func aStreamWithoutALimitKeepsEverything() async throws {
    let data = try await ProcessByteStreamer().collect("/usr/bin/head", ["-c", "3000000", "/dev/zero"])
    #expect(data.count == 3_000_000)
}

private final class OverrunThenQuiet: ByteStreaming, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var starts = 0

    func stream(_ executable: String, _ arguments: [String]) -> AsyncThrowingStream<Data, Error> {
        let start = lock.withLock { () -> Int in
            starts += 1
            return starts
        }
        return AsyncThrowingStream { continuation in
            if start == 1 { continuation.finish(throwing: ByteStreamOverrun()) } else { continuation.finish() }
        }
    }
}

@Test func aBaguetteStreamThatFellBehindStartsAgainInsteadOfEnding() async throws {
    let streamer = OverrunThenQuiet()
    let session = SimulatorMirrorSession(executable: "/bin/baguette", udid: "U", streamer: streamer)
    let ended = Ended()
    session.start(onFrame: { _ in }, onEnd: { ended.set($0) })
    #expect(await settle(ended.message != nil))
    #expect(streamer.starts == 2)
    #expect(ended.message == "Baguette did not deliver any picture")
    session.stop()
}

private final class Ended: @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?
    var message: String? { lock.withLock { value } }
    func set(_ message: String?) { lock.withLock { value = message } }
}
