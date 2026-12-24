import Foundation
import Synchronization

public struct DriveEvent: Equatable, Sendable {
    public var serial: String
    public var status: DriveStatus
}

/// The status of every device, changed in order from wherever, and told to whoever listens.
final class DriveStatusBoard: Sendable {
    private struct State {
        var statuses: [String: DriveStatus] = [:]
        var listeners: [UUID: AsyncStream<DriveEvent>.Continuation] = [:]
    }

    private let state = Mutex(State())

    func status(of serial: String) -> DriveStatus {
        state.withLock { $0.statuses[serial] ?? DriveStatus() }
    }

    func all() -> [String: DriveStatus] {
        state.withLock { $0.statuses }
    }

    func update(_ serial: String, _ change: (inout DriveStatus) -> Void) {
        let (event, listeners) = state.withLock { state -> (DriveEvent?, [AsyncStream<DriveEvent>.Continuation]) in
            var status = state.statuses[serial] ?? DriveStatus()
            let before = status
            change(&status)
            guard status != before || state.statuses[serial] == nil else { return (nil, []) }
            state.statuses[serial] = status
            return (DriveEvent(serial: serial, status: status), Array(state.listeners.values))
        }
        guard let event else { return }
        for listener in listeners { listener.yield(event) }
    }

    /// Everything known now, then every change.
    func events() -> AsyncStream<DriveEvent> {
        let id = UUID()
        return AsyncStream { continuation in
            state.withLock { state in
                for (serial, status) in state.statuses { continuation.yield(DriveEvent(serial: serial, status: status)) }
                state.listeners[id] = continuation
            }
            continuation.onTermination = { [weak self] _ in
                self?.state.withLock { _ = $0.listeners.removeValue(forKey: id) }
            }
        }
    }
}
