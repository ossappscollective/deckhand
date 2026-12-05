import Darwin
import Foundation

public struct LocalHTTPRequest: Sendable {
    public var method: String
    public var path: String
    public var headers: [HTTPHeader]
    public var body: Data

    public init(method: String, path: String, headers: [HTTPHeader] = [], body: Data = Data()) {
        self.method = method
        self.path = path
        self.headers = headers
        self.body = body
    }
}

public struct LocalHTTPResponse: Sendable {
    public var status: Int
    public var headers: [HTTPHeader]
    public var body: Data

    public init(status: Int, headers: [HTTPHeader] = [], body: Data = Data()) {
        self.status = status
        self.headers = headers
        self.body = body
    }

    public static func json(_ body: Data, status: Int = 200) -> LocalHTTPResponse {
        LocalHTTPResponse(status: status, headers: [HTTPHeader("Content-Type", "application/json")], body: body)
    }

    public static func text(_ text: String, status: Int, headers: [HTTPHeader] = []) -> LocalHTTPResponse {
        LocalHTTPResponse(status: status, headers: [HTTPHeader("Content-Type", "text/plain; charset=utf-8")] + headers,
                          body: Data(text.utf8))
    }
}

public enum LocalHTTPServerError: Error, Equatable, CustomStringConvertible {
    case bind(String)

    public var description: String {
        switch self {
        case .bind(let reason): reason
        }
    }
}

/// A small HTTP/1.1 server on the loopback interface, one thread for each connection. It is for local tools talking
/// to the app, so it keeps to what they need: requests with a length, answers with a length, keep-alive.
public final class LocalHTTPServer: @unchecked Sendable {
    public typealias Handler = @Sendable (LocalHTTPRequest) async -> LocalHTTPResponse

    private let requestedPort: Int
    private let handler: Handler
    private let maxBody: Int
    private let lock = NSLock()
    private var listener: Int32 = -1
    private var running = false
    private var connections: [ObjectIdentifier: SocketChannel] = [:]
    public private(set) var port = 0

    public init(port: Int, maxBody: Int = 8 * 1024 * 1024, handler: @escaping Handler) {
        requestedPort = port
        self.maxBody = maxBody
        self.handler = handler
    }

    public var isRunning: Bool { lock.withLock { running } }

    /// Starts listening on 127.0.0.1 and returns the port (the one asked for, or a free one for 0).
    @discardableResult
    public func start() throws -> Int {
        guard !isRunning else { return port }
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw LocalHTTPServerError.bind("could not create a socket") }
        var one: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = UInt16(requestedPort).bigEndian
        address.sin_addr = in_addr(s_addr: UInt32(0x7f000001).bigEndian)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(descriptor, 32) == 0 else {
            let reason = String(cString: strerror(errno))
            Darwin.close(descriptor)
            throw LocalHTTPServerError.bind(requestedPort == 0 ? "no free port: \(reason)" : "port \(requestedPort) is not available: \(reason)")
        }
        var actual = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &actual) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) }
        }
        port = Int(UInt16(bigEndian: actual.sin_port))
        lock.withLock {
            listener = descriptor
            running = true
        }
        let thread = Thread { [weak self] in self?.acceptLoop(descriptor) }
        thread.name = "deckhand.http.accept"
        thread.start()
        return port
    }

    public func stop() {
        let (descriptor, open) = lock.withLock { () -> (Int32, [SocketChannel]) in
            defer {
                running = false
                listener = -1
                connections = [:]
            }
            return (listener, Array(connections.values))
        }
        if descriptor >= 0 {
            shutdown(descriptor, SHUT_RDWR)
            Darwin.close(descriptor)
        }
        open.forEach { $0.close() }
    }

    private func acceptLoop(_ descriptor: Int32) {
        while lock.withLock({ running && listener == descriptor }) {
            let client = accept(descriptor, nil, nil)
            if client < 0 {
                if errno == EINTR { continue }
                return
            }
            // a client that goes quiet must not hold its thread for ever
            var idle = timeval(tv_sec: 300, tv_usec: 0)
            setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &idle, socklen_t(MemoryLayout<timeval>.size))
            let channel = SocketChannel(descriptor: client)
            lock.withLock { connections[ObjectIdentifier(channel)] = channel }
            let thread = Thread { [self] in
                serve(channel)
                _ = lock.withLock { connections.removeValue(forKey: ObjectIdentifier(channel)) }
                channel.close()
            }
            thread.name = "deckhand.http.client"
            thread.start()
        }
    }

    private func serve(_ channel: SocketChannel) {
        let reader = ByteReader(channel)
        while true {
            guard let headData = try? reader.read(through: HTTPProtocol.crlfcrlf), !headData.isEmpty else { return }
            guard let head = try? HTTPProtocol.parseRequestHead(headData) else {
                send(.text("Bad request", status: 400), to: channel, keepAlive: false)
                return
            }
            guard !head.headers.hasToken("chunked", in: "Transfer-Encoding") else {
                send(.text("Chunked requests are not supported", status: 411), to: channel, keepAlive: false)
                return
            }
            var body = Data()
            if case .length(let length) = HTTPProtocol.framing(forRequest: head) {
                guard length <= maxBody else {
                    send(.text("Request too large", status: 413), to: channel, keepAlive: false)
                    return
                }
                body = (try? reader.read(exactly: length)) ?? Data()
                guard body.count == length else { return }
            }
            let request = LocalHTTPRequest(method: head.method, path: head.target, headers: head.headers, body: body)
            let response = Self.await { await self.handler(request) }
            let keepAlive = HTTPProtocol.keepsAlive(version: head.version, headers: head.headers)
            guard send(response, to: channel, keepAlive: keepAlive), keepAlive else { return }
        }
    }

    @discardableResult
    private func send(_ response: LocalHTTPResponse, to channel: SocketChannel, keepAlive: Bool) -> Bool {
        var headers = response.headers
        headers.append(HTTPHeader("Content-Length", String(response.body.count)))
        headers.append(HTTPHeader("Connection", keepAlive ? "keep-alive" : "close"))
        let head = HTTPResponseHead(version: "HTTP/1.1", status: response.status, reason: Self.reason(response.status),
                                    headers: headers)
        do {
            try channel.write(HTTPProtocol.serialize(head) + response.body)
            return true
        } catch {
            return false
        }
    }

    static func reason(_ status: Int) -> String {
        switch status {
        case 200: "OK"
        case 202: "Accepted"
        case 204: "No Content"
        case 400: "Bad Request"
        case 401: "Unauthorized"
        case 403: "Forbidden"
        case 404: "Not Found"
        case 405: "Method Not Allowed"
        case 411: "Length Required"
        case 413: "Payload Too Large"
        default: "Status \(status)"
        }
    }

    private final class ResultBox: @unchecked Sendable {
        var value: LocalHTTPResponse?
    }

    /// Runs async work from a connection's own thread, which is not part of Swift's concurrency pool and may block.
    private static func `await`(_ work: @escaping @Sendable () async -> LocalHTTPResponse) -> LocalHTTPResponse {
        let box = ResultBox()
        let done = DispatchSemaphore(value: 0)
        Task {
            box.value = await work()
            done.signal()
        }
        done.wait()
        return box.value ?? .text("No answer", status: 500)
    }
}
