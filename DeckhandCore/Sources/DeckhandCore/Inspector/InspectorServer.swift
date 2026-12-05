import Darwin
import Foundation

/// An app of a simulator that has the inspector library in it, and is connected.
public struct InspectorApp: Equatable, Sendable {
    public var pid: Int
    public var bundleId: String
    public var name: String
    public var udid: String
    public var isActive: Bool
}

public enum InspectorError: LocalizedError, Equatable, CustomStringConvertible, Sendable {
    case noApp
    case disconnected
    case timeout
    case app(String)
    case bind(String)

    public var description: String {
        switch self {
        case .noApp: "The app in front of this simulator does not have the inspector: it is loaded when an app starts"
        case .disconnected: "The app closed its connection"
        case .timeout: "The app did not answer"
        case .app(let message): message
        case .bind(let reason): reason
        }
    }

    public var errorDescription: String? { description }
}

/// What the inspector libraries inside simulator apps connect to: a unix socket, one connection for each app, and a line of
/// JSON each way. The apps connect out and never listen, so nothing else on this Mac can reach them.
public final class InspectorServer: @unchecked Sendable {
    public static var defaultPath: String { "/tmp/deckhand-inspector-\(getuid()).sock" }

    public let path: String
    /// Called, off the main thread, when an app connects, goes away or changes between the front and the back.
    public var onChange: (@Sendable () -> Void)?

    private final class Connection: @unchecked Sendable {
        let serial: Int
        let channel: SocketChannel
        /// The device of the listener it came in on, when that has one.
        let deviceId: String?
        var app: InspectorApp?
        var pending: [Int: CheckedContinuation<JSONValue, Error>] = [:]
        init(serial: Int, channel: SocketChannel, deviceId: String?) {
            self.serial = serial
            self.channel = channel
            self.deviceId = deviceId
        }
    }

    /// A socket apps connect to. The one for iOS simulators has no device: an app says which it is in. The ones for Android
    /// devices each belong to one, because `adb reverse` gives every device the same name to connect to.
    private struct Listener {
        let descriptor: Int32
        let path: String
        let deviceId: String?
    }

    private let lock = NSLock()
    private var listeners: [Int32: Listener] = [:]
    private var connections: [Int: Connection] = [:]
    private var nextSerial = 0
    private var nextRequest = 0

    public init(path: String = InspectorServer.defaultPath) {
        self.path = path
    }

    public var isRunning: Bool { lock.withLock { !listeners.isEmpty } }

    /// Listens on the default socket, for iOS simulators.
    public func start() throws {
        try listen(path: path, deviceId: nil)
    }

