import AVFoundation
import AppKit
import DeckhandCore
import SwiftUI

/// A picture laid over the mirror and composited with the difference of what is under it, in the layers of the mirror: a blend is
/// with what is in the same layers, and the video of the mirror is not a view of SwiftUI to be blended with.
struct MirrorDifference: Equatable {
    let id: UUID
    let image: CGImage
    /// Where it goes on the view, from its top left, in points.
    let rect: CGRect
    let opacity: Float

    static func == (lhs: MirrorDifference, rhs: MirrorDifference) -> Bool {
        lhs.id == rhs.id && lhs.rect == rhs.rect && lhs.opacity == rhs.opacity
    }
}

struct MirrorView: NSViewRepresentable {
    let controller: MirrorController
    /// Whether this is the pane that has the keyboard when several devices share the window.
    var isFocused = true
    /// A click in the picture: the pane takes the focus.
    var onActivate: () -> Void = {}
    /// A click of the middle button: with several devices in the window, it takes this one off.
    var onMiddleClick: (() -> Void)?

    func makeNSView(context: Context) -> MirrorHostView {
        let view = MirrorHostView(displayLayer: controller.displayLayer)
        controller.rotationAnimator = { [weak view] clockwise, rotation in view?.animateRotation(clockwise: clockwise, contentRotation: rotation) }
        view.onPointer = { phase, point in controller.pointer(phase, at: point) }
        view.onMultiTouch = { phase, pair in controller.multiTouch(phase, pair) }
        view.onKey = { event in controller.handleKey(event) }
        view.onActivate = onActivate
        view.onMiddleClick = onMiddleClick
        return view
    }

    func updateNSView(_ view: MirrorHostView, context: Context) {
        view.contentRotation = controller.contentRotation
        view.frameSize = controller.displaySize
        view.acceptsInput = controller.supportsInput
        view.acceptsMultiTouch = controller.supportsMultiTouch
        view.showsTaps = controller.showsTaps
        view.onActivate = onActivate
        view.onMiddleClick = onMiddleClick
        view.isActivePane = isFocused
        if controller.state == .live, controller.supportsInput, isFocused { view.takeFocusIfUnclaimed() }
        view.show(controller.content)
        view.setDifference(controller.difference)
    }
}

final class MirrorHostView: NSView {
    var onPointer: ((MirrorController.PointerPhase, CGPoint) -> Void)?
    /// Two fingers at once, from ⌘ (pinch) or ⌘⇧ (pan) and the mouse.
    var onMultiTouch: ((MirrorController.PointerPhase, TouchPair) -> Void)?
    var acceptsMultiTouch = false { didSet { if !acceptsMultiTouch && oldValue { endHover() } } }
    var onKey: ((NSEvent) -> Bool)?
    var frameSize: CGSize? { didSet { needsLayout = true } }
    var acceptsInput = false
    /// Whether a dot follows the finger while the picture is pressed ("Show taps").
    var showsTaps = false { didSet { if !showsTaps { tapMarker.release() } } }
    var onActivate: (() -> Void)?
    var onMiddleClick: (() -> Void)?
    /// Whether this pane has the focus of the stage. It takes the keyboard when it gets it, and gives it up when it loses it.
    var isActivePane = true {
        didSet {
            guard isActivePane != oldValue else { return }
            if isActivePane { claimFocus() } else { didClaimFocus = false }
        }
    }
    /// How much the video is turned to be upright (a simulator held in landscape), counterclockwise in radians.
    var contentRotation: CGFloat = 0 { didSet { if contentRotation != oldValue { needsLayout = true } } }

    private let displayLayer: AVSampleBufferDisplayLayer
    private let imageLayer = CALayer()
    private let differenceLayer = CALayer()
    private var difference: MirrorDifference?
    private let touches = MirrorTouchOverlay()
    private let tapMarker = MirrorTapMarker()
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var currentSession: AVCaptureSession?

