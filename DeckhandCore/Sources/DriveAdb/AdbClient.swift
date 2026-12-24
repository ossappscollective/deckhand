import Foundation

/// The result of a command run on the device.
struct ShellResult: Equatable {
    var status: Int32
    var output: Data
    var errorOutput: Data

    var errorText: String { String(decoding: errorOutput, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }
}

/// One device's way to the adb server: sync sessions from a small pool, one-off shell commands, and what a device
/// supports. It does the blocking socket work on worker threads and gives each operation a clean connection; a
/// connection that did not finish its operation is thrown away, and one that went stale (the adb server restarted
/// since it was used) is replaced once without the caller noticing.
final class AdbClient: Sendable {
    let serial: String
    let options: AdbOptions
    private let limiter: AsyncLimiter
    private let state = PoolState()

    /// The most of a command's error output that is kept: its words are what matters, and a device could say more than memory holds.
    private static let errorOutputLimit = 1 << 20
    /// The most standard output `runShell` holds: what it is used for (a link's target, `df`, the sizes of a few files) is a few
    /// hundred bytes, and a device that keeps talking must not fill the memory.
    static let shellOutputLimit = 1 << 20

    private static let queue = DispatchQueue(label: "com.deckhand.adb", qos: .userInitiated, attributes: .concurrent)

    init(serial: String, options: AdbOptions = AdbOptions()) {
        self.serial = serial
        self.options = options
        limiter = AsyncLimiter(limit: options.maxConnections)
    }

    /// Closes the idle connections.
    func close() { state.drainIdle().forEach { $0.close() } }

    var idleConnectionCount: Int { state.idleCount }

    // MARK: running blocking work

