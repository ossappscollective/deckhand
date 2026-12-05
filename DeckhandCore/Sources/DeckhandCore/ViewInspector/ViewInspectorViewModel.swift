import Foundation
import Observation

/// The views of one device, kept up to date while the panel that shows them is open.
@MainActor
@Observable
public final class ViewInspectorViewModel {
    public private(set) var tree: ViewTree?
    public private(set) var device: Device?
    public private(set) var error: String?
    public private(set) var isLoading = false
    /// The view picked in the list or on the picture, by its place in the tree.
    public var selectedId: String?
    /// The view under the pointer, for a lighter highlight.
    public var hoveredId: String?
    /// Whether a click on the picture picks a view instead of touching the device.
    public var isPicking = false
    /// Whether the tree follows the screen by itself.
    public var isLive = true {
        didSet { if isLive != oldValue { restart() } }
    }

    public typealias Reader = @Sendable (Device) async throws -> ViewTree

    private let read: Reader
    private let interval: Duration
    private var loop: Task<Void, Never>?
    private var token = 0
    private var wanted: Device?

    public init(interval: Duration = .seconds(1), read: @escaping Reader) {
        self.interval = interval
        self.read = read
    }

    public var selected: ViewNode? { selectedId.flatMap { tree?.node(id: $0) } }
    public var hovered: ViewNode? { hoveredId.flatMap { tree?.node(id: $0) } }

    /// Shows `device`'s views from now on, or none for nil (the panel closed, or the device stopped). Reading starts at once,
    /// and goes on while `isLive`.
    public func follow(_ device: Device?) {
        guard device?.id != wanted?.id || device?.state != wanted?.state else { return }
        wanted = device
        if device?.id != self.device?.id {
            tree = nil
            selectedId = nil
            hoveredId = nil
            error = nil
        }
        self.device = device
        restart()
    }

    /// Reads once more, now.
    public func refresh() async {
        guard let device, device.state == .running else { return }
        await load(device, token: token)
    }

    private func restart() {
        loop?.cancel()
        loop = nil
        token += 1
        guard let device, device.state == .running else { return }
        let token = token
        loop = Task { [weak self] in
            guard let self else { return }
            await load(device, token: token)
            while isLive, !Task.isCancelled {
                try? await Task.sleep(for: interval)
                if Task.isCancelled { return }
                await load(device, token: token)
            }
        }
    }

    private func load(_ device: Device, token: Int) async {
        isLoading = true
        defer { if self.token == token { isLoading = false } }
        do {
            let fresh = try await read(device)
            // another device was chosen meanwhile, or the panel was closed
            guard self.token == token else { return }
            error = nil
            if fresh != tree {
                keepSelection(in: fresh)
                tree = fresh
            }
        } catch is CancellationError {
            return
        } catch {
            guard self.token == token else { return }
            // a screen that is changing may fail once; the next read says if it goes on
            self.error = ErrorMessage.friendly(error)
        }
    }

    /// The selection follows the view it was on: the same place in the tree when it is the same kind of view, otherwise the
    /// view of that kind and name that is nearest.
    private func keepSelection(in fresh: ViewTree) {
        guard let id = selectedId, let before = tree?.node(id: id) else { return }
        if let same = fresh.node(id: id), same.className == before.className, same.identifier == before.identifier { return }
        let candidates = fresh.flattened.filter {
            $0.className == before.className && $0.identifier == before.identifier && $0.label == before.label
        }
        let nearest = candidates.min { distance($0, before) < distance($1, before) }
        selectedId = nearest?.id
    }

    private func distance(_ first: ViewNode, _ second: ViewNode) -> Int {
        abs(first.x - second.x) + abs(first.y - second.y) + abs(first.width - second.width) + abs(first.height - second.height)
    }

    /// Picks the view at a point of the screen, in screenshot pixels.
    public func select(atX x: Int, y: Int) {
        selectedId = tree?.hit(x: x, y: y)?.id
    }

    public func hover(atX x: Int, y: Int) {
        hoveredId = tree?.hit(x: x, y: y)?.id
    }

    public func stop() {
        wanted = nil
        device = nil
        loop?.cancel()
        loop = nil
        token += 1
        isLoading = false
        isPicking = false
    }
}
