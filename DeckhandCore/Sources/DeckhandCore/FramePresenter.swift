import CoreMedia
import Dispatch
import Foundation

/// What `FramePresenter` needs of the thing that shows frames: an `AVSampleBufferDisplayLayer` in the app.
public protocol FrameDisplay: AnyObject {
    /// Whether the display takes another frame now. A layer that is not drawn (a hidden or covered window, a display
    /// asleep) stops taking them, and keeps whatever it is given.
    var isReadyForMoreMediaData: Bool { get }
    func enqueue(_ frame: VideoFrame)
    /// `handler` is called on `queue` while the display is ready, and over and over, so ask for it only while a frame waits.
    func requestMediaDataWhenReady(on queue: DispatchQueue, using handler: @escaping @Sendable () -> Void)
    func stopRequestingMediaData()
}

extension VideoFrame {
    /// Whether the frame is a whole picture (pixels) that a newer one can replace. A compressed frame depends on the
    /// ones before it: leaving one out garbles the picture until the next key frame.
    public var isWholePicture: Bool { CMSampleBufferGetImageBuffer(sampleBuffer) != nil }
}

/// Hands frames to a display without ever piling them up. A frame goes straight in while the display is ready, as it
/// always did. When it is not, a whole picture waits in a slot of one (a newer one replaces it, so what shows when the
/// display wakes up is the latest, and the pictures do not stack up in memory: each holds a pixel buffer of several
/// megabytes), and goes in when the display says it is ready again. Compressed frames are never held back.
public final class FramePresenter: @unchecked Sendable {
    private let display: any FrameDisplay
    private let queue = DispatchQueue(label: "deckhand.frame.presenter")
    private let lock = NSLock()
    private var pending: VideoFrame?
    private var waiting = false
    private var dropped = 0

    public init(display: any FrameDisplay) {
        self.display = display
    }

    /// How many pictures were replaced by a newer one before the display took them.
    public var droppedCount: Int { lock.withLock { dropped } }

    /// Shows `frame` now, or holds it until the display is ready. Callable from any thread.
    public func present(_ frame: VideoFrame) {
        // the display is given the frame under the lock: a picture that waited and is on its way in (`drain`) must not be
        // overtaken by a newer one, or the older would show last, and stay if the screen then stops changing
        lock.withLock {
            if frame.isWholePicture, !display.isReadyForMoreMediaData {
                if pending != nil { dropped += 1 }
                pending = frame
                if !waiting {
                    waiting = true
                    queue.async { [self] in
                        display.requestMediaDataWhenReady(on: queue) { [weak self] in self?.drain() }
                    }
                }
                return
            }
            // a newer picture goes in ahead of one that waited for it
            if pending != nil { dropped += 1 }
            pending = nil
            display.enqueue(frame)
        }
    }

    /// Lets go of the frame that waits: the mirror was stopped.
    public func reset() {
        lock.withLock {
            pending = nil
            guard waiting else { return }
            waiting = false
            queue.async { [self] in display.stopRequestingMediaData() }
        }
    }

    /// Runs on `queue` each time the display says it is ready.
    private func drain() {
        enum Step { case wait, done }
        let step: Step = lock.withLock {
            guard let frame = pending else {
                waiting = false
                return .done
            }
            guard display.isReadyForMoreMediaData else { return .wait }
            pending = nil
            waiting = false
            display.enqueue(frame)
            return .done
        }
        // a request made from now on is queued behind this call; the display calls again if it is still ready
        if case .done = step { display.stopRequestingMediaData() }
    }
}

/// Carries the size of the pictures from the threads that make them to the main actor, one hop for however many arrive
/// while it is busy, and none while the size stays what the main actor was last told.
public final class FrameSizeRelay: @unchecked Sendable {
    public struct Size: Equatable, Sendable {
        public let width: Int
        public let height: Int
    }

    private let lock = NSLock()
    private var latest: Size?
    private var delivered: Size?
    private var scheduled = false

    public init() {}

    /// True when the caller has to schedule a call of `take()`: the size is news, and no call is already on its way.
    public func note(width: Int, height: Int) -> Bool {
        lock.withLock {
            let size = Size(width: width, height: height)
            latest = size
            guard size != delivered, !scheduled else { return false }
            scheduled = true
            return true
        }
    }

    /// The size to tell, or nil when it was told already.
    public func take() -> Size? {
        lock.withLock {
            scheduled = false
            guard let size = latest, size != delivered else { return nil }
            delivered = size
            return size
        }
    }

    /// The next picture is news again (a mirror starts).
    public func reset() {
        lock.withLock {
            latest = nil
            delivered = nil
        }
    }
}
