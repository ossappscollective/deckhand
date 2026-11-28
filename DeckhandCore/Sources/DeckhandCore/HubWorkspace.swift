import Foundation
import Observation

/// Which devices the Deckhand window shows, and how: the panes on the stage in their order, the one that has the focus,
/// and how they are arranged. It remembers itself between launches.
@MainActor
@Observable
public final class HubWorkspace {
    /// The ids of the devices on the stage, in the order the user gave them.
    public private(set) var stage: [String] = [] {
        didSet {
            guard stage != oldValue else { return }
            assignTints()
            save()
        }
    }

    /// A colour for each pane, as an index, that it keeps while it is on the stage: the colours of the log lines and
    /// requests of a device are the one of its pane, so they must not change when the panes move.
    public private(set) var tints: [String: Int] = [:]
    public static let tintCount = StageLayout.maximumPanes

    /// The pane that has the keyboard and that the tools and menus act on.
    public private(set) var focus: String? {
        didSet { if focus != oldValue { save() } }
    }

    public var arrangement = StageArrangement.auto {
        didSet { if arrangement != oldValue { save() } }
    }

    /// Whether the panes may change places when that makes the pictures bigger. Moving a pane by hand turns it off.
    public var autoOrder = true {
        didSet { if autoOrder != oldValue { save() } }
    }

    public static let maximumPanes = StageLayout.maximumPanes

    @ObservationIgnored private let defaults: UserDefaults?
    @ObservationIgnored private var isRestoring = false
    private static let stageKey = "hubStage"
    private static let focusKey = "hubFocus"
    private static let arrangementKey = "hubArrangement"
    private static let autoOrderKey = "hubAutoOrder"
    /// What the window remembered before it could show more than one device.
    private static let legacySelectionKey = "hubSelection"

    public init(defaults: UserDefaults? = nil) {
        self.defaults = defaults
        guard let defaults else { return }
        isRestoring = true
        defer { isRestoring = false }
        if let data = defaults.data(forKey: Self.stageKey), let ids = try? JSONDecoder().decode([String].self, from: data) {
            stage = Array(ids.prefix(Self.maximumPanes))
            focus = defaults.string(forKey: Self.focusKey).flatMap { stage.contains($0) ? $0 : nil } ?? stage.first
        } else if let id = defaults.string(forKey: Self.legacySelectionKey) {
            stage = [id]
            focus = id
        }
        arrangement = defaults.string(forKey: Self.arrangementKey).flatMap(StageArrangement.init) ?? .auto
        autoOrder = defaults.object(forKey: Self.autoOrderKey) as? Bool ?? true
    }

    public func contains(_ id: String) -> Bool { stage.contains(id) }

    public func tint(of id: String) -> Int? { tints[id] }

    /// Panes that stay keep their colour; a new one takes the first colour that is free.
    private func assignTints() {
        var kept = tints.filter { stage.contains($0.key) }
        for id in stage where kept[id] == nil {
            kept[id] = (0..<Self.tintCount).first { tint in !kept.values.contains(tint) } ?? 0
        }
        tints = kept
    }

    public var isFull: Bool { stage.count >= Self.maximumPanes }

    /// Shows only this device, and focuses it.
    public func show(_ id: String) {
        stage = [id]
        focus = id
    }

    /// Takes everything off the stage.
    public func clear() {
        stage = []
        focus = nil
    }

    /// Adds a device to the stage, after the others, and focuses it. With the stage full, the pane that has been there
    /// longest and does not have the focus makes room.
    public func add(_ id: String) {
        guard !stage.contains(id) else {
            focus = id
            return
        }
        if isFull, let oldest = stage.first(where: { $0 != focus }) { stage.removeAll { $0 == oldest } }
        stage.append(id)
        focus = id
    }

    /// Takes a pane off the stage. The focus goes to the pane beside it.
    public func remove(_ id: String) {
        guard let index = stage.firstIndex(of: id) else { return }
        stage.remove(at: index)
        if focus == id { focus = stage.isEmpty ? nil : stage[min(index, stage.count - 1)] }
    }

    /// Gives a pane of the stage the focus.
    public func focus(_ id: String) {
        guard stage.contains(id) else { return }
        focus = id
    }

    /// Takes the order the panes are shown in, from a drag, as the order to keep.
    public func arrange(order: [String]) {
        guard Set(order) == Set(stage), order != stage || autoOrder else { return }
        stage = order
        autoOrder = false
    }

    /// Moves one pane to another place in the order.
    public func move(_ id: String, to index: Int) {
        guard let from = stage.firstIndex(of: id) else { return }
        var order = stage
        order.remove(at: from)
        order.insert(id, at: min(max(index, 0), order.count))
        arrange(order: order)
    }

    /// Takes off the stage the devices that are not there any more.
    public func prune(keeping existing: Set<String>) {
        for id in stage where !existing.contains(id) { remove(id) }
    }

    private func save() {
        guard let defaults, !isRestoring else { return }
        defaults.set(try? JSONEncoder().encode(stage), forKey: Self.stageKey)
        defaults.set(focus, forKey: Self.focusKey)
        defaults.set(arrangement.rawValue, forKey: Self.arrangementKey)
        defaults.set(autoOrder, forKey: Self.autoOrderKey)
        defaults.removeObject(forKey: Self.legacySelectionKey)
    }
}