    init(displayLayer: AVSampleBufferDisplayLayer) {
        self.displayLayer = displayLayer
        super.init(frame: .zero)
        wantsLayer = true
        // the difference layer takes a Core Image filter, which AppKit lets a layer have only when its view says so
        layerUsesCoreImageFilters = true
        layer?.backgroundColor = NSColor.black.cgColor
        displayLayer.videoGravity = .resizeAspect
        imageLayer.contentsGravity = .resizeAspect
        imageLayer.isHidden = true
        layer?.addSublayer(displayLayer)
        layer?.addSublayer(imageLayer)
        differenceLayer.isHidden = true
        differenceLayer.contentsGravity = .resize
        differenceLayer.compositingFilter = CIFilter(name: "CIDifferenceBlendMode")
        differenceLayer.zPosition = 100
        layer?.addSublayer(differenceLayer)
        layer?.addSublayer(touches.layer)
        layer?.addSublayer(tapMarker.layer)
    }

    func setDifference(_ new: MirrorDifference?) {
        guard new != difference else { return }
        difference = new
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        differenceLayer.contents = new?.image
        differenceLayer.opacity = new?.opacity ?? 1
        differenceLayer.isHidden = new == nil
        CATransaction.commit()
        needsLayout = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func show(_ content: MirrorController.Content) {
        displayLayer.isHidden = true
        imageLayer.isHidden = true
        previewLayer?.isHidden = true
        switch content {
        case .none:
            break
        case .video:
            displayLayer.isHidden = false
        case .image(let image):
            imageLayer.contents = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
            imageLayer.isHidden = false
        case .capture(let session):
            if currentSession !== session {
                previewLayer?.removeFromSuperlayer()
                let preview = AVCaptureVideoPreviewLayer(session: session)
                preview.videoGravity = .resizeAspect
                layer?.addSublayer(preview)
                previewLayer = preview
                currentSession = session
            }
            previewLayer?.isHidden = false
        }
        needsLayout = true
    }

    /// The new picture turns into place, the way the screen of a phone does, instead of jumping. `contentRotation` is
    /// the new turn of a simulator's picture, applied here so that it and the animation start together.
    func animateRotation(clockwise: Bool, contentRotation newRotation: CGFloat?) {
        if let newRotation {
            contentRotation = newRotation
            layoutSubtreeIfNeeded()
        }
        let shrink = min(bounds.width / max(bounds.height, 1), bounds.height / max(bounds.width, 1))
        let extra = CATransform3DConcat(CATransform3DMakeScale(shrink, shrink, 1),
                                        CATransform3DMakeRotation(clockwise ? .pi / 2 : -.pi / 2, 0, 0, 1))
        let turn = CABasicAnimation(keyPath: "transform")
        turn.fromValue = CATransform3DConcat(displayLayer.transform, extra)
        turn.toValue = displayLayer.transform
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.0
        fade.toValue = 1.0
        let group = CAAnimationGroup()
        group.animations = [turn, fade]
        group.duration = 0.38
        group.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        displayLayer.add(group, forKey: "rotation")
    }

    /// Layers added by hand start at 1x and AppKit leaves them so: a screenshot would be drawn at half the pixels of a
    /// Retina screen and blown up.
    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsLayout = true
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        for hosted in [displayLayer, imageLayer, previewLayer].compactMap({ $0 }) { hosted.contentsScale = scale }
        // a simulator's stream is its native portrait picture: lay the layer out on its side and turn it upright
        if contentRotation == 0 {
            displayLayer.transform = CATransform3DIdentity
            displayLayer.frame = bounds
        } else {
            displayLayer.transform = CATransform3DIdentity
            displayLayer.bounds = CGRect(x: 0, y: 0, width: bounds.height, height: bounds.width)
            displayLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
            displayLayer.transform = CATransform3DMakeRotation(contentRotation, 0, 0, 1)
        }
        imageLayer.frame = bounds
        previewLayer?.frame = bounds
        differenceLayer.contentsScale = scale
        if let difference {
            // the layer's origin is at the bottom left, and the rectangle was worked out from the top
            differenceLayer.frame = CGRect(x: difference.rect.minX, y: bounds.height - difference.rect.maxY,
                                           width: difference.rect.width, height: difference.rect.height)
        }
        touches.layer.frame = bounds
        CATransaction.commit()
        showTouches()
    }

