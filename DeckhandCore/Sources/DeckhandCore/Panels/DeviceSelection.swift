import Foundation

/// Which of the devices on the stage a panel shows. Nothing chosen is every device, so a device added later shows too.
public struct DeviceSelection: Equatable, Sendable, ExpressibleByArrayLiteral {
    /// The devices chosen; empty is all of them.
    public private(set) var only: Set<String>

    public init(only: Set<String> = []) { self.only = only }

    public init(arrayLiteral ids: String...) { self.init(only: Set(ids)) }

    /// Whether every device shows.
    public var isAll: Bool { only.isEmpty }

    public func shows(_ id: String) -> Bool { only.isEmpty || only.contains(id) }

    /// Shows this device alone; choosing the one that is alone shows every device again.
    public mutating func solo(_ id: String) {
        only = only == [id] ? [] : [id]
    }

    /// Shows or hides one device and leaves the others as they are. `all` are the devices on the stage: hiding every one,
    /// or showing every one, is the same as choosing none.
    public mutating func toggle(_ id: String, among all: [String]) {
        var shown = only.isEmpty ? Set(all) : only
        if shown.contains(id) { shown.remove(id) } else { shown.insert(id) }
        only = shown.isEmpty || shown.isSuperset(of: all) ? [] : shown
    }

    /// Makes sure this device shows, and leaves the others as they are.
    public mutating func reveal(_ id: String, among all: [String]) {
        if !shows(id) { toggle(id, among: all) }
    }

    /// A device that left the stage must not be what is chosen: that would show nothing.
    public mutating func forget(_ id: String) {
        only.remove(id)
    }
}
