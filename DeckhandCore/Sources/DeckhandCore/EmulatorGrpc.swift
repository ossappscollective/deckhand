import Darwin
import Foundation

/// Where a running emulator's gRPC server listens. The emulator writes it to `pid_<pid>.ini` in its discovery folder.
public struct EmulatorEndpoint: Sendable, Equatable {
    public let port: UInt16
    public let token: String?

    public init(port: UInt16, token: String?) {
        self.port = port
        self.token = token
    }

    public static func defaultDirectories() -> [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [home.appending(path: "Library/Caches/TemporaryItems/avd/running"),
                URL(fileURLWithPath: NSTemporaryDirectory()).appending(path: "avd/running"),
                home.appending(path: ".android/avd/running")]
    }

    /// The server of the emulator whose adb serial is `serial` (`emulator-5554`), nil when there is none: a physical
    /// device, an emulator started without gRPC, or one that is gone.
    public static func locate(serial: String, directories: [URL] = defaultDirectories(),
                              isRunning: (Int32) -> Bool = processExists) -> EmulatorEndpoint? {
        guard serial.hasPrefix("emulator-") else { return nil }
        let consolePort = String(serial.dropFirst("emulator-".count))
        var best: (endpoint: EmulatorEndpoint, modified: Date)?
        for directory in directories {
            let files = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
            for file in files {
                guard let pid = processID(ofDiscoveryFile: file), isRunning(pid) else { continue }
                let url = directory.appending(path: file)
                guard let text = try? String(contentsOf: url, encoding: .utf8),
                      let endpoint = parse(text, consolePort: consolePort) else { continue }
                let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate ?? .distantPast
                if best == nil || modified > best!.modified { best = (endpoint, modified) }
            }
        }
        return best?.endpoint
    }

    static func processID(ofDiscoveryFile name: String) -> Int32? {
        guard name.hasPrefix("pid_"), name.hasSuffix(".ini") else { return nil }
        let digits = name.dropFirst(4).prefix { $0.isNumber }
        return Int32(digits)
    }

    static func parse(_ text: String, consolePort: String) -> EmulatorEndpoint? {
        var values: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            guard let separator = line.firstIndex(of: "=") else { continue }
            values[line[..<separator].trimmingCharacters(in: .whitespaces)] =
                line[line.index(after: separator)...].trimmingCharacters(in: .whitespaces)
        }
        guard values["port.serial"] == consolePort, let port = values["grpc.port"].flatMap(UInt16.init), port > 0
        else { return nil }
        return EmulatorEndpoint(port: port, token: values["grpc.token"].flatMap { $0.isEmpty ? nil : $0 })
    }

    public static func processExists(_ pid: Int32) -> Bool {
        kill(pid, 0) == 0 || errno == EPERM
    }
}

/// The few protobuf messages of the emulator's controller that the mirror needs.
enum EmulatorProtobuf {
    enum ImageEncoding: UInt64 { case png = 0, rgba8888 = 1, rgb888 = 2 }

    struct Image: Equatable {
        var encoding = ImageEncoding.png.rawValue
        var width = 0
        var height = 0
        /// Where the pixels are in the message that was parsed.
        var pixels = 0..<0
    }

    /// `ImageFormat`: the encoding wanted, and the box the picture has to fit in (0 keeps the screen's own size).
    static func imageFormat(_ encoding: ImageEncoding, width: Int, height: Int) -> [UInt8] {
        var message: [UInt8] = []
        appendVarint(field: 1, UInt64(encoding.rawValue), to: &message)
        appendVarint(field: 3, UInt64(width), to: &message)
        appendVarint(field: 4, UInt64(height), to: &message)
        return message
    }

    static func appendVarint(field: Int, _ value: UInt64, to message: inout [UInt8]) {
        appendVarint(UInt64(field << 3), to: &message)
        appendVarint(value, to: &message)
    }

    static func appendVarint(_ value: UInt64, to message: inout [UInt8]) {
        var rest = value
        while rest >= 0x80 {
            message.append(UInt8(rest & 0x7f) | 0x80)
            rest >>= 7
        }
        message.append(UInt8(rest))
    }

