import Darwin
import Foundation

/// One `STAT` answer: the raw bits of `st_mode`, the size in bytes, the modification time.
struct FileStat: Equatable {
    let mode: UInt32
    let size: UInt64
    let mtime: UInt32
}

/// One `LIST` entry.
struct DirEntry: Equatable {
    let name: String
    let mode: UInt32
    let size: UInt64
    let mtime: UInt32
}

enum SyncError: LocalizedError {
    case connect(String)
    case `protocol`(String)
    case device(String)

    var errorDescription: String? {
        switch self {
        case .connect(let reason): "could not reach the adb server: \(reason)"
        case .protocol(let detail): "the sync protocol is out of step: \(detail)"
        case .device(let detail): "the device refused the request: \(detail)"
        }
    }
}

/// Talks the adb `sync:` protocol through the adb server's smart socket: what a mount server would talk to for
/// stat, listing and reading, with none of the adb CLI in the way. One client is one connection; the operations of
/// a benchmark run (or of a mounted volume) ride it in turn.
///
/// `simulatedRTTms` and `simulatedMiBPerSecond` make an emulator stand in for a phone's USB or Wi-Fi link: the
/// protocol work and the bytes are real, the waiting is added where the link would have made one wait — half before
/// the request, half after the answer (one round trip per operation), and the transfer throttled to the bandwidth.
/// `connect()` also pays the round trip once, for the `sync:` handshake.
final class AdbSyncClient {
    let serial: String
    let host: String
    let port: UInt16

    var simulatedRTTms: Double = 0
    /// `.infinity` means no cap.
    var simulatedMiBPerSecond: Double = .infinity

    private var descriptor: Int32 = -1
    private var opStartedNs: Int64 = 0
    private var opBytes: Int = 0

    init(serial: String, host: String = "127.0.0.1", port: UInt16 = 5037) {
        self.serial = serial
        self.host = host
        self.port = port
    }

    deinit { close() }

    var isConnected: Bool { descriptor >= 0 }

    func close() {
        if descriptor >= 0 {
            Darwin.close(descriptor)
            descriptor = -1
        }
    }

    // MARK: smart socket

    /// Opens the sync service: a socket to the adb server, the transport of this device, then `sync:`.
    func connect() throws {
        close()
        let fresh = try Self.tcpConnect(host: host, port: port, receiveTimeout: 30)
        do {
            try Self.sendSmart(fresh, "host:transport:\(serial)")
            try Self.sendSmart(fresh, "sync:")
        } catch {
            Darwin.close(fresh)
            throw error
        }
        descriptor = fresh
        sleepMs(simulatedRTTms)
    }

    // MARK: operations

    /// `STAT` of one path. A path that is not there answers zeros (mode 0) on modern adbd, the same as the
    /// shell's stat failing.
    func stat(_ path: String) throws -> FileStat {
        sleepMs(simulatedRTTms / 2)
        beginOp()
        try sendFrame("STAT", path: path)
        let header = try readFrameHeader()
        guard header.id == "STAT" else { throw try failure(header, expected: "STAT") }
        // the answer is the id, then mode, size and modification time: the header's argument is the mode
        let rest = try Self.readExact(descriptor, 8)
        throttle(16)
        sleepMs(simulatedRTTms / 2)
        return FileStat(mode: header.arg, size: UInt64(Self.le32(rest[0..<4])), mtime: Self.le32(rest[4..<8]))
    }

    /// `LIST` of one folder, on the same connection: the answer already carries each entry's mode, size and time.
    /// The frame the probe found on adb 37: `DENT`, mode, size, mtime, the length of the name, then the name
    /// without a zero (older adb counted one), and a `DONE` that ends with twelve bytes of padding, read out so
    /// the next operation stays in step.
    func list(_ path: String) throws -> [DirEntry] {
        sleepMs(simulatedRTTms / 2)
        beginOp()
        try sendFrame("LIST", path: path)
        var entries: [DirEntry] = []
        while true {
            let header = try readFrameHeader()
            if header.id == "DONE" {
                _ = try Self.readExact(descriptor, 12)
                break
            }
            guard header.id == "DENT" else { throw try failure(header, expected: "DENT") }
            let meta = try Self.readExact(descriptor, 8)
            let nameLength = Self.le32(try Self.readExact(descriptor, 4))
            var name = try Self.readExact(descriptor, Int(nameLength))
            if name.last == 0 { name.removeLast() }   // older adb versions terminate the name
            throttle(24 + Int(nameLength))
            entries.append(DirEntry(name: String(decoding: name, as: UTF8.self),
                                    mode: header.arg,
                                    size: UInt64(Self.le32(meta[0..<4])),
                                    mtime: Self.le32(meta[4..<8])))
        }
        sleepMs(simulatedRTTms / 2)
        return entries
    }