    // MARK: Input

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private var pressed = false

    /// Starts receiving keys once, unless the user is already typing somewhere else.
    private var didClaimFocus = false

    func takeFocusIfUnclaimed() {
        guard !didClaimFocus else { return }
        claimFocus()
    }

    private func claimFocus() {
        guard let window, !(window.firstResponder is NSTextView) else { return }
        didClaimFocus = true
        window.makeFirstResponder(self)
    }

    override func keyDown(with event: NSEvent) {
        _ = onKey?(event)   // unhandled keys are dropped rather than beeping at every keystroke
    }

    override func mouseDown(with event: NSEvent) {
        onActivate?()
        window?.makeFirstResponder(self)
        guard acceptsInput, let point = normalizedPoint(for: event, clamped: false) else { return }
        // ⌘ (and ⌘⇧) puts two fingers down, the way the Android Emulator does
        if acceptsMultiTouch, let mode = MultiTouchMode(command: event.modifierFlags.contains(.command),
                                                        shift: event.modifierFlags.contains(.shift)) {
            let pair = mode.pair(at: point)
            gesture = (mode, pair, pair)
            hover = point
            onMultiTouch?(.down, pair)
            showTouches()
            return
        }
        pressed = true
        if showsTaps { tapMarker.press(at: point, in: pictureRect()) }
        onPointer?(.down, point)
    }

    override func otherMouseUp(with event: NSEvent) {
        if event.buttonNumber == 2, let onMiddleClick { onMiddleClick() } else { super.otherMouseUp(with: event) }
    }

    override func mouseDragged(with event: NSEvent) {
        if let gesture {
            guard let point = normalizedPoint(for: event, clamped: true) else { return }
            let pair = gesture.mode.pair(at: point)
            self.gesture = (gesture.mode, gesture.start, pair)
            hover = point
            onMultiTouch?(.move, pair)
            showTouches()
            return
        }
        guard pressed, let point = normalizedPoint(for: event, clamped: true) else { return }
        if showsTaps { tapMarker.press(at: point, in: pictureRect()) }
        onPointer?(.move, point)
    }

    override func mouseUp(with event: NSEvent) {
        if let gesture {
            let point = normalizedPoint(for: event, clamped: true)
            let pair = point.map { gesture.mode.pair(at: $0) } ?? gesture.pair
            self.gesture = nil
            onMultiTouch?(.up, pair)
            hover = normalizedPoint(for: event, clamped: false)
            showTouches()
            return
        }
        guard pressed else { return }
        pressed = false
        tapMarker.release()
        if let point = normalizedPoint(for: event, clamped: true) { onPointer?(.up, point) }
    }

    // MARK: Two fingers

    /// The two fingers of a ⌘-drag: how it began (for the turn and scale it makes) and where the fingers are.
    private var gesture: (mode: MultiTouchMode, start: TouchPair, pair: TouchPair)?

    /// Where the pointer is over the picture (a share of it), while it is.
    private var hover: CGPoint?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func mouseMoved(with event: NSEvent) {
        hover = normalizedPoint(for: event, clamped: false)
        showTouches()
    }

    override func mouseExited(with event: NSEvent) { endHover() }

    private func endHover() {
        hover = nil
        showTouches()
    }

    /// The circles follow the pointer while ⌘ is held, before anything is pressed, so the pair can be placed.
    override func flagsChanged(with event: NSEvent) {
        super.flagsChanged(with: event)
        showTouches()
    }