    /// `Image`: its `ImageFormat` (field 1) says what the bytes (field 4) are. Nil when the message is cut short.
    static func parseImage(_ message: UnsafeRawBufferPointer) -> Image? {
        var image = Image()
        var cursor = 0
        while cursor < message.count {
            guard let tag = varint(message, &cursor) else { return nil }
            switch (tag >> 3, tag & 7) {
            case (1, 2):
                guard let length = varint(message, &cursor).map(Int.init), length <= message.count - cursor else { return nil }
                guard parseImageFormat(UnsafeRawBufferPointer(rebasing: message[cursor..<(cursor + length)]), into: &image)
                else { return nil }
                cursor += length
            case (4, 2):
                guard let length = varint(message, &cursor).map(Int.init), length <= message.count - cursor else { return nil }
                image.pixels = cursor..<(cursor + length)
                cursor += length
            default:
                guard skip(wireType: tag & 7, in: message, at: &cursor) else { return nil }
            }
        }
        return image
    }

    private static func parseImageFormat(_ message: UnsafeRawBufferPointer, into image: inout Image) -> Bool {
        var cursor = 0
        while cursor < message.count {
            guard let tag = varint(message, &cursor) else { return false }
            if tag & 7 == 0, let value = varint(message, &cursor) {
                switch tag >> 3 {
                case 1: image.encoding = value
                case 3: image.width = Int(truncatingIfNeeded: value)
                case 4: image.height = Int(truncatingIfNeeded: value)
                default: break
                }
            } else if !skip(wireType: tag & 7, in: message, at: &cursor) {
                return false
            }
        }
        return true
    }

    private static func varint(_ bytes: UnsafeRawBufferPointer, _ cursor: inout Int) -> UInt64? {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while cursor < bytes.count, shift < 64 {
            let byte = bytes[cursor]
            cursor += 1
            result |= UInt64(byte & 0x7f) << shift
            if byte & 0x80 == 0 { return result }
            shift += 7
        }
        return nil
    }

    private static func skip(wireType: UInt64, in bytes: UnsafeRawBufferPointer, at cursor: inout Int) -> Bool {
        switch wireType {
        case 0: return varint(bytes, &cursor) != nil
        case 1: cursor += 8
        case 5: cursor += 4
        case 2:
            guard let length = varint(bytes, &cursor), length <= UInt64(bytes.count - cursor) else { return false }
            cursor += Int(length)
        default: return false
        }
        return cursor <= bytes.count
    }
}

/// Splits a gRPC byte stream into messages: a flag byte and a big-endian length come before each one.
struct GrpcMessageAssembler {
    enum AssemblyError: Error, Equatable {
        case compressed
        case oversized(Int)
    }

    private var header: [UInt8] = []
    private var message: [UInt8] = []
    private var remaining = 0
    private var inMessage = false

    static let maxMessage = 64 * 1024 * 1024

    /// Hands every message that `bytes` completes to `deliver`; it returns false to stop early.
    mutating func push(_ bytes: UnsafeRawBufferPointer, deliver: (UnsafeRawBufferPointer) -> Bool) throws {
        var cursor = 0
        while cursor < bytes.count {
            if !inMessage {
                let take = min(5 - header.count, bytes.count - cursor)
                header.append(contentsOf: UnsafeRawBufferPointer(rebasing: bytes[cursor..<(cursor + take)]))
                cursor += take
                guard header.count == 5 else { return }
                guard header[0] == 0 else { throw AssemblyError.compressed }
                remaining = header[1...4].reduce(0) { $0 << 8 | Int($1) }
                guard remaining <= Self.maxMessage else { throw AssemblyError.oversized(remaining) }
                header.removeAll(keepingCapacity: true)
                message.removeAll(keepingCapacity: true)
                message.reserveCapacity(remaining)
                inMessage = true
            }
            let take = min(remaining, bytes.count - cursor)
            message.append(contentsOf: UnsafeRawBufferPointer(rebasing: bytes[cursor..<(cursor + take)]))
            cursor += take
            remaining -= take
            if remaining == 0 {
                inMessage = false
                let keepGoing = message.withUnsafeBytes { deliver($0) }
                if !keepGoing { return }
            }
        }
    }
}

