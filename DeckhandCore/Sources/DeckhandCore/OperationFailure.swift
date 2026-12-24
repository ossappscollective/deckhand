import Foundation

/// An operation on a device that failed, with what to tell the person and what to send to us.
public struct OperationFailure: Equatable, Sendable, Identifiable {
    public let id = UUID()
    public let operation: String
    public let device: String
    /// What the person reads first.
    public let message: String
    /// The raw report: the command, its exit code and what it printed.
    public let detail: String

    public init(operation: String, device: String, message: String, detail: String) {
        self.operation = operation
        self.device = device
        self.message = message
        self.detail = detail
    }

    /// What goes in a bug report: the failure, and the facts about this Mac that decide it.
    public func report(appVersion: String, system: String = ProcessInfo.processInfo.operatingSystemVersionString) -> String {
        """
        Deckhand \(appVersion) on macOS \(system)
        \(operation): \(device)

        \(detail)
        """
    }
}
