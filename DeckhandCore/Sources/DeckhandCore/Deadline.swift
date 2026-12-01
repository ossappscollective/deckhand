import Foundation

/// Runs `operation` and gives up after `limit`: the operation is cancelled, which ends the process behind it, and a
/// `ShellError` says what did not answer. One hung `adb` or `simctl` must not hold up everything queued behind it.
public func withDeadline<T: Sendable>(_ limit: Duration, _ what: String,
                                      _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await operation() }
        group.addTask {
            try await Task.sleep(for: limit)
            throw ShellError(command: what, exitCode: 124,
                             stderr: "\(what) did not answer within \(limit.components.seconds) seconds")
        }
        defer { group.cancelAll() }
        guard let result = try await group.next() else { throw CancellationError() }
        return result
    }
}
