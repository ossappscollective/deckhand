import AppKit
import DeckhandCore
import SwiftUI

/// Keeps the Deckhand window the shape of the picture it shows, in the two cases where that is wanted:
///
///  * `setSize(width:height:duration:)`: once, when a panel is shown or hidden, a device is added to the stage or the window
///    is fitted to its pictures from the toolbar, animated with the panels. The top-left corner stays, and so does the
///    height unless one is given, so the pictures keep their size and no black bars appear beside them.
///  * `keepsShape`: while only a portrait picture is in the window, dragging a corner keeps the picture's shape. It is a
///    delegate method that only adjusts the size AppKit is about to apply (`windowWillResize`), so nothing sets the frame
///    during a drag. Dragging an edge is the window's own, free resize.
///
/// Everything else (a landscape picture, panels open) is left to the window's own resizing.
@MainActor
final class WindowFit {
    /// The detail column of the window, as measured by the view.
    var detailSize: CGSize = .zero
    /// The stage (the panes of the devices) inside the detail column, as measured by the view.
    var stageSize: CGSize = .zero
    /// Height of the strip under the picture, when there is one.
    var barHeight: CGFloat = 0
    /// Whether a drag of a corner keeps the picture's shape.
    var keepsShape = false
    /// Whether the window stays above the windows of other apps (a floating window), for a mirror kept in sight beside an IDE.
    var keepsOnTop = false {
        didSet { applyLevel() }
    }
    /// Width of the sidebar when it is showing, as last measured.
    private(set) var sidebarWidth: CGFloat = 240
    private var animatingUntil = Date.distantPast

    private static let narrowest: CGFloat = 200
    private static let shortest: CGFloat = 200
    private weak var window: NSWindow?
    private var proxy: FitDelegate?
    private var observer: NSObjectProtocol?
    /// What the window has besides the picture, taken when a resize starts.
    private var chrome = CGSize.zero

    /// Called with the detail column's size whenever it changes.
    func measured(detail: CGSize) {
        detailSize = detail
        refreshSidebarWidth()
    }

    func measured(stage: CGSize) {
        stageSize = stage
    }

    /// The window's size, and the biggest it can have on its screen.
    var windowSize: CGSize? { window?.frame.size }
    var largestSize: CGSize? { (window?.screen ?? NSScreen.main)?.visibleFrame.size }

    /// Whether the window can be given a size: not while it is full screen or zoomed.
    var isResizable: Bool {
        guard let window else { return false }
        return !window.styleMask.contains(.fullScreen) && !window.isZoomed
    }

    /// Reads the sidebar's width from the split view that holds it: only while it is showing and nothing is moving, since
    /// a width taken on the way would make the window too narrow or too wide the next time the sidebar comes back.
    func refreshSidebarWidth() {
        guard Date() > animatingUntil, let split = Self.sidebarSplitView(in: window?.contentView),
              let sidebar = split.arrangedSubviews.first, !split.isSubviewCollapsed(sidebar) else { return }
        if (150...420).contains(sidebar.frame.width) { sidebarWidth = sidebar.frame.width }
    }

    private static func sidebarSplitView(in view: NSView?) -> NSSplitView? {
        guard let view else { return nil }
        if let split = view as? NSSplitView, split.isVertical, split.arrangedSubviews.count >= 2 { return split }
        for sub in view.subviews {
            if let found = sidebarSplitView(in: sub) { return found }
        }
        return nil
    }

