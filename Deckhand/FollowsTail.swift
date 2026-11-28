import AppKit
import SwiftUI

extension View {
    /// Makes a scroll view whose content grows at its end (a log, the requests) follow its newest row: it stays at the end
    /// while the user is there, scrolling away lets go of it and coming back to the end takes hold again. Bumping `jump`
    /// goes to the end and follows again; `isFollowing` is for a button that shows it.
    ///
    /// Apply it to the `ScrollView`. SwiftUI cannot tell the user scrolling from its own content moving, so this watches the
    /// `NSScrollView` behind it: only a change of the scroll position that the content did not cause is the user's.
    func followsTail(isFollowing: Binding<Bool>, jump: Int) -> some View {
        background(TailFollower(isFollowing: isFollowing, jump: jump))
    }
}

private struct TailFollower: NSViewRepresentable {
    @Binding var isFollowing: Bool
    let jump: Int

    func makeCoordinator() -> TailFollowing { TailFollowing() }

    func makeNSView(context: Context) -> NSView { context.coordinator.anchor }

    func updateNSView(_ view: NSView, context: Context) {
        context.coordinator.publish = { isFollowing = $0 }
        context.coordinator.attach()
        context.coordinator.jump(to: jump)
    }
}

/// The state of one followed scroll view. All that is decided here is when to hold the end and when to let go.
@MainActor
final class TailFollowing {
    /// A view of our own behind the scroll view: it only tells where the scroll view is, and when it is in a window.
    let anchor = Anchor()
    var publish: (Bool) -> Void = { _ in }

    private(set) var isFollowing = true
    private weak var scrollView: NSScrollView?
    private var observers: [NSObjectProtocol] = []
    private var isPinning = false
    private var isLiveScrolling = false
    /// Whether the user's last scroll left the view at the end: lines that came in during the gesture do not change that.
    private var userIsAtEnd = true
    private var lastExtent = Extent(content: 0, view: 0)
    private var lastJump: Int?

    /// How far from the end still counts as being at the end.
    private static let slack: CGFloat = 8

    init() {
        anchor.onWindow = { [weak self] in self?.attach() }
    }

    isolated deinit { detach() }

    final class Anchor: NSView {
        var onWindow: () -> Void = {}

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            // the scroll view next to it is laid out in the same pass
            DispatchQueue.main.async { [onWindow] in onWindow() }
        }
    }

    // MARK: Finding the scroll view

    func attach() {
        guard anchor.window != nil else { return }
        guard let found = findScrollView() else { return }
        guard found !== scrollView else { return }
        detach()
        scrollView = found
        guard let document = found.documentView else { return }
        let clip = found.contentView
        clip.postsBoundsChangedNotifications = true
        clip.postsFrameChangedNotifications = true
        document.postsFrameChangedNotifications = true
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: NSView.boundsDidChangeNotification, object: clip, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.scrolled() }
            },
            center.addObserver(forName: NSView.frameDidChangeNotification, object: document, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.resized() }
            },
            center.addObserver(forName: NSView.frameDidChangeNotification, object: clip, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.resized() }
            },
            center.addObserver(forName: NSScrollView.willStartLiveScrollNotification, object: found, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.isLiveScrolling = true }
            },
            center.addObserver(forName: NSScrollView.didEndLiveScrollNotification, object: found, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.finishLiveScroll() }
            },
        ]
        lastExtent = extent(of: found)
        if isFollowing { pin() }
    }

    private func detach() {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        scrollView = nil
    }

    /// The scroll view that is behind the anchor: the one with the anchor's own frame.
    private func findScrollView() -> NSScrollView? {
        guard let root = anchor.window?.contentView else { return nil }
        let target = anchor.convert(anchor.bounds, to: nil)
        var queue: [NSView] = [root]
        while !queue.isEmpty {
            let view = queue.removeFirst()
            if let scrollView = view as? NSScrollView, scrollView.convert(scrollView.bounds, to: nil).isClose(to: target) {
                return scrollView
            }
            queue.append(contentsOf: view.subviews)
        }
        return nil
    }

    // MARK: Following

    /// Goes to the end and follows again, when `jump` has changed since the last time.
    func jump(to jump: Int) {
        defer { lastJump = jump }
        guard let lastJump, lastJump != jump else { return }
        userIsAtEnd = true
        set(true)
        pin()
    }

    /// The scroll position changed. Unless the content did that (it grew, or the view was resized), the user did, and
    /// where they stopped is what they want: the end follows, anywhere else does not.
    private func scrolled() {
        guard !isPinning, let scrollView else { return }
        guard isLiveScrolling || extent(of: scrollView) == lastExtent else { return }
        userIsAtEnd = distanceToEnd(of: scrollView) <= Self.slack
        set(userIsAtEnd)
    }

    private func finishLiveScroll() {
        isLiveScrolling = false
        set(userIsAtEnd)
        if isFollowing { pin() }
    }

    /// The content or the view changed size: following holds the end, unless the user is scrolling just now.
    private func resized() {
        guard let scrollView else { return }
        lastExtent = extent(of: scrollView)
        if isFollowing, !isLiveScrolling { pin() }
    }

    private func set(_ following: Bool) {
        guard following != isFollowing else { return }
        isFollowing = following
        publish(following)
    }

    private func pin() {
        guard let scrollView, let document = scrollView.documentView else { return }
        let clip = scrollView.contentView
        let end = document.isFlipped
            ? max(document.frame.height - clip.bounds.height, 0)
            : document.frame.minY
        isPinning = true
        clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: end))
        scrollView.reflectScrolledClipView(clip)
        isPinning = false
    }

    private func distanceToEnd(of scrollView: NSScrollView) -> CGFloat {
        guard let document = scrollView.documentView else { return 0 }
        let clip = scrollView.contentView
        return document.isFlipped ? document.frame.height - clip.bounds.maxY : clip.bounds.minY - document.frame.minY
    }

    /// What changes when the content or the view is resized, as opposed to scrolled.
    private struct Extent: Equatable {
        var content: CGFloat
        var view: CGFloat
    }

    private func extent(of scrollView: NSScrollView) -> Extent {
        Extent(content: scrollView.documentView?.frame.height ?? 0, view: scrollView.contentView.bounds.height)
    }
}

private extension CGRect {
    func isClose(to other: CGRect) -> Bool {
        abs(minX - other.minX) < 2 && abs(minY - other.minY) < 2 && abs(width - other.width) < 2 && abs(height - other.height) < 2
    }
}
