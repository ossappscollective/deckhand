import Foundation
import Observation

/// The views of one device, kept up to date while the panel that shows them is open.
@MainActor
@Observable
public final class ViewInspectorViewModel {
    public private(set) var tree: ViewTree?
    /// What is wrong with the screen for a screen reader or a thumb, kept with the tree.
    public private(set) var issues: [AuditIssue] = []
    public private(set) var device: Device?
    public private(set) var error: String?
    public private(set) var isLoading = false
    /// The view picked in the list or on the picture, by its place in the tree.
    public var selectedId: String? {
        didSet { if selectedId != oldValue { loadProperties() } }
    }
    /// What can be changed on the selected view, when an inspector inside the app is connected.
    public private(set) var properties: [ViewProperty] = []
    public private(set) var propertiesError: String?
    /// Whether anything was changed, so that it can be put back.
    public private(set) var hasChanges = false
    /// What changes views from inside their app, if the device has it.
    public var editor: (any ViewEditing)?
    /// Asked first for the tree, and answers nil when it has none for the device: the library inside the app, which sees more
    /// than the reader does.
    public var preferred: (@Sendable (Device) async -> ViewTree?)?
    private var propertiesRef: String?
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
            issues = []
            selectedId = nil
            hoveredId = nil
            error = nil
            hasChanges = false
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
            let fresh: ViewTree
            if let preferred, let inside = await preferred(device) { fresh = inside } else { fresh = try await read(device) }
            // another device was chosen meanwhile, or the panel was closed
            guard self.token == token else { return }
            error = nil
            if fresh != tree {
                keepSelection(in: fresh)
                tree = fresh
                issues = AccessibilityAudit.run(fresh, platform: device.platform)
                if let selected, selected.ref != propertiesRef, editor != nil { loadProperties() }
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

    /// Whether the selected view can be changed.
    public var canEdit: Bool { editor != nil && selected?.ref != nil }

    private func loadProperties() {
        properties = []
        propertiesError = nil
        propertiesRef = nil
        guard let editor, let device, let node = selected, node.ref != nil else { return }
        let ref = node.ref
        propertiesRef = ref
        Task { [weak self] in
            do {
                let loaded = try await editor.properties(of: node, on: device)
                guard let self, self.propertiesRef == ref else { return }
                self.properties = loaded
            } catch {
                guard let self, self.propertiesRef == ref else { return }
                self.propertiesError = ErrorMessage.friendly(error)
            }
        }
    }

    /// Changes one property of the selected view. The tree is read again, for what the change moved.
    public func setProperty(_ key: String, to value: JSONValue) async {
        guard let editor, let device, let node = selected else { return }
        do {
            properties = try await editor.set(key, to: value, on: node, device: device)
            propertiesError = nil
            hasChanges = true
            await refresh()
        } catch {
            propertiesError = ErrorMessage.friendly(error)
        }
    }

    /// Puts back what was changed on the selected view, or on every view.
    public func reset(all: Bool) async {
        guard let editor, let device else { return }
        do {
            try await editor.reset(all ? nil : selected, on: device)
            propertiesError = nil
            if all { hasChanges = false }
            await refresh()
            if let node = selected, node.ref != nil { properties = try await editor.properties(of: node, on: device) }
        } catch {
            propertiesError = ErrorMessage.friendly(error)
        }
    }

    /// Picks the view at a point of the screen, in screenshot pixels.
    /// The first click picks the most specific view that draws something there (the smallest). Clicking the same place again picks
    /// the next one, and so on round the stack, up to the page that holds it.
    public func select(atX x: Int, y: Int) {
        guard let tree else { return }
        let candidates = tree.pickStack(x: x, y: y)
        guard !candidates.isEmpty else {
            selectedId = nil
            lastPick = nil
            return
        }
        if let lastPick, abs(lastPick.x - x) <= 8, abs(lastPick.y - y) <= 8, let current = selectedId,
           let index = candidates.firstIndex(where: { $0.id == current }) {
            selectedId = candidates[(index + 1) % candidates.count].id
        } else {
            selectedId = candidates[0].id
        }
        lastPick = (x, y)
    }
    private var lastPick: (x: Int, y: Int)?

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