    func attach(_ window: NSWindow?) {
        guard let window else { return }
        if self.window !== window {
            self.window = window
            applyLevel()
            proxy = nil
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = NotificationCenter.default.addObserver(
                forName: NSWindow.willStartLiveResizeNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.captureChrome() }
            }
            // the layout is there a moment after the window is: read the sidebar's width once it is
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(600))
                self?.refreshSidebarWidth()
            }
        }
        installDelegate(on: window)
    }

    private func applyLevel() {
        window?.level = keepsOnTop ? .floating : .normal
    }

    /// Wraps the window's delegate (SwiftUI's) so that it still gets everything it had.
    func installDelegate(on window: NSWindow) {
        if window.delegate === proxy, proxy != nil { return }
        let proxy = FitDelegate(original: window.delegate, fit: self)
        self.proxy = proxy
        window.delegate = proxy
    }

    private func captureChrome() {
        guard let window else { return }
        chrome = CGSize(width: window.frame.width - detailSize.width,
                        height: window.frame.height - (detailSize.height - barHeight))
    }

    /// Gives the window a new width and, when `height` is given, height, animated, with the top-left corner where it is, and
    /// keeps it on the screen. False when nothing changed.
    @discardableResult
    func setSize(width: CGFloat, height: CGFloat?, duration: TimeInterval) -> Bool {
        guard let window, isResizable, let visible = (window.screen ?? NSScreen.main)?.visibleFrame else { return false }
        var frame = window.frame
        frame.size.width = max(min(width, visible.width), Self.narrowest)
        if let height {
            let top = frame.maxY
            frame.size.height = max(min(height, visible.height), Self.shortest)
            frame.origin.y = top - frame.height
        }
        // the window's minimum is still the one of the layout that is going away (the sidebar and the picture, say); the
        // layout that comes has a lower one and puts it back when it is in place
        if frame.width < window.minSize.width { window.minSize.width = frame.width }
        if frame.height < window.minSize.height { window.minSize.height = frame.height }
        if frame.maxX > visible.maxX { frame.origin.x = max(visible.minX, visible.maxX - frame.width) }
        if frame.minY < visible.minY { frame.origin.y = visible.minY }
        if frame.maxY > visible.maxY { frame.origin.y = visible.maxY - frame.height }
        guard abs(frame.width - window.frame.width) > 1 || abs(frame.height - window.frame.height) > 1 else { return false }
        animatingUntil = Date().addingTimeInterval(duration + 0.6)
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(duration + 0.7))
            self?.refreshSidebarWidth()
        }
        animate(window, to: frame, duration: duration)
        return true
    }

    // MARK: Animation

    // AppKit's own animated resize (`animator().setFrame`) lets the window server stretch the window's old picture until the
    // content has caught up, which shows as the contents growing from the middle. Here every step is a real resize: the
    // content is laid out and drawn at each step, one per display refresh.

    private var link: CADisplayLink?
    private var run: (start: CFTimeInterval, duration: TimeInterval, from: NSRect, to: NSRect)?

    private func animate(_ window: NSWindow, to frame: NSRect, duration: TimeInterval) {
        link?.invalidate()
        guard let view = window.contentView else {
            window.setFrame(frame, display: true)
            return
        }
        run = (CACurrentMediaTime(), duration, window.frame, frame)
        let link = view.displayLink(target: self, selector: #selector(step(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    @objc private func step(_ link: CADisplayLink) {
        guard let window, let run else {
            link.invalidate()
            return
        }
        let progress = min((CACurrentMediaTime() - run.start) / run.duration, 1)
        // ease in and out
        let eased = progress < 0.5 ? 4 * progress * progress * progress : 1 - pow(-2 * progress + 2, 3) / 2
        var frame = run.to
        frame.origin.x = run.from.origin.x + (run.to.origin.x - run.from.origin.x) * eased
        frame.origin.y = run.from.origin.y + (run.to.origin.y - run.from.origin.y) * eased
        frame.size.width = run.from.width + (run.to.width - run.from.width) * eased
        frame.size.height = run.from.height + (run.to.height - run.from.height) * eased
        window.setFrame(frame, display: true)
        if progress >= 1 {
            link.invalidate()
            self.link = nil
            self.run = nil
        }
    }

    /// The size the window should take instead of `proposed`: a corner drag keeps the picture's shape, an edge drag is free.
    fileprivate func constrained(_ proposed: NSSize, in window: NSWindow) -> NSSize {
        guard keepsShape, WindowSizing.isCornerDrag(proposed: proposed, current: window.frame.size) else { return proposed }
        return WindowSizing.scaled(proposed: proposed, current: window.frame.size, chrome: chrome, bar: barHeight,
                                   minimum: window.minSize)
    }
}

/// The window's delegate with one method added; every other message goes to the delegate SwiftUI installed.
@MainActor
private final class FitDelegate: NSObject, NSWindowDelegate {
    nonisolated(unsafe) private weak var original: (any NSWindowDelegate)?
    private unowned let fit: WindowFit

    init(original: (any NSWindowDelegate)?, fit: WindowFit) {
        self.original = original
        self.fit = fit
    }

    nonisolated override func responds(to selector: Selector!) -> Bool {
        super.responds(to: selector) || (original as AnyObject?)?.responds(to: selector) == true
    }

    nonisolated override func forwardingTarget(for selector: Selector!) -> Any? {
        if let original = original as AnyObject?, original.responds(to: selector) { return original }
        return super.forwardingTarget(for: selector)
    }

    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        let proposed = original?.windowWillResize?(sender, to: frameSize) ?? frameSize
        return fit.constrained(proposed, in: sender)
    }
}

/// Hands the window a view is in to `onWindow`.
struct WindowAccessor: NSViewRepresentable {
    let onWindow: (NSWindow?) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = WindowView()
        view.onWindow = onWindow
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        (view as? WindowView)?.onWindow = onWindow
        // SwiftUI may have put its own delegate back
        DispatchQueue.main.async { onWindow(view.window) }
    }

    private final class WindowView: NSView {
        var onWindow: ((NSWindow?) -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let window = window
            DispatchQueue.main.async { [weak self] in self?.onWindow?(window) }
        }
    }
}