    /// Draws the two fingers: for the gesture that is going on, or for the one a click would start.
    private func showTouches() {
        if let trackpadPinch, let pinchStart {
            let pair = trackpadPinch.pair
            let change = pair.change(from: pinchStart, in: frameSize ?? CGSize(width: 1, height: 1))
            touches.show(pair, pressed: true, readout: String(format: "×%.2f  %+.0f°", change.scale, change.rotation), in: pictureRect())
            return
        }
        if let trackpadScroll, trackpadScroll.pan, scrollStarted {
            touches.show(MultiTouchMode.pan.pair(at: trackpadScroll.scroll.point), pressed: true, readout: nil, in: pictureRect())
            return
        }
        if let gesture {
            let readout: String? = gesture.mode == .pinch ? frameSize.map { size in
                let change = gesture.pair.change(from: gesture.start, in: size)
                return String(format: "×%.2f  %+.0f°", change.scale, change.rotation)
            } : nil
            touches.show(gesture.pair, pressed: true, readout: readout, in: pictureRect())
            return
        }
        let flags = NSEvent.modifierFlags
        if acceptsInput, acceptsMultiTouch, let hover, let mode = MultiTouchMode(command: flags.contains(.command), shift: flags.contains(.shift)) {
            touches.show(mode.pair(at: hover), pressed: false, readout: nil, in: pictureRect())
        } else {
            touches.hide()
        }
    }

    // MARK: Trackpad

    private enum PinchSource { case magnify, rotate }

    /// The two fingers of a pinch or rotate on the trackpad, and how they began (for the scale and turn so far). A pinch and a
    /// rotate come as two gestures at once; the fingers lift when both are over.
    private var trackpadPinch: TrackpadPinch?
    private var pinchStart: TouchPair?
    private var pinchSources = Set<PinchSource>()

    /// A two-finger scroll of the trackpad, or the turns of a mouse wheel: one finger dragging the content, or two with ⌥ (to tilt a
    /// map, or move something the way two fingers do). It touches down once it has moved a few points, so a scroll that goes
    /// nowhere is not a tap.
    private var trackpadScroll: (scroll: TrackpadScroll, pan: Bool)?
    private var scrollStarted = false
    private var scrollTravel = 0.0
    private var scrollEnd: DispatchWorkItem?
    private static let scrollSlop = 6.0

    /// Whether the trackpad may begin a gesture now: the picture takes two fingers and the mouse is not already doing something.
    private var takesTrackpad: Bool { acceptsInput && acceptsMultiTouch && gesture == nil && !pressed }

    override func magnify(with event: NSEvent) {
        guard trackPinch(event, source: .magnify) else { return super.magnify(with: event) }
        trackpadPinch?.magnify(by: Double(event.magnification))
        movePinch()
    }

    override func rotate(with event: NSEvent) {
        guard trackPinch(event, source: .rotate) else { return super.rotate(with: event) }
        trackpadPinch?.rotate(byDegrees: Double(event.rotation))
        movePinch()
    }

    /// Follows the gesture `event` belongs to: puts the fingers down when it begins and lifts them when it ends. True when the
    /// event moves the fingers.
    private func trackPinch(_ event: NSEvent, source: PinchSource) -> Bool {
        switch event.phase {
        case .began:
            if trackpadPinch == nil {
                guard takesTrackpad, let size = frameSize, let point = normalizedPoint(for: event, clamped: false) else { return false }
                let pinch = TrackpadPinch(at: point, in: size)
                trackpadPinch = pinch
                pinchStart = pinch.pair
                onMultiTouch?(.down, pinch.pair)
            }
            pinchSources.insert(source)
            return true
        case .changed:
            return trackpadPinch != nil && pinchSources.contains(source)
        case .ended, .cancelled:
            guard pinchSources.remove(source) != nil, pinchSources.isEmpty, let pinch = trackpadPinch else { return false }
            trackpadPinch = nil
            pinchStart = nil
            onMultiTouch?(.up, pinch.pair)
            showTouches()
            return false
        default:
            return false
        }
    }