    /// Runs `work` on a worker thread once a connection slot is free. Cancelling the task shuts the socket the work is
    /// blocked on, and the call throws `CancellationError`.
    func perform<T: Sendable>(_ work: @escaping @Sendable (AdbOperationToken) throws -> T) async throws -> T {
        try await limiter.acquire()
        defer { limiter.release() }
        let token = AdbOperationToken()
        do {
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
                    Self.queue.async {
                        do { continuation.resume(returning: try work(token)) } catch { continuation.resume(throwing: error) }
                    }
                }
            } onCancel: {
                token.cancel()
            }
        } catch {
            if token.isCancelled || error is CancellationError { throw CancellationError() }
            throw error
        }
    }

    /// Runs `body` on a sync session. The body may run twice when the first session was an idle one that turned out to
    /// be dead, so it must start from scratch each time.
    func withSync<T: Sendable>(_ body: @escaping @Sendable (SyncSession) throws -> T) async throws -> T {
        try await perform { token in try self.runSync(token, body) }
    }

    func runSync<T>(_ token: AdbOperationToken, _ body: (SyncSession) throws -> T) throws -> T {
        if let idle = state.takeIdle() {
            do {
                try token.attach(idle.socket)
                return try finish(idle, token, body)
            } catch AdbError.connectionLost {
                // an idle connection dies when the adb server restarts: the others are just as dead
                idle.close()
                state.drainIdle().forEach { $0.close() }
                try token.check()
            } catch {
                idle.close()
                throw error
            }
        }
        let session = try openSync(token)
        do {
            return try finish(session, token, body)
        } catch AdbError.connectionLost(let reason) {
            session.close()
            try token.check()
            throw try deviceOrConnectionFailure(reason, token: token)
        } catch {
            session.close()
            throw error
        }
    }

    private func finish<T>(_ session: SyncSession, _ token: AdbOperationToken, _ body: (SyncSession) throws -> T) throws -> T {
        let value = try body(session)
        // the token lets go first: a cancel that arrives from here on must not shut a socket that is in the pool, or in other hands
        let notCancelled = token.detach(session.socket)
        if notCancelled, session.isClean, session.socket.isOpen, state.putIdle(session, limit: options.maxIdleConnections) { return value }
        session.close()
        return value
    }

    private func deviceOrConnectionFailure(_ reason: String, token: AdbOperationToken) throws -> AdbError {
        if (try? deviceState(token)) == nil {
            state.forgetFeatures()
            return .deviceGone(serial)
        }
        return .connectionLost(reason)
    }

    // MARK: connecting

    /// A socket to the adb server; when nothing listens, `startServer` is called once and the connection tried again.
    func connectToServer(_ token: AdbOperationToken) throws -> AdbSocket {
        func attempt() throws -> AdbSocket {
            let socket = try AdbSocket.connect(host: options.host, port: options.port, connectTimeout: options.connectTimeout,
                                               ioTimeout: options.readTimeout)
            try token.attach(socket)
            return socket
        }
        do {
            return try attempt()
        } catch AdbError.serverUnreachable(let reason) {
            guard let start = options.startServer else { throw AdbError.serverUnreachable(reason) }
            try token.check()
            start()
            return try attempt()
        }
    }

    /// A socket to the adb server, switched to this device's transport.
    private func openTransport(_ token: AdbOperationToken) throws -> AdbSocket {
        let socket = try connectToServer(token)
        do {
            try AdbSmart.send(socket, "host:transport:\(serial)")
            return socket
        } catch {
            socket.close()
            throw translateTransport(error)
        }
    }

    private func translateTransport(_ error: Error) -> Error {
        if case AdbError.refused(let reason) = error, AdbSmart.isDeviceGone(reason) {
            state.forgetFeatures()
            return AdbError.deviceGone(serial)
        }
        return error
    }

    func openSync(_ token: AdbOperationToken) throws -> SyncSession {
        let features = try deviceFeatures(token)
        let socket = try openTransport(token)
        do {
            try AdbSmart.send(socket, "sync:")
        } catch {
            socket.close()
            throw error
        }
        return SyncSession(socket: socket, usesV2: features.contains("stat_v2") && features.contains("ls_v2"),
                           maxListingEntries: options.maxListingEntries)
    }

    /// What the device and the adb server can do together (`stat_v2`, `ls_v2`, `shell_v2`, ...), asked once.
    func deviceFeatures(_ token: AdbOperationToken) throws -> Set<String> {
        if let known = state.features { return known }
        let socket = try connectToServer(token)
        defer { socket.close() }
        do {
            try AdbSmart.send(socket, "host-serial:\(serial):features")
            let features = Set(try AdbSmart.readBlock(socket).split(separator: ",").map(String.init))
            state.setFeatures(features)
            return features
        } catch {
            throw translateTransport(error)
        }
    }

    /// `device`, `offline`, ... as the adb server sees this serial; throws when it does not know it.
    func deviceState(_ token: AdbOperationToken) throws -> String {
        let socket = try connectToServer(token)
        defer { socket.close() }
        try AdbSmart.send(socket, "host-serial:\(serial):get-state")
        return try AdbSmart.readBlock(socket)
    }

    // MARK: commands

    /// Runs a command with the shell protocol that separates the output from the errors and gives the exit status
    /// (`shell_v2`), or, on a device without it, through `exec:` with the status appended to the output.
    func runShell(_ command: String, token: AdbOperationToken) throws -> ShellResult {
        let features = try deviceFeatures(token)
        let socket = try openTransport(token)
        defer { socket.close() }
        if features.contains("shell_v2") {
            try AdbSmart.send(socket, "shell,v2,raw:\(command)")
            var result = ShellResult(status: -1, output: Data(), errorOutput: Data())
            try readShellPackets(socket) { id, payload in
                switch id {
                case 1:
                    guard result.output.count + payload.count <= Self.shellOutputLimit else {
                        throw AdbError.protocolViolation("a command printed more than \(Self.shellOutputLimit) bytes")
                    }
                    result.output.append(payload)
                case 2: if result.errorOutput.count < Self.errorOutputLimit { result.errorOutput.append(payload) }
                case 3: result.status = Int32(payload.first ?? 255)
                default: break
                }
                return true
            }
            guard result.status >= 0 else { throw AdbError.connectionLost("the command ended without an exit status") }
            return result
        }
        let marker = "\n--deckhand-exit:"
        try AdbSmart.send(socket, "exec:(\(command)) 2>&1; echo \"\(marker)$?\"")
        let all = try readToEnd(socket, limit: Self.shellOutputLimit + Self.errorOutputLimit)
        guard let range = all.range(of: Data(marker.utf8), options: .backwards),
              let status = Int32(String(decoding: all[range.upperBound...], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw AdbError.connectionLost("the command ended without an exit status")
        }
        let output = all[..<range.lowerBound]
        return status == 0 ? ShellResult(status: 0, output: Data(output), errorOutput: Data())
                           : ShellResult(status: status, output: Data(), errorOutput: Data(output))
    }

    /// Streams the standard output of a command into `sink` as it arrives, for output too big to hold twice. Returns the
    /// exit status and the error output (`shell_v2`), or, without it, plain output with status 0 and the errors dropped.
    /// More than `maxOutput` bytes of output is not what the command can print: the call fails (`protocolViolation`).
    func streamShell(_ command: String, token: AdbOperationToken, maxOutput: Int, sink: (Data) -> Void) throws -> ShellResult {
        let features = try deviceFeatures(token)
        let socket = try openTransport(token)
        defer { socket.close() }
        if features.contains("shell_v2") {
            try AdbSmart.send(socket, "shell,v2,raw:\(command)")
            var result = ShellResult(status: -1, output: Data(), errorOutput: Data())
            var received = 0
            try readShellPackets(socket) { id, payload in
                switch id {
                case 1:
                    received += payload.count
                    guard received <= maxOutput else { throw AdbError.protocolViolation("a command printed more than \(maxOutput) bytes") }
                    sink(payload)
                case 2: if result.errorOutput.count < Self.errorOutputLimit { result.errorOutput.append(payload) }
                case 3: result.status = Int32(payload.first ?? 255)
                default: break
                }
                return true
            }
            guard result.status >= 0 else { throw AdbError.connectionLost("the command ended without an exit status") }
            return result
        }
        try AdbSmart.send(socket, "exec:\(command) 2>/dev/null")
        var buffer = [UInt8](repeating: 0, count: 256 * 1024)
        var received = 0
        while true {
            let got = try buffer.withUnsafeMutableBytes { try socket.readSome(into: $0.baseAddress!, capacity: $0.count) }
            if got == 0 { break }
            received += got
            guard received <= maxOutput else { throw AdbError.protocolViolation("a command printed more than \(maxOutput) bytes") }
            sink(Data(buffer[0..<got]))
        }
        return ShellResult(status: 0, output: Data(), errorOutput: Data())
    }

    /// Reads the packets of the shell protocol (an id byte, a 32-bit length, the bytes) until the exit status arrives
    /// or the stream ends.
    private func readShellPackets(_ socket: AdbSocket, handle: (UInt8, Data) throws -> Bool) throws {
        while true {
            let head: [UInt8]
            do { head = try socket.readBytes(5) } catch AdbError.connectionLost { return }
            let length = Int(head.le32(1))
            guard length <= 16 * 1024 * 1024 else { throw AdbError.protocolViolation("a shell packet of \(length) bytes") }
            var payload = Data(count: length)
            try payload.withUnsafeMutableBytes { pointer in
                if length > 0 { try socket.readFully(into: pointer.baseAddress!, count: length) }
            }
            _ = try handle(head[0], payload)
            if head[0] == 3 { return }
        }
    }

    private func readToEnd(_ socket: AdbSocket, limit: Int) throws -> Data {
        var output = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let got = try buffer.withUnsafeMutableBytes { try socket.readSome(into: $0.baseAddress!, capacity: $0.count) }
            if got == 0 { return output }
            guard output.count + got <= limit else { throw AdbError.protocolViolation("a command printed more than \(limit) bytes") }
            output.append(contentsOf: buffer[0..<got])
        }
    }
}

/// The connections waiting for their next operation, and what is known of the device.
///
/// `@unchecked Sendable`: all state is behind `lock`.
final class PoolState: @unchecked Sendable {
    private let lock = NSLock()
    private var idle: [SyncSession] = []
    private var knownFeatures: Set<String>?

    var features: Set<String>? {
        lock.lock()
        defer { lock.unlock() }
        return knownFeatures
    }

    var idleCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return idle.count
    }

    func setFeatures(_ features: Set<String>) {
        lock.lock()
        knownFeatures = features
        lock.unlock()
    }

    func forgetFeatures() {
        lock.lock()
        knownFeatures = nil
        lock.unlock()
    }

    func takeIdle() -> SyncSession? {
        lock.lock()
        defer { lock.unlock() }
        return idle.popLast()
    }

    /// Keeps a clean session for later; `false` (the caller closes it) when the pool is full.
    func putIdle(_ session: SyncSession, limit: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard idle.count < limit else { return false }
        idle.append(session)
        return true
    }

    func drainIdle() -> [SyncSession] {
        lock.lock()
        defer { lock.unlock() }
        let all = idle
        idle = []
        return all
    }
}