    /// Listens on another socket, whose connections all come from `deviceId`.
    public func listen(path: String, deviceId: String?) throws {
        guard !lock.withLock({ listeners.values.contains { $0.path == path } }) else { return }
        unlink(path)
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw InspectorError.bind("could not create a socket") }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8CString)
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
            Darwin.close(descriptor)
            throw InspectorError.bind("the socket path is too long")
        }
        withUnsafeMutablePointer(to: &address.sun_path) {
            $0.withMemoryRebound(to: CChar.self, capacity: bytes.count) { pointer in
                for (index, byte) in bytes.enumerated() { pointer[index] = byte }
            }
        }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, Darwin.listen(descriptor, 16) == 0 else {
            let reason = String(cString: strerror(errno))
            Darwin.close(descriptor)
            throw InspectorError.bind("could not listen on \(path): \(reason)")
        }
        // only this user's processes may connect
        chmod(path, 0o600)
        lock.withLock { listeners[descriptor] = Listener(descriptor: descriptor, path: path, deviceId: deviceId) }
        let thread = Thread { [weak self] in self?.acceptLoop(descriptor, deviceId: deviceId) }
        thread.name = "deckhand.inspector.accept"
        thread.start()
    }

    /// Stops listening on a socket, and drops the apps that came in on it.
    public func stopListening(path: String) {
        let (closed, open) = lock.withLock { () -> ([Listener], [Connection]) in
            let closed = listeners.values.filter { $0.path == path }
            for listener in closed { listeners[listener.descriptor] = nil }
            // apps of simulators connect on the default socket and say which they are: they are not dropped by the path alone
            return (closed, [])
        }
        closed.forEach(close)
        _ = open
    }

    /// Stops listening for one Android device, and drops its apps.
    public func stopListening(deviceId: String) {
        let (closed, open) = lock.withLock { () -> ([Listener], [Connection]) in
            let closed = listeners.values.filter { $0.deviceId == deviceId }
            for listener in closed { listeners[listener.descriptor] = nil }
            let open = connections.values.filter { $0.deviceId == deviceId }
            for connection in open { connections[connection.serial] = nil }
            return (closed, open)
        }
        closed.forEach(close)
        for connection in open {
            connection.channel.close()
            failPending(of: connection, with: InspectorError.disconnected)
        }
    }

    public func stop() {
        let (closed, open) = lock.withLock { () -> ([Listener], [Connection]) in
            defer {
                listeners = [:]
                connections = [:]
            }
            return (Array(listeners.values), Array(connections.values))
        }
        closed.forEach(close)
        for connection in open {
            connection.channel.close()
            failPending(of: connection, with: InspectorError.disconnected)
        }
    }

    private func close(_ listener: Listener) {
        shutdown(listener.descriptor, SHUT_RDWR)
        Darwin.close(listener.descriptor)
        unlink(listener.path)
    }

    /// Every connected app.
    public func allApps() -> [InspectorApp] { lock.withLock { connections.values.compactMap(\.app) } }

    /// The apps of a simulator that are connected, the one in front first.
    public func apps(udid: String) -> [InspectorApp] {
        lock.withLock {
            connections.values.sorted { $0.serial > $1.serial }.compactMap(\.app).filter { $0.udid == udid }
                .sorted { $0.isActive && !$1.isActive }
        }
    }

    // MARK: Requests

    /// Asks the app that is in front on `udid`, and gives its answer. An app that is in the background is not asked: it may
    /// be alive and connected, but it is not what the screen shows, and answering from it would keep showing an app the
    /// person has left.
    public func request(udid: String, op: String, _ parameters: [String: JSONValue] = [:],
                        timeout: Duration = .seconds(10)) async throws -> JSONValue {
        let connection = try lock.withLock { () -> Connection in
            let front = connections.values.filter { $0.app?.udid == udid && $0.app?.isActive == true }
                .max { $0.serial < $1.serial }
            guard let front else { throw InspectorError.noApp }
            return front
        }
        return try await ask(connection, op: op, parameters, timeout: timeout)
    }

    /// Asks every connected app of `udid`, front or not: for what has to reach them all, such as putting changes back. The
    /// first failure is thrown once all have answered.
    public func requestAll(udid: String, op: String, _ parameters: [String: JSONValue] = [:],
                           timeout: Duration = .seconds(10)) async throws {
        let all = lock.withLock { connections.values.filter { $0.app?.udid == udid }.sorted { $0.serial < $1.serial } }
        guard !all.isEmpty else { throw InspectorError.noApp }
        var failure: Error?
        for connection in all {
            do { _ = try await ask(connection, op: op, parameters, timeout: timeout) } catch { failure = failure ?? error }
        }
        if let failure { throw failure }
    }

    private func ask(_ connection: Connection, op: String, _ parameters: [String: JSONValue], timeout: Duration) async throws -> JSONValue {
        let id = lock.withLock { () -> Int in
            nextRequest += 1
            return nextRequest
        }
        var message = parameters
        message["t"] = "req"
        message["id"] = .int(id)
        message["op"] = .string(op)
        var line = try JSONEncoder.sorted.encode(JSONValue.object(message))
        line.append(0x0a)
        let timer = Task { [weak self] in
            try await Task.sleep(for: timeout)
            self?.fail(connection, id: id, with: InspectorError.timeout)
        }
        defer { timer.cancel() }
        return try await withCheckedThrowingContinuation { continuation in
            lock.withLock { connection.pending[id] = continuation }
            do {
                try connection.channel.write(line)
            } catch {
                fail(connection, id: id, with: InspectorError.disconnected)
            }
        }
    }

    private func fail(_ connection: Connection, id: Int, with error: Error) {
        let continuation = lock.withLock { connection.pending.removeValue(forKey: id) }
        continuation?.resume(throwing: error)
    }

    private func failPending(of connection: Connection, with error: Error) {
        let pending = lock.withLock { () -> [CheckedContinuation<JSONValue, Error>] in
            defer { connection.pending = [:] }
            return Array(connection.pending.values)
        }
        for continuation in pending { continuation.resume(throwing: error) }
    }

    // MARK: Connections

    private func acceptLoop(_ descriptor: Int32, deviceId: String?) {
        while lock.withLock({ listeners[descriptor] != nil }) {
            let client = accept(descriptor, nil, nil)
            if client < 0 {
                if errno == EINTR { continue }
                return
            }
            let channel = SocketChannel(descriptor: client)
            let connection = lock.withLock { () -> Connection in
                nextSerial += 1
                let connection = Connection(serial: nextSerial, channel: channel, deviceId: deviceId)
                connections[connection.serial] = connection
                return connection
            }
            let thread = Thread { [weak self] in self?.read(connection) }
            thread.name = "deckhand.inspector.client"
            thread.start()
        }
    }

    private func read(_ connection: Connection) {
        let reader = ByteReader(connection.channel)
        while let line = try? reader.readLine() {
            guard let message = try? JSONDecoder().decode(JSONValue.self, from: line) else { continue }
            handle(message, from: connection)
        }
        connection.channel.close()
        lock.withLock { _ = connections.removeValue(forKey: connection.serial) }
        failPending(of: connection, with: InspectorError.disconnected)
        onChange?()
    }

    private func handle(_ message: JSONValue, from connection: Connection) {
        switch message["t"]?.string {
        case "hello":
            lock.withLock {
                connection.app = InspectorApp(pid: message["pid"]?.int ?? 0, bundleId: message["bundle"]?.string ?? "",
                                              name: message["name"]?.string ?? "",
                                              // the socket an Android app came in on says which device it is on
                                              udid: connection.deviceId ?? message["udid"]?.string ?? "",
                                              isActive: message["active"]?.bool ?? false)
            }
            onChange?()
        case "active":
            lock.withLock { connection.app?.isActive = message["active"]?.bool ?? false }
            onChange?()
        case "res":
            guard let id = message["id"]?.int else { return }
            let continuation = lock.withLock { connection.pending.removeValue(forKey: id) }
            if message["ok"]?.bool == true || message["ok"]?.int == 1 {
                continuation?.resume(returning: message)
            } else {
                continuation?.resume(throwing: InspectorError.app(message["error"]?.string ?? "The app refused"))
            }
        default:
            break
        }
    }
}