    private func movePinch() {
        guard let pair = trackpadPinch?.pair else { return }
        onMultiTouch?(.move, pair)
        showTouches()
    }

    override func scrollWheel(with event: NSEvent) {
        guard trackpadScroll != nil || takesTrackpad else { return super.scrollWheel(with: event) }
        // the glide after the fingers lift is the app's own, from how fast they left; a touch that is lifted gives it
        guard event.momentumPhase.isEmpty, !event.phase.contains(.mayBegin) else { return }
        let phased = !event.phase.isEmpty
        if trackpadScroll == nil {
            guard !phased || event.phase.contains(.began), let point = normalizedPoint(for: event, clamped: false) else { return }
            trackpadScroll = (TrackpadScroll(at: point), event.modifierFlags.contains(.option))
            scrollStarted = false
            scrollTravel = 0
        }
        // a wheel counts in lines, a trackpad in points
        let unit = event.hasPreciseScrollingDeltas ? 1.0 : 10.0
        let picture = pictureRect().size
        let dx = Double(event.scrollingDeltaX) * unit, dy = Double(event.scrollingDeltaY) * unit
        trackpadScroll?.scroll.scroll(byX: dx, y: dy, in: picture)
        scrollTravel += hypot(dx, dy)
        followScroll()
        scrollEnd?.cancel()
        if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
            endScroll()
        } else if !phased {
            let end = DispatchWorkItem { [weak self] in self?.endScroll() }
            scrollEnd = end
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: end)
        }
    }

    private func followScroll() {
        guard let (scroll, pan) = trackpadScroll, scrollTravel >= Self.scrollSlop || scrollStarted else { return }
        if pan {
            let pair = MultiTouchMode.pan.pair(at: scroll.point)
            onMultiTouch?(scrollStarted ? .move : .down, pair)
        } else {
            onPointer?(scrollStarted ? .move : .down, scroll.point)
        }
        scrollStarted = true
        showTouches()
    }

    private func endScroll() {
        scrollEnd?.cancel()
        scrollEnd = nil
        guard let (scroll, pan) = trackpadScroll else { return }
        trackpadScroll = nil
        if scrollStarted {
            if pan { onMultiTouch?(.up, MultiTouchMode.pan.pair(at: scroll.point)) } else { onPointer?(.up, scroll.point) }
        }
        scrollStarted = false
        showTouches()
    }

    /// Where the aspect-fitted picture is in the view.
    private func pictureRect() -> CGRect {
        guard let size = frameSize, size.width > 0, size.height > 0 else { return bounds }
        let scale = min(bounds.width / size.width, bounds.height / size.height)
        let shown = CGSize(width: size.width * scale, height: size.height * scale)
        return CGRect(x: (bounds.width - shown.width) / 2, y: (bounds.height - shown.height) / 2, width: shown.width, height: shown.height)
    }

    /// Maps a click to 0…1 inside the aspect-fitted picture; outside it that is nil, or the nearest edge when clamped.
    private func normalizedPoint(for event: NSEvent, clamped: Bool) -> CGPoint? {
        guard let size = frameSize, size.width > 0, size.height > 0 else { return nil }
        let point = convert(event.locationInWindow, from: nil)
        let picture = pictureRect()
        let x = (point.x - picture.minX) / picture.width
        let y = 1 - (point.y - picture.minY) / picture.height
        if clamped { return CGPoint(x: min(max(x, 0), 1), y: min(max(y, 0), 1)) }
        guard (0...1).contains(x), (0...1).contains(y) else { return nil }
        return CGPoint(x: x, y: y)
    }
}

