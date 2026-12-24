import Foundation

/// The adb server's own protocol on a socket: a request is four hex digits of length and the text, the answer `OKAY` or
/// `FAIL` and a reason. After `OKAY` of a service request the socket belongs to that service.
enum AdbSmart {
    static func send(_ socket: AdbSocket, _ request: String) throws {
        let payload = Array(request.utf8)
        guard payload.count <= 0xffff else { throw AdbError.pathTooLong(request) }
        var message = Array(String(format: "%04x", payload.count).utf8)
        message.append(contentsOf: payload)
        try socket.write(message)
        let status = try socket.readBytes(4)
        if status == Array("OKAY".utf8) { return }
        if status == Array("FAIL".utf8) { throw AdbError.refused(try readBlock(socket)) }
        throw AdbError.protocolViolation("expected OKAY, got \(String(decoding: status, as: UTF8.self))")
    }

    /// A block of text with its length in hex in front: what `FAIL` and the host queries answer.
    static func readBlock(_ socket: AdbSocket) throws -> String {
        let head = try socket.readBytes(4)
        guard let length = Int(String(decoding: head, as: UTF8.self), radix: 16) else {
            throw AdbError.protocolViolation("a length that is not hex")
        }
        return String(decoding: try socket.readBytes(length), as: UTF8.self)
    }

    /// The reasons a transport request fails when the device is not there to talk to.
    static func isDeviceGone(_ reason: String) -> Bool {
        let text = reason.lowercased()
        return ["not found", "offline", "closed", "no devices", "disconnected", "unknown host service"].contains { text.contains($0) }
    }
}

/// Lets an operation that blocks on a socket be cancelled from another thread: the token remembers the socket in use and
/// shuts it down when the task is cancelled.
///
/// `@unchecked Sendable`: `cancelled` and `socket` are only touched under `lock`.
final class AdbOperationToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var socket: AdbSocket?

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func attach(_ socket: AdbSocket) throws {
        lock.lock()
        self.socket = socket
        let already = cancelled
        lock.unlock()
        if already {
            socket.abort()
            throw CancellationError()
        }
    }

    /// The operation is done with `socket` (it goes back to the pool or is closed): a cancel that comes later must not touch it
    /// any more. `false` when the task was cancelled before that, so the socket was shut down and is not fit to be kept.
    func detach(_ socket: AdbSocket) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if self.socket === socket { self.socket = nil }
        return !cancelled
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let held = socket
        lock.unlock()
        held?.abort()
    }

    func check() throws {
        if isCancelled { throw CancellationError() }
    }
}
