import Darwin
import Foundation

/// A blocking TCP connection to the adb server. Reads and writes give up after the timeout, `abort()` (any thread) wakes a
/// blocked read at once: that is how a cancelled operation lets go of its socket.
///
/// `@unchecked Sendable`: the descriptor is guarded by `lock`, and `abort()` only calls `shutdown`, so it is safe from
/// the thread that cancels while the owner blocks in `read`. Everything else is used by one thread at a time.
final class AdbSocket: @unchecked Sendable {
    private let lock = NSLock()
    private var descriptor: Int32

    private init(descriptor: Int32) { self.descriptor = descriptor }

    deinit { close() }

    static func connect(host: String, port: UInt16, connectTimeout: TimeInterval, ioTimeout: TimeInterval) throws -> AdbSocket {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var found: UnsafeMutablePointer<addrinfo>?
        let resolved = getaddrinfo(host, String(port), &hints, &found)
        guard resolved == 0, let first = found else {
            throw AdbError.serverUnreachable("\(host):\(port): \(String(cString: gai_strerror(resolved)))")
        }
        defer { freeaddrinfo(found) }
        var lastReason = "no address"
        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let info = cursor {
            cursor = info.pointee.ai_next
            let descriptor = socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
            if descriptor < 0 { lastReason = String(cString: strerror(errno)); continue }
            if let reason = open(descriptor, info.pointee.ai_addr, info.pointee.ai_addrlen, timeout: connectTimeout) {
                lastReason = reason
                Darwin.close(descriptor)
                continue
            }
            configure(descriptor, ioTimeout: ioTimeout)
            return AdbSocket(descriptor: descriptor)
        }
        throw AdbError.serverUnreachable("\(host):\(port): \(lastReason)")
    }

    /// Connects without blocking forever; the reason when it did not.
    private static func open(_ descriptor: Int32, _ address: UnsafePointer<sockaddr>?, _ length: socklen_t, timeout: TimeInterval) -> String? {
        let flags = fcntl(descriptor, F_GETFL)
        _ = fcntl(descriptor, F_SETFL, flags | O_NONBLOCK)
        var result = Darwin.connect(descriptor, address, length)
        if result != 0, errno == EINPROGRESS {
            var wait = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
            let ready = poll(&wait, 1, Int32(max(1, timeout * 1000)))
            if ready == 0 { return "timed out" }
            if ready < 0 { return String(cString: strerror(errno)) }
            var error: Int32 = 0
            var size = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(descriptor, SOL_SOCKET, SO_ERROR, &error, &size)
            if error != 0 { return String(cString: strerror(error)) }
            result = 0
        }
        if result != 0 { return String(cString: strerror(errno)) }
        _ = fcntl(descriptor, F_SETFL, flags)
        return nil
    }

    private static func configure(_ descriptor: Int32, ioTimeout: TimeInterval) {
        let whole = Int(ioTimeout)
        var timeout = timeval(tv_sec: whole, tv_usec: Int32((ioTimeout - Double(whole)) * 1_000_000))
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        // small request and answer pairs would wait for delayed acks otherwise
        var on: Int32 = 1
        setsockopt(descriptor, Int32(IPPROTO_TCP), TCP_NODELAY, &on, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var buffer: Int32 = 1 << 20
        setsockopt(descriptor, SOL_SOCKET, SO_RCVBUF, &buffer, socklen_t(MemoryLayout<Int32>.size))
    }

    private var current: Int32 {
        lock.lock()
        defer { lock.unlock() }
        return descriptor
    }

    var isOpen: Bool { current >= 0 }

    /// Wakes a read or write that is blocked on another thread; the socket is closed by its owner afterwards.
    func abort() {
        lock.lock()
        if descriptor >= 0 { shutdown(descriptor, SHUT_RDWR) }
        lock.unlock()
    }

    func close() {
        lock.lock()
        let old = descriptor
        descriptor = -1
        lock.unlock()
        if old >= 0 { Darwin.close(old) }
    }

    /// Fills `count` bytes of memory from the socket.
    func readFully(into memory: UnsafeMutableRawPointer, count: Int) throws {
        let descriptor = current
        guard descriptor >= 0 else { throw AdbError.connectionLost("the connection is closed") }
        var done = 0
        while done < count {
            let got = Darwin.read(descriptor, memory + done, count - done)
            if got > 0 { done += got; continue }
            if got == 0 { throw AdbError.connectionLost("the connection closed mid-message") }
            switch errno {
            case EINTR: continue
            case EAGAIN: throw AdbError.timeout
            default: throw AdbError.connectionLost(String(cString: strerror(errno)))
            }
        }
    }

    func readBytes(_ count: Int) throws -> [UInt8] {
        guard count > 0 else { return [] }
        var bytes = [UInt8](repeating: 0, count: count)
        try bytes.withUnsafeMutableBytes { try readFully(into: $0.baseAddress!, count: count) }
        return bytes
    }

    /// Whatever arrives next, up to the size of the buffer; 0 at the end of the stream.
    func readSome(into memory: UnsafeMutableRawPointer, capacity: Int) throws -> Int {
        let descriptor = current
        guard descriptor >= 0 else { throw AdbError.connectionLost("the connection is closed") }
        while true {
            let got = Darwin.read(descriptor, memory, capacity)
            if got >= 0 { return got }
            switch errno {
            case EINTR: continue
            case EAGAIN: throw AdbError.timeout
            case ECONNRESET: return 0
            default: throw AdbError.connectionLost(String(cString: strerror(errno)))
            }
        }
    }

    func write(_ bytes: [UInt8]) throws {
        try bytes.withUnsafeBytes { try write(UnsafeRawBufferPointer($0)) }
    }

    func write(_ data: Data) throws {
        try data.withUnsafeBytes { try write($0) }
    }

    func write(_ buffer: UnsafeRawBufferPointer) throws {
        let descriptor = current
        guard descriptor >= 0 else { throw AdbError.connectionLost("the connection is closed") }
        guard let base = buffer.baseAddress else { return }
        var done = 0
        while done < buffer.count {
            let wrote = Darwin.write(descriptor, base + done, buffer.count - done)
            if wrote >= 0 { done += wrote; continue }
            switch errno {
            case EINTR: continue
            case EAGAIN: throw AdbError.timeout
            default: throw AdbError.connectionLost(String(cString: strerror(errno)))
            }
        }
    }
}

extension Array where Element == UInt8 {
    func le32(_ at: Int) -> UInt32 {
        UInt32(self[at]) | UInt32(self[at + 1]) << 8 | UInt32(self[at + 2]) << 16 | UInt32(self[at + 3]) << 24
    }

    func le64(_ at: Int) -> UInt64 { UInt64(le32(at)) | UInt64(le32(at + 4)) << 32 }

    mutating func appendLE32(_ value: UInt32) {
        append(UInt8(value & 0xff)); append(UInt8((value >> 8) & 0xff))
        append(UInt8((value >> 16) & 0xff)); append(UInt8((value >> 24) & 0xff))
    }
}