/// The dot that shows where the screen is touched, as Android's "Show taps" draws it: it is under the pointer while it presses, and
/// fades out when it lets go.
final class MirrorTapMarker {
    let layer = CAShapeLayer()
    private let diameter: CGFloat = 40

    init() {
        layer.zPosition = 210
        layer.opacity = 0
        layer.path = CGPath(ellipseIn: CGRect(x: -diameter / 2, y: -diameter / 2, width: diameter, height: diameter), transform: nil)
        layer.fillColor = NSColor.white.withAlphaComponent(0.5).cgColor
        layer.strokeColor = NSColor.black.withAlphaComponent(0.45).cgColor
        layer.lineWidth = 2
    }

    /// `point` is a share of the picture, from its top left.
    func press(at point: CGPoint, in picture: CGRect) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.removeAllAnimations()
        layer.transform = CATransform3DIdentity
        layer.position = CGPoint(x: picture.minX + point.x * picture.width, y: picture.minY + (1 - point.y) * picture.height)
        layer.opacity = 1
        CATransaction.commit()
    }

    func release() {
        guard layer.opacity > 0 else { return }
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.35)
        layer.opacity = 0
        layer.transform = CATransform3DMakeScale(1.5, 1.5, 1)
        CATransaction.commit()
    }
}

/// The two translucent circles that show where the fingers of a ⌘-gesture are, as the Android Emulator draws them: pale while
/// they follow the pointer, stronger while they press, with a line between them and, in a pinch, the scale and turn so far.
final class MirrorTouchOverlay {
    let layer = CALayer()
    private let fingers = [CAShapeLayer(), CAShapeLayer()]
    private let link = CAShapeLayer()
    private let readout = CATextLayer()
    private let diameter: CGFloat = 32

    init() {
        layer.zPosition = 200
        layer.isHidden = true
        link.strokeColor = NSColor.white.withAlphaComponent(0.55).cgColor
        link.lineWidth = 1.5
        link.lineDashPattern = [4, 3]
        link.fillColor = nil
        layer.addSublayer(link)
        for finger in fingers {
            finger.path = CGPath(ellipseIn: CGRect(x: -diameter / 2, y: -diameter / 2, width: diameter, height: diameter), transform: nil)
            finger.strokeColor = NSColor.black.withAlphaComponent(0.55).cgColor
            finger.lineWidth = 1.5
            layer.addSublayer(finger)
        }
        readout.fontSize = 11
        readout.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        readout.foregroundColor = NSColor.white.cgColor
        readout.backgroundColor = NSColor.black.withAlphaComponent(0.6).cgColor
        readout.cornerRadius = 4
        readout.alignmentMode = .center
        readout.isHidden = true
        layer.addSublayer(readout)
    }

    func show(_ pair: TouchPair, pressed: Bool, readout text: String?, in picture: CGRect) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.isHidden = false
        // the layer's origin is at the bottom left; a pair's, at the top left of the picture
        func position(_ point: CGPoint) -> CGPoint {
            CGPoint(x: picture.minX + point.x * picture.width, y: picture.minY + (1 - point.y) * picture.height)
        }
        let first = position(pair.first), second = position(pair.second)
        let path = CGMutablePath()
        path.move(to: first)
        path.addLine(to: second)
        link.path = path
        let fill = NSColor.white.withAlphaComponent(pressed ? 0.6 : 0.3).cgColor
        for (finger, point) in zip(fingers, [first, second]) {
            finger.position = point
            finger.fillColor = fill
        }
        if let text {
            readout.string = text
            readout.contentsScale = NSScreen.main?.backingScaleFactor ?? 2
            let width = CGFloat(text.count) * 7 + 12
            readout.frame = CGRect(x: picture.midX - width / 2, y: picture.maxY - 28, width: width, height: 16)
            readout.isHidden = false
        } else {
            readout.isHidden = true
        }
        CATransaction.commit()
    }

    func hide() {
        guard !layer.isHidden else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.isHidden = true
        CATransaction.commit()
    }
}