    /// Streams a file with `RECV`, handing every chunk to `consume` (which may throw the bytes away). Returns the
    /// number of bytes the device sent.
    func recv(_ path: String, consume: (ArraySlice<UInt8>) -> Void = { _ in }) throws -> UInt64 {
        sleepMs(simulatedRTTms / 2)
        beginOp()
        try sendFrame("RECV", path: path)
        var total: UInt64 = 0
        while true {
            let header = try readFrameHeader()
            if header.id == "DONE" { break }
            guard header.id == "DATA" else { throw try failure(header, expected: "DATA") }
            let chunk = try Self.readExact(descriptor, Int(header.arg))
            throttle(chunk.count)
            total += UInt64(chunk.count)
            consume(chunk[...])
        }
        sleepMs(simulatedRTTms / 2)
        return total
    }

    /// The naive ranged read of a mount with nothing better: `RECV` from byte 0, the bytes before the window thrown
    /// away, the connection dropped once the window is had. Uses a connection of its own every time, because the
    /// stream is abandoned half-read, so the price of connecting is in the number.
    func recvRangeNaive(path: String, offset: UInt64, length: Int) throws -> [UInt8] {
        try connect()
        sleepMs(simulatedRTTms / 2)
        beginOp()
        try sendFrame("RECV", path: path)
        var collected: [UInt8] = []
        var position: UInt64 = 0
        while collected.count < length {
            let header = try readFrameHeader()
            guard header.id == "DATA" else { throw try failure(header, expected: "DATA") }
            let chunk = try Self.readExact(descriptor, Int(header.arg))
            throttle(chunk.count)
            let start = position
            position += UInt64(chunk.count)
            if start + UInt64(chunk.count) <= offset { continue }
            let into = Int(offset - start)
            let take = min(length - collected.count, chunk.count - into)
            collected.append(contentsOf: chunk[into..<(into + take)])
        }
        close()
        sleepMs(simulatedRTTms / 2)
        return collected
    }

    /// Runs one shell command with `exec:` — what `adb exec-out` does, without the adb CLI process — and returns its
    /// raw stdout. A ranged read this way is one fresh device-side process, which is what a mount server without a
    /// device-side helper pays per window.
    func execRaw(_ command: String) throws -> Data {
        sleepMs(simulatedRTTms / 2)
        beginOp()
        let execDescriptor = try Self.tcpConnect(host: host, port: port, receiveTimeout: 60)
        defer { Darwin.close(execDescriptor) }
        try Self.sendSmart(execDescriptor, "host:transport:\(serial)")
        try Self.sendSmart(execDescriptor, "exec:\(command)")
        var output = Data()
        var buffer = [UInt8](repeating: 0, count: 256 * 1024)
        try buffer.withUnsafeMutableBufferPointer { pointer in
            while true {
                let count = Darwin.read(execDescriptor, pointer.baseAddress!, pointer.count)
                if count == 0 { break }
                if count < 0 {
                    if errno == EINTR { continue }
                    throw SyncError.protocol("read failed: \(String(cString: strerror(errno)))")
                }
                output.append(pointer.baseAddress!, count: count)
                throttle(count)
            }
        }
        sleepMs(simulatedRTTms / 2)
        return output
    }

    // MARK: frames

    private struct FrameHeader {
        let id: String
        let arg: UInt32
    }

    private func readFrameHeader() throws -> FrameHeader {
        let bytes = try Self.readExact(descriptor, 8)
        return FrameHeader(id: String(decoding: bytes[0..<4], as: UTF8.self), arg: Self.le32(bytes[4..<8]))
    }

    private func sendFrame(_ id: String, path: String) throws {
        let pathBytes = Array(path.utf8)
        var message = Array(id.utf8)
        message.append(contentsOf: Self.le32(UInt32(pathBytes.count)))
        message.append(contentsOf: pathBytes)
        try Self.writeExact(descriptor, message)
    }

    /// The message of a frame that was not the one expected, read out so the connection stays in step, as an error.
    private func failure(_ header: FrameHeader, expected: String) throws -> SyncError {
        if header.id == "FAIL" {
            let detail = String(decoding: try Self.readExact(descriptor, Int(header.arg)), as: UTF8.self)
            return SyncError.device(detail.isEmpty ? "the request was refused" : detail)
        }
        return SyncError.protocol("expected \(expected), got \(header.id)")
    }

