import SwiftUI

extension View {
    /// Makes a list that grows at its end (a log, the requests) follow its newest row: it stays at the end while the user
    /// is there, scrolling up lets go of it and reaching the end takes hold again. Bumping `jump` scrolls to the end and
    /// follows again; `isFollowing` is for a button that shows it.
    func followsTail<ID: Hashable>(_ proxy: ScrollViewProxy, last: ID?, isFollowing: Binding<Bool>, jump: Int) -> some View {
        modifier(TailFollowing(proxy: proxy, last: last, isFollowing: isFollowing, jump: jump))
    }
}

/// Where the end of a list is, as far as following it is concerned.
private struct ScrollEnd: Equatable {
    /// How far the end of the content is below the bottom of the view.
    var distance: CGFloat
    var content: CGFloat
    var container: CGFloat
}

private struct TailFollowing<ID: Hashable>: ViewModifier {
    let proxy: ScrollViewProxy
    let last: ID?
    @Binding var isFollowing: Bool
    let jump: Int

    @State private var phase: ScrollPhase = .idle
    @State private var endIsVisible = true
    @State private var task: Task<Void, Never>?

    func body(content: Content) -> some View {
        content
            // the native anchor keeps the end in view as rows arrive; scrolling up releases it and the view stays put
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .defaultScrollAnchor(.bottom, for: .sizeChanges)
            .onScrollPhaseChange { old, new in
                phase = new
                // the user let go: where the list stopped is what they chose, whatever rows came in meanwhile
                if new == .idle, old == .interacting || old == .decelerating { isFollowing = endIsVisible }
            }
            .onScrollGeometryChange(for: ScrollEnd.self) { geometry in
                ScrollEnd(distance: geometry.contentSize.height - geometry.contentOffset.y - geometry.containerSize.height,
                          content: geometry.contentSize.height, container: geometry.containerSize.height)
            } action: { old, new in
                endIsVisible = new.distance < 24
                // a scroll, the user's or one of ours, says where the user is. Growing content or a resize only look like
                // moving away from the end, so they change nothing unless the user is the one scrolling
                let userIsScrolling = phase == .interacting || phase == .decelerating
                if userIsScrolling || (old.content == new.content && old.container == new.container) {
                    isFollowing = endIsVisible
                }
            }
            .onChange(of: last) { _, last in
                guard isFollowing, let last else { return }
                // rows can arrive faster than they are drawn, so scroll once per pause
                scroll(to: last, after: .milliseconds(60))
            }
            .onChange(of: jump) { _, _ in
                isFollowing = true
                guard let last else { return }
                proxy.scrollTo(last, anchor: .bottom)
                // rows that were not drawn yet only have an estimated height: the first jump can fall short of the end
                scroll(to: last, after: .milliseconds(80))
            }
    }

    private func scroll(to id: ID, after delay: Duration) {
        task?.cancel()
        task = Task {
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            proxy.scrollTo(id, anchor: .bottom)
        }
    }
}