/// One server-streaming gRPC call to the emulator over HTTP/2 without TLS: the connection starts with the HTTP/2 preface
/// (the emulator speaks nothing else on this port), and the response headers are never decoded, because the call
/// only needs the messages. `run` blocks until the call ends; `cancel` ends it from another thread.
final class GrpcCall: @unchecked Sendable {
    enum CallError: Error, Equatable, LocalizedError {
        case cannotConnect
        case protocolViolation(String)
        case refused(String)

        var errorDescription: String? {
            switch self {
            case .cannotConnect: "Cannot reach the emulator's gRPC server"
            case .protocolViolation(let detail): "Unexpected answer from the emulator's gRPC server: \(detail)"
            case .refused(let detail): detail
            }
        }
    }

    private let endpoint: EmulatorEndpoint
    private let lock = NSLock()
    private var connection: TCPConnection?
    private var cancelled = false

    static let controller = "/android.emulation.control.EmulatorController/"
    private static let streamID: UInt32 = 1
    private static let window: UInt32 = 1 << 24
    private static let maxFrame = 1 << 20

    init(endpoint: EmulatorEndpoint) {
        self.endpoint = endpoint
    }

    func cancel() {
        let connection = lock.withLock {
            cancelled = true
            return self.connection
        }
        connection?.close()
    }

    /// Sends `request` to `method` of the emulator controller and hands each answer to `onMessage` (return false to
    /// hang up). Returns when the server ends the call, `onMessage` stops it, or `cancel` was called.
    func run(method: String, request: [UInt8], onMessage: (UnsafeRawBufferPointer) -> Bool) throws {
        guard let connection = TCPConnection.connect(port: endpoint.port, receiveBuffer: 4 << 20) else {
            throw CallError.cannotConnect
        }
        let proceed: Bool = lock.withLock {
            guard !cancelled else { return false }
            self.connection = connection
            return true
        }
        defer { connection.close() }
        guard proceed else { return }

        connection.write(Self.opening(path: Self.controller + method, endpoint: endpoint, request: request))
        try readLoop(connection, onMessage: onMessage)
    }

    private var isCancelled: Bool { lock.withLock { cancelled } }

    private func readLoop(_ connection: TCPConnection, onMessage: (UnsafeRawBufferPointer) -> Bool) throws {
        let capacity = Self.maxFrame + 9 + 64 * 1024
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: capacity, alignment: 16)
        defer { buffer.deallocate() }
        var filled = 0
        var unacknowledged: UInt32 = 0
        var assembler = GrpcMessageAssembler()
        var stopped = false
        var gotAnswer = false