    // MARK: the simulated link

    private func beginOp() {
        opStartedNs = monotonicNs()
        opBytes = 0
    }

    /// Keeps a simulated bandwidth honest: after `count` more bytes, the whole operation must have taken at least
    /// bytes ÷ bandwidth. Small reads never feel it; a 64 MiB transfer does.
    private func throttle(_ count: Int) {
        opBytes += count
        guard simulatedMiBPerSecond.isFinite, simulatedMiBPerSecond > 0 else { return }
        let targetMs = Double(opBytes) / (simulatedMiBPerSecond * 1_048_576) * 1000
        let elapsedMs = Double(monotonicNs() - opStartedNs) / 1_000_000
        if elapsedMs < targetMs { sleepMs(targetMs - elapsedMs) }
    }

    // MARK: sockets

    private static func tcpConnect(host: String, port: UInt16, receiveTimeout: Int) throws -> Int32 {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw SyncError.connect("could not create a socket") }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr = in_addr(s_addr: inet_addr(host))
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else {
            let reason = String(cString: strerror(errno))
            Darwin.close(descriptor)
            throw SyncError.connect("\(host):\(port): \(reason). Is the adb server running? (`adb devices` starts it.)")
        }
        // a stuck device fails the benchmark instead of hanging it
        var timeout = timeval(tv_sec: receiveTimeout, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        // without this, small request-answer pairs suffer delayed acks and measure the network stack, not adb
        var noDelay: Int32 = 1
        setsockopt(descriptor, Int32(IPPROTO_TCP), TCP_NODELAY, &noDelay, socklen_t(MemoryLayout<Int32>.size))
        return descriptor
    }

    /// One smart-socket request: the length in hex, the payload, and `OKAY` (or `FAIL` and the reason) back.
    private static func sendSmart(_ descriptor: Int32, _ payload: String) throws {
        let bytes = Array(payload.utf8)
        var message = Array(String(format: "%04x", bytes.count).utf8)
        message.append(contentsOf: bytes)
        try writeExact(descriptor, message)
        let status = try readExact(descriptor, 4)
        guard status == Array("OKAY".utf8) else {
            if status == Array("FAIL".utf8) {
                let lengthBytes = try readExact(descriptor, 4)
                let length = lengthBytes.withUnsafeBufferPointer { pointer in
                    strtoul(String(decoding: pointer, as: UTF8.self).withCString { $0 }, nil, 16)
                }
                let detail = String(decoding: try readExact(descriptor, Int(length)), as: UTF8.self)
                throw SyncError.device(detail)
            }
            throw SyncError.protocol("expected OKAY, got \(String(decoding: status, as: UTF8.self))")
        }
    }

    private static func readExact(_ descriptor: Int32, _ count: Int) throws -> [UInt8] {
        guard count > 0 else { return [] }
        var buffer = [UInt8](repeating: 0, count: count)
        try buffer.withUnsafeMutableBufferPointer { pointer in
            var done = 0
            while done < count {
                let readCount = Darwin.read(descriptor, pointer.baseAddress! + done, count - done)
                if readCount == 0 { throw SyncError.protocol("the connection closed mid-message") }
                if readCount < 0 {
                    if errno == EINTR { continue }
                    throw SyncError.protocol("read failed: \(String(cString: strerror(errno)))")
                }
                done += readCount
            }
        }
        return buffer
    }

    private static func writeExact(_ descriptor: Int32, _ bytes: [UInt8]) throws {
        guard !bytes.isEmpty else { return }
        try bytes.withUnsafeBufferPointer { pointer in
            var done = 0
            while done < bytes.count {
                let written = Darwin.write(descriptor, pointer.baseAddress! + done, bytes.count - done)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw SyncError.protocol("write failed: \(String(cString: strerror(errno)))")
                }
                done += written
            }
        }
    }

    private static func le32(_ value: UInt32) -> [UInt8] {
        [UInt8(value & 0xff), UInt8((value >> 8) & 0xff), UInt8((value >> 16) & 0xff), UInt8((value >> 24) & 0xff)]
    }

    private static func le32(_ bytes: [UInt8]) -> UInt32 { le32(bytes[...]) }

    private static func le32(_ bytes: ArraySlice<UInt8>) -> UInt32 {
        var value: UInt32 = 0
        for (shift, byte) in zip([0, 8, 16, 24], bytes) { value |= UInt32(byte) << UInt32(shift) }
        return value
    }
}