        while !stopped {
            let count = connection.read(into: UnsafeMutableRawBufferPointer(rebasing: buffer[filled...]))
            guard count > 0 else {
                if isCancelled || gotAnswer { return }
                throw CallError.refused("The emulator closed its gRPC connection")
            }
            filled += count
            var position = 0
            while filled - position >= 9 {
                let header = UnsafeRawBufferPointer(rebasing: buffer[position..<(position + 9)])
                let length = Int(header[0]) << 16 | Int(header[1]) << 8 | Int(header[2])
                guard length <= Self.maxFrame else { throw CallError.protocolViolation("HTTP/2 frame of \(length) bytes") }
                guard filled - position >= 9 + length else { break }
                let type = header[3]
                let flags = header[4]
                let payload = UnsafeRawBufferPointer(rebasing: buffer[(position + 9)..<(position + 9 + length)])
                position += 9 + length

                switch type {
                case 0:   // DATA
                    var data = payload
                    if flags & 0x08 != 0 {
                        guard let padding = data.first.map(Int.init), padding < data.count else {
                            throw CallError.protocolViolation("bad padding")
                        }
                        data = UnsafeRawBufferPointer(rebasing: data[1..<(data.count - padding)])
                    }
                    do {
                        try assembler.push(data) { message in
                            gotAnswer = true
                            if !onMessage(message) { stopped = true }
                            return !stopped
                        }
                    } catch {
                        throw CallError.protocolViolation("\(error)")
                    }
                    unacknowledged += UInt32(length)
                    if unacknowledged >= Self.window / 4 {
                        connection.write(Self.windowUpdate(stream: 0, by: unacknowledged)
                                         + Self.windowUpdate(stream: Self.streamID, by: unacknowledged))
                        unacknowledged = 0
                    }
                    if flags & 0x01 != 0 { stopped = true }
                case 1 where flags & 0x01 != 0:   // trailers: the call is over
                    stopped = true
                case 3, 7:   // RST_STREAM, GOAWAY
                    if gotAnswer { stopped = true } else { throw CallError.refused("The emulator ended the gRPC call") }
                case 4 where flags & 0x01 == 0:   // SETTINGS
                    connection.write(Self.frame(type: 4, flags: 0x01, stream: 0, payload: []))
                case 6 where flags & 0x01 == 0:   // PING
                    connection.write(Self.frame(type: 6, flags: 0x01, stream: 0, payload: [UInt8](payload)))
                default:
                    break
                }
                if stopped { break }
            }
            if position > 0 {
                if filled > position { memmove(buffer.baseAddress!, buffer.baseAddress! + position, filled - position) }
                filled -= position
            }
        }
    }

    // MARK: Writing frames

    static func frame(type: UInt8, flags: UInt8, stream: UInt32, payload: [UInt8]) -> Data {
        var bytes: [UInt8] = [UInt8(payload.count >> 16 & 0xff), UInt8(payload.count >> 8 & 0xff), UInt8(payload.count & 0xff),
                              type, flags]
        bytes += bigEndian(stream & 0x7fff_ffff)
        return Data(bytes + payload)
    }

    static func windowUpdate(stream: UInt32, by increment: UInt32) -> Data {
        frame(type: 8, flags: 0, stream: stream, payload: bigEndian(increment))
    }

    /// The preface, our settings (a large window, so the pictures flow without waiting), and the request.
    static func opening(path: String, endpoint: EmulatorEndpoint, request: [UInt8]) -> Data {
        var data = Data("PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n".utf8)
        let settings: [(id: UInt16, value: UInt32)] = [(2, 0), (4, window), (5, UInt32(maxFrame))]
        data += frame(type: 4, flags: 0, stream: 0, payload: settings.flatMap { [UInt8($0.id >> 8), UInt8($0.id & 0xff)] + bigEndian($0.value) })
        data += windowUpdate(stream: 0, by: window - 65_535)

        var headers: [UInt8] = [0x83, 0x86]   // :method POST, :scheme http, from the HPACK static table
        headers += hpackLiteral(nameIndex: 4, value: path)
        headers += hpackLiteral(nameIndex: 1, value: "127.0.0.1:\(endpoint.port)")
        headers += hpackLiteral(name: "content-type", value: "application/grpc")
        headers += hpackLiteral(name: "te", value: "trailers")
        if let token = endpoint.token { headers += hpackLiteral(name: "authorization", value: "Bearer \(token)") }
        data += frame(type: 1, flags: 0x04, stream: streamID, payload: headers)   // END_HEADERS

        let message = [0] + bigEndian(UInt32(request.count)) + request
        data += frame(type: 0, flags: 0x01, stream: streamID, payload: message)   // END_STREAM: nothing more to send
        return data
    }

    private static func bigEndian(_ value: UInt32) -> [UInt8] {
        [UInt8(value >> 24 & 0xff), UInt8(value >> 16 & 0xff), UInt8(value >> 8 & 0xff), UInt8(value & 0xff)]
    }

    /// A header the receiver does not index, its name taken from the static table.
    private static func hpackLiteral(nameIndex: Int, value: String) -> [UInt8] {
        hpackInteger(nameIndex, prefix: 4, flags: 0x00) + hpackString(value)
    }

    private static func hpackLiteral(name: String, value: String) -> [UInt8] {
        [0x00] + hpackString(name) + hpackString(value)
    }

    private static func hpackString(_ value: String) -> [UInt8] {
        let bytes = Array(value.utf8)
        return hpackInteger(bytes.count, prefix: 7, flags: 0x00) + bytes
    }

    private static func hpackInteger(_ value: Int, prefix: Int, flags: UInt8) -> [UInt8] {
        let limit = (1 << prefix) - 1
        guard value >= limit else { return [flags | UInt8(value)] }
        var bytes = [flags | UInt8(limit)]
        var rest = value - limit
        while rest >= 128 {
            bytes.append(UInt8(rest % 128) | 0x80)
            rest /= 128
        }
        bytes.append(UInt8(rest))
        return bytes
    }
}
