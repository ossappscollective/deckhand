import CoreMedia
import Darwin
import Foundation

/// An installed scrcpy whose bundled server Deckhand can drive directly.
public struct ScrcpyInstall: Sendable, Equatable {
    public let serverPath: String
    public let version: String

    public init(serverPath: String, version: String) {
        self.serverPath = serverPath
        self.version = version
    }

    /// The folders scrcpy and its server are installed under: where it was pointed at, and Homebrew's.
    private static func prefixes() -> [String] {
        OptionalTool.scrcpy.candidates().compactMap { $0.hasSuffix("/bin/scrcpy") ? String($0.dropLast("/bin/scrcpy".count)) : nil }
    }

    /// Looks for scrcpy and its server next to each other, as Homebrew lays them out.
    public static func locate(runner: any ShellRunner,
                              exists: @Sendable (String) -> Bool = { FileManager.default.fileExists(atPath: $0) },
                              environment: [String: String] = ProcessInfo.processInfo.environment) async -> ScrcpyInstall? {
        for prefix in prefixes() where exists("\(prefix)/bin/scrcpy") {
            let server = environment["SCRCPY_SERVER_PATH"] ?? "\(prefix)/share/scrcpy/scrcpy-server"
            guard exists(server),
                  let output = try? await runner.run("\(prefix)/bin/scrcpy", ["--version"]),
                  let version = parseVersion(output) else { continue }
            return ScrcpyInstall(serverPath: server, version: version)
        }
        return nil
    }

    static func parseVersion(_ output: String) -> String? {
        ToolVersion.parse(output)
    }
}

/// Reads scrcpy's video socket: device name, stream meta, then length-prefixed packets.
struct ScrcpyStreamParser {
    enum ParseError: Error, Equatable {
        case unsupportedCodec(String)
        case oversizedPacket(Int)
    }

    private enum Phase { case deviceName, streamMeta, packets }

    private var buffer = Data()
    private var phase = Phase.deviceName
    private(set) var deviceName = ""
    private(set) var width = 0
    private(set) var height = 0

    private static let deviceNameLength = 64
    private static let streamMetaLength = 16
    private static let packetHeaderLength = 12
    private static let maxPacket = 32 * 1024 * 1024

    /// Bytes received and not part of a packet yet.
    var pendingCount: Int { buffer.count }
    /// Where the pending bytes begin in their storage: it stays at 0 while what was read is let go of (`removeFirst` would walk it
    /// up and keep every byte that ever went through).
    var bufferStart: Int { buffer.startIndex }

    /// Returns the payload of every packet completed by `data` (the SPS/PPS packet included).
    mutating func push(_ data: Data) throws -> [Data] {
        buffer.append(data)
        var packets: [Data] = []
        // what is consumed is counted and cut off once, however many packets one push completes
        var consumed = 0
        defer { buffer.dropFront(consumed) }
        while true {
            let available = buffer.count - consumed
            let base = buffer.startIndex + consumed
            switch phase {
            case .deviceName:
                guard available >= Self.deviceNameLength else { return packets }
                let name = buffer[base..<(base + Self.deviceNameLength)].prefix { $0 != 0 }
                deviceName = String(decoding: name, as: UTF8.self)
                consumed += Self.deviceNameLength
                phase = .streamMeta
            case .streamMeta:
                guard available >= Self.streamMetaLength else { return packets }
                let codec = String(decoding: buffer[base..<(base + 4)], as: UTF8.self)
                guard codec == "h264" else { throw ParseError.unsupportedCodec(codec) }
                width = Int(buffer.bigEndian(at: consumed + 8, width: 4))
                height = Int(buffer.bigEndian(at: consumed + 12, width: 4))
                consumed += Self.streamMetaLength
                phase = .packets
            case .packets:
                guard available >= Self.packetHeaderLength else { return packets }
                // a session packet announces the new video size, which the device sends when it rotates:
                // its 12 bytes (flag word, width, height) have no payload
                if buffer[base] & 0x80 != 0 {
                    width = Int(buffer.bigEndian(at: consumed + 4, width: 4))
                    height = Int(buffer.bigEndian(at: consumed + 8, width: 4))
                    consumed += Self.packetHeaderLength
                    continue
                }
                let size = Int(buffer.bigEndian(at: consumed + 8, width: 4))
                guard size <= Self.maxPacket else { throw ParseError.oversizedPacket(size) }
                guard available >= Self.packetHeaderLength + size else { return packets }
                let start = base + Self.packetHeaderLength
                packets.append(Data(buffer[start..<(start + size)]))
                consumed += Self.packetHeaderLength + size
            }
        }
    }
}

/// Control-socket messages, in scrcpy's big-endian wire format.
enum ScrcpyControl {
    enum TouchAction: UInt8 { case down = 0, up = 1, move = 2 }

    static func key(code: Int, action: UInt8, meta: Int = 0) -> Data {
        var data = Data([0, action])
        data.append(contentsOf: bytes(Int32(code)))
        data.append(contentsOf: bytes(Int32(0)))   // repeat
        data.append(contentsOf: bytes(Int32(meta)))
        return data
    }

    /// A key as a hand presses it: each modifier of `meta` (`META_SHIFT_ON` 0x1, `META_ALT_ON` 0x2, `META_CTRL_ON` 0x1000) goes down as a
    /// key of its own first, the key goes down and up with them held, and the modifiers come up. A text field selects with Shift and an
    /// arrow only when it has seen Shift go down: the meta state of the arrow alone is not enough.
    static func keyPress(code: Int, meta: Int) -> [Data] {
        // left shift, left ctrl, left alt, each with the meta bits it sets
        let modifiers = [(meta: 0x1, key: 59, bits: 0x41), (0x1000, 113, 0x3000), (0x2, 57, 0x12)].filter { meta & $0.meta != 0 }
        var held = 0
        var messages: [Data] = []
        for modifier in modifiers {
            held |= modifier.bits
            messages.append(key(code: modifier.key, action: 0, meta: held))
        }
        messages.append(key(code: code, action: 0, meta: held))
        messages.append(key(code: code, action: 1, meta: held))
        for modifier in modifiers.reversed() {
            held &= ~modifier.bits
            messages.append(key(code: modifier.key, action: 1, meta: held))
        }
        return messages
    }

    static let maxTextLength = 300

    /// Typed text, UTF-8, as the device's key character map understands it.
    static func text(_ text: String) -> Data {
        let utf8 = Array(String(text.prefix(maxTextLength)).utf8)
        return Data([1]) + Data(bytes(UInt32(utf8.count))) + Data(utf8)
    }

    static let maxClipboardLength = 256 * 1024 - 14

    /// Sets the device clipboard; `paste` also presses paste once it is set.
    static func setClipboard(_ text: String, paste: Bool, sequence: UInt64 = 0) -> Data {
        var utf8 = Array(text.utf8)
        if utf8.count > maxClipboardLength { utf8 = Array(utf8.prefix(maxClipboardLength)) }
        return Data([9]) + Data(bytes(sequence)) + Data([paste ? 1 : 0]) + Data(bytes(UInt32(utf8.count))) + Data(utf8)
    }

    /// `x`/`y` are in the video frame's pixels; `width`/`height` are that frame's size.
    static func touch(_ action: TouchAction, x: Int, y: Int, width: Int, height: Int, finger: Int = 0) -> Data {
        var data = Data([2, action.rawValue])
        // scrcpy's own ids: -2 is the generic finger, -3 the virtual one it puts beside it for a pinch
        data.append(contentsOf: bytes(finger == 0 ? UInt64.max - 1 : UInt64.max - 2))
        data.append(contentsOf: bytes(Int32(x)))
        data.append(contentsOf: bytes(Int32(y)))
        data.append(contentsOf: bytes(UInt16(width)))
        data.append(contentsOf: bytes(UInt16(height)))
        data.append(contentsOf: bytes(action == .up ? UInt16(0) : UInt16(0xffff)))   // pressure
        data.append(contentsOf: bytes(Int32(0)))   // action button
        data.append(contentsOf: bytes(Int32(0)))   // buttons
        return data
    }

    private static func bytes<T: FixedWidthInteger>(_ value: T) -> [UInt8] {
        withUnsafeBytes(of: value.bigEndian) { Array($0) }
    }
}

/// What the device sends back on the control socket.
enum ScrcpyDeviceMessage: Equatable {
    case clipboard(String)
    case clipboardAck(UInt64)
    case other
}

struct ScrcpyDeviceMessageParser {
    private var buffer = Data()

    /// Bytes received and not part of a message yet.
    var pendingCount: Int { buffer.count }
    /// Where the pending bytes begin in their storage: it stays at 0 while what was read is let go of (`removeFirst` would walk it
    /// up and keep every byte that ever went through).
    var bufferStart: Int { buffer.startIndex }

    mutating func push(_ data: Data) -> [ScrcpyDeviceMessage] {
        buffer.append(data)
        var messages: [ScrcpyDeviceMessage] = []
        // what is consumed is counted and cut off once, however many messages one push completes
        var consumed = 0
        defer { buffer.dropFront(consumed) }
        while buffer.count > consumed {
            let available = buffer.count - consumed
            let base = buffer.startIndex + consumed
            switch buffer[base] {
            case 0:   // clipboard: length u32, text
                guard available >= 5 else { return messages }
                let length = Int(buffer.bigEndian(at: consumed + 1, width: 4))
                guard length <= 1 << 22 else { consumed = buffer.count; return messages }
                guard available >= 5 + length else { return messages }
                messages.append(.clipboard(String(decoding: buffer[(base + 5)..<(base + 5 + length)], as: UTF8.self)))
                consumed += 5 + length
            case 1:   // clipboard acknowledged: sequence u64
                guard available >= 9 else { return messages }
                messages.append(.clipboardAck(buffer.bigEndian(at: consumed + 1, width: 8)))
                consumed += 9
            case 2:   // HID output: id u16, size u16, data
                guard available >= 5 else { return messages }
                let size = Int(buffer.bigEndian(at: consumed + 3, width: 2))
                guard available >= 5 + size else { return messages }
                messages.append(.other)
                consumed += 5 + size
            default:   // unknown framing: nothing after it can be trusted
                consumed = buffer.count
                return messages
            }
        }
        return messages
    }
}

final class TCPConnection: @unchecked Sendable {
    private var descriptor: Int32
    private let lock = NSLock()

    private init(descriptor: Int32) {
        self.descriptor = descriptor
    }

    /// `receiveBuffer` asks for a larger kernel buffer, for a connection that carries a picture of megabytes per frame.
    static func connect(port: UInt16, receiveBuffer: Int32? = nil) -> TCPConnection? {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return nil }
        var one: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(descriptor, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        if var receiveBuffer {
            setsockopt(descriptor, SOL_SOCKET, SO_RCVBUF, &receiveBuffer, socklen_t(MemoryLayout<Int32>.size))
        }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr = in_addr(s_addr: UInt32(0x7f000001).bigEndian)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard result == 0 else {
            Darwin.close(descriptor)
            return nil
        }
        return TCPConnection(descriptor: descriptor)
    }

    /// Blocks for up to `max` bytes; empty at end of stream.
    func read(max: Int) -> Data {
        var buffer = [UInt8](repeating: 0, count: max)
        let count = Darwin.read(descriptor, &buffer, max)
        return count > 0 ? Data(buffer.prefix(count)) : Data()
    }

    /// Blocks until some bytes arrive and puts them in `buffer`; 0 at end of stream or once closed.
    func read(into buffer: UnsafeMutableRawBufferPointer) -> Int {
        let count = Darwin.read(descriptor, buffer.baseAddress, buffer.count)
        return max(count, 0)
    }

    func write(_ data: Data) {
        lock.withLock {
            guard descriptor >= 0 else { return }
            data.withUnsafeBytes { raw in
                var sent = 0
                while sent < raw.count {
                    let count = Darwin.write(descriptor, raw.baseAddress! + sent, raw.count - sent)
                    if count <= 0 { return }
                    sent += count
                }
            }
        }
    }

    func close() {
        lock.withLock {
            guard descriptor >= 0 else { return }
            shutdown(descriptor, SHUT_RDWR)
            Darwin.close(descriptor)
            descriptor = -1
        }
    }

    static func freePort() -> UInt16? {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return nil }
        defer { Darwin.close(descriptor) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr = in_addr(s_addr: UInt32(0x7f000001).bigEndian)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else { return nil }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) }
        }
        return named == 0 ? UInt16(bigEndian: address.sin_port) : nil
    }
}

/// How often a dropped stream is started again: a few times in a minute, each after a longer wait, so a device
/// that really is gone is reported instead of retried for ever.
struct ReconnectPolicy {
    let window: Duration
    let maxAttempts: Int
    private var failures: [ContinuousClock.Instant] = []

    init(window: Duration = .seconds(60), maxAttempts: Int = 5) {
        self.window = window
        self.maxAttempts = maxAttempts
    }

    /// The wait before the next try, or nil when it is time to give up.
    mutating func delayAfterFailure(at now: ContinuousClock.Instant = .now) -> Duration? {
        failures.append(now)
        failures.removeAll { now - $0 > window }
        guard failures.count <= maxAttempts else { return nil }
        return .milliseconds(min(250 << (failures.count - 1), 3000))
    }
}

/// Low-latency mirror and input for an Android device through scrcpy's server, without scrcpy's own window.
/// A stream that drops (the adb server restarted, the emulator hiccuped) is started again by itself.
public final class ScrcpySession: @unchecked Sendable {
    private let runner: any ShellRunner
    private let streamer: any ByteStreaming
    private let sdk: AndroidSDK
    private let serial: String
    private let install: ScrcpyInstall
    private let maxSize: Int
    private let bitRate: Int
    private let maxFps: Int
    private let carriesVideo: Bool
    private let lock = NSLock()
    private var setupTask: Task<Void, Never>?
    private var serverTask: Task<Void, Never>?
    private var video: TCPConnection?
    private var control: TCPConnection?
    private var forwardedPort: UInt16?
    private var frameWidth = 0
    private var frameHeight = 0
    private var stopped = false

    private enum Ending {
        case stopped
        case failed(String, producedPicture: Bool)
    }

    private static let remoteServer = "/data/local/tmp/deckhand-scrcpy-server.jar"

    /// `video: false` makes it a channel for touch, keys and the clipboard only, for a picture that comes from elsewhere.
    public init(streamer: any ByteStreaming = ProcessByteStreamer(), runner: any ShellRunner = ProcessShellRunner(),
                sdk: AndroidSDK, serial: String, install: ScrcpyInstall, maxSize: Int = 1600, bitRate: Int = 12_000_000,
                maxFps: Int = 60, video: Bool = true) {
        self.carriesVideo = video
        self.streamer = streamer
        self.runner = runner
        self.sdk = sdk
        self.serial = serial
        self.install = install
        self.maxSize = maxSize
        self.bitRate = bitRate
        self.maxFps = maxFps
    }

    /// `onEnd` gets a message when the session could not start or kept dying; nil after a clean `stop()`.
    public func start(onFrame: @escaping @Sendable (VideoFrame) -> Void,
                      onEnd: @escaping @Sendable (String?) -> Void,
                      onClipboard: (@Sendable (String) -> Void)? = nil) {
        lock.withLock {
            stopped = false
            setupTask = Task { [self] in await supervise(onFrame: onFrame, onEnd: onEnd, onClipboard: onClipboard) }
        }
    }

    /// Starts the control channel alone. The picture is not read; `updateScreenSize` says how big it is.
    public func startControl(onEnd: @escaping @Sendable (String?) -> Void,
                             onClipboard: (@Sendable (String) -> Void)? = nil) {
        start(onFrame: { _ in }, onEnd: onEnd, onClipboard: onClipboard)
    }

    /// The size touches are measured in when scrcpy carries no video: the screen's own pixels, in the orientation shown. A
    /// smaller size lands the touch short of where it was aimed.
    public func updateScreenSize(width: Int, height: Int) {
        lock.withLock {
            frameWidth = width
            frameHeight = height
        }
    }

    public func stop() {
        let task = lock.withLock {
            stopped = true
            return setupTask
        }
        task?.cancel()
        releaseConnection()
    }

    /// Runs the stream, and runs it again after it drops. Before the first picture there is one retry only: a
    /// device that cannot stream at all is for the caller to deal with (it falls back to another engine).
    private func supervise(onFrame: @escaping @Sendable (VideoFrame) -> Void,
                           onEnd: @escaping @Sendable (String?) -> Void,
                           onClipboard: (@Sendable (String) -> Void)?) async {
        var policy = ReconnectPolicy()
        var everProduced = false
        var initialFailures = 0
        while !Task.isCancelled {
            let ending = await runOnce(onFrame: onFrame, onClipboard: onClipboard)
            releaseConnection()
            guard case .failed(let message, let produced) = ending, !isStopped else { return }
            everProduced = everProduced || produced
            let delay: Duration?
            if everProduced {
                delay = policy.delayAfterFailure()
            } else {
                initialFailures += 1
                delay = initialFailures < 2 ? .milliseconds(300) : nil
            }
            guard let delay else {
                onEnd(message)
                return
            }
            try? await Task.sleep(for: delay)
        }
    }

    private var isStopped: Bool { lock.withLock { stopped } }

    private func runOnce(onFrame: @escaping @Sendable (VideoFrame) -> Void,
                         onClipboard: (@Sendable (String) -> Void)?) async -> Ending {
        do {
            try await launchServer()
        } catch {
            return isStopped || Task.isCancelled ? .stopped : .failed(ErrorMessage.friendly(error), producedPicture: false)
        }
        return await withCheckedContinuation { continuation in
            let thread = Thread { [self] in
                continuation.resume(returning: carriesVideo ? readLoop(onFrame: onFrame, onClipboard: onClipboard)
                                                            : controlLoop(onClipboard: onClipboard))
            }
            thread.name = "deckhand.scrcpy.video"
            thread.start()
        }
    }

    /// Closes what one stream used: its sockets, the server on the device, the port forward.
    private func releaseConnection() {
        let (port, server, sockets): (UInt16?, Task<Void, Never>?, [TCPConnection?]) = lock.withLock {
            defer {
                forwardedPort = nil
                serverTask = nil
                video = nil
                control = nil
            }
            return (forwardedPort, serverTask, [video, control])
        }
        server?.cancel()
        sockets.forEach { $0?.close() }
        if let port {
            Task { _ = try? await runner.run(sdk.adbPath, ["-s", serial, "forward", "--remove", "tcp:\(port)"]) }
        }
    }

    // MARK: Input

    /// Whether the control channel is connected, so a touch is taken.
    public var isControlling: Bool { lock.withLock { control != nil && !stopped } }

    /// Waits for the control channel to connect (the server has to be pushed and started on the device first).
    public func waitForControl(timeout: Duration) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if isControlling { return true }
            if lock.withLock({ stopped }) { return false }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return isControlling
    }

    /// `finger` 0 is the one finger of an ordinary touch; 1 is a second one, for a gesture of two.
    public func touch(_ action: TouchAction, x: Double, y: Double, finger: Int = 0) {
        let (control, width, height) = lock.withLock { (self.control, self.frameWidth, self.frameHeight) }
        guard let control, width > 0, height > 0 else { return }
        let message = ScrcpyControl.touch(
            ScrcpyControl.TouchAction(rawValue: action.rawValue) ?? .move,
            x: min(max(Int(x * Double(width)), 0), width - 1), y: min(max(Int(y * Double(height)), 0), height - 1),
            width: width, height: height, finger: finger)
        control.write(message)
    }

    public enum TouchAction: UInt8, Sendable { case down = 0, up = 1, move = 2 }

    public func press(_ key: AndroidInput.Key) {
        press(keyCode: key.rawValue)
    }

    /// An Android keycode (`KEYCODE_*`), optionally with meta state such as Ctrl (0x1000).
    public func press(keyCode: Int, meta: Int = 0) {
        guard let control = lock.withLock({ control }) else { return }
        for message in ScrcpyControl.keyPress(code: keyCode, meta: meta) { control.write(message) }
    }

    public func type(_ text: String) {
        guard !text.isEmpty, let control = lock.withLock({ control }) else { return }
        var remaining = Substring(text)
        while !remaining.isEmpty {
            let chunk = remaining.prefix(ScrcpyControl.maxTextLength)
            control.write(ScrcpyControl.text(String(chunk)))
            remaining = remaining.dropFirst(chunk.count)
        }
    }

    public func setClipboard(_ text: String, paste: Bool = false) {
        lock.withLock { control }?.write(ScrcpyControl.setClipboard(text, paste: paste))
    }

    // MARK: Setup

    private func launchServer() async throws {
        guard let port = TCPConnection.freePort() else {
            throw ShellError(command: "scrcpy", exitCode: 1, stderr: "No free local port")
        }
        let scid = String(UInt32.random(in: 1...0x7fff_ffff), radix: 16)
        let (runner, adb, serial, serverPath) = (self.runner, sdk.adbPath, self.serial, install.serverPath)
        _ = try await withDeadline(.seconds(20), "adb push") {
            try await runner.run(adb, ["-s", serial, "push", serverPath, Self.remoteServer])
        }
        _ = try await withDeadline(.seconds(10), "adb forward") {
            try await runner.run(adb, ["-s", serial, "forward", "tcp:\(port)", "localabstract:scrcpy_\(scid)"])
        }
        let videoOptions = carriesVideo ? "max_size=\(maxSize) video_bit_rate=\(bitRate) max_fps=\(maxFps)" : "video=false"
        let command = "CLASSPATH=\(Self.remoteServer) app_process / com.genymobile.scrcpy.Server \(install.version) "
            + "scid=\(scid) log_level=warn audio=false control=true \(videoOptions) "
            + "tunnel_forward=true cleanup=false clipboard_autosync=true"
        let stream = streamer.stream(sdk.adbPath, ["-s", serial, "shell", command])
        lock.withLock {
            forwardedPort = port
            serverTask = Task { do { for try await _ in stream {} } catch {} }
        }
    }

    private func connectSockets(port: UInt16) -> (TCPConnection, TCPConnection)? {
        // the forward accepts connections before the server listens; only a dummy byte proves it is ready
        for _ in 0..<200 {
            if lock.withLock({ stopped }) { return nil }
            if let video = TCPConnection.connect(port: port) {
                if video.read(max: 1).count == 1, let control = TCPConnection.connect(port: port) {
                    return (video, control)
                }
                video.close()
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return nil
    }

    /// Blocks until the control socket ends: with no video, it is the only socket, and it carries the dummy byte.
    private func controlLoop(onClipboard: (@Sendable (String) -> Void)?) -> Ending {
        guard let port = lock.withLock({ forwardedPort }), let control = connectControlOnly(port: port) else {
            return isStopped ? .stopped : .failed("scrcpy did not start on the device", producedPicture: false)
        }
        lock.withLock { self.control = control }
        var parser = ScrcpyDeviceMessageParser()
        while true {
            let chunk = control.read(max: 64 * 1024)
            if chunk.isEmpty { break }
            for case .clipboard(let text) in parser.push(chunk) { onClipboard?(text) }
        }
        // it did work, so a drop is retried like one of a stream that had a picture
        return isStopped ? .stopped : .failed("The device stopped taking input", producedPicture: true)
    }

    private func connectControlOnly(port: UInt16) -> TCPConnection? {
        for _ in 0..<200 {
            if isStopped { return nil }
            if let control = TCPConnection.connect(port: port) {
                if control.read(max: 1).count == 1 { return control }
                control.close()
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return nil
    }

    /// Blocks until the video socket ends, handing every frame to `onFrame`.
    private func readLoop(onFrame: @escaping @Sendable (VideoFrame) -> Void,
                          onClipboard: (@Sendable (String) -> Void)?) -> Ending {
        guard let port = lock.withLock({ forwardedPort }), let (video, control) = connectSockets(port: port) else {
            return isStopped ? .stopped : .failed("scrcpy did not start on the device", producedPicture: false)
        }
        lock.withLock {
            self.video = video
            self.control = control
        }
        let deviceMessages = Thread {
            var parser = ScrcpyDeviceMessageParser()
            while true {
                let chunk = control.read(max: 64 * 1024)
                if chunk.isEmpty { return }
                for case .clipboard(let text) in parser.push(chunk) { onClipboard?(text) }
            }
        }
        deviceMessages.name = "deckhand.scrcpy.device"
        deviceMessages.start()

        var parser = ScrcpyStreamParser()
        var builder = H264FrameBuilder()
        var produced = false
        do {
            while true {
                let chunk = video.read(max: 256 * 1024)
                if chunk.isEmpty { break }
                for packet in try parser.push(chunk) {
                    var split = AnnexBParser()
                    // a packet is complete, so its last unit needs no following start code
                    let units = split.push(packet) + (split.flush().map { [$0] } ?? [])
                    for unit in units {
                        guard let frame = builder.push(unit) else { continue }
                        produced = true
                        lock.withLock {
                            frameWidth = frame.width
                            frameHeight = frame.height
                        }
                        onFrame(frame)
                    }
                }
            }
        } catch {
            return isStopped ? .stopped : .failed("Unsupported scrcpy stream: \(error)", producedPicture: produced)
        }
        if isStopped { return .stopped }
        return .failed(produced ? "The device stopped streaming its screen" : "scrcpy did not deliver any picture",
                       producedPicture: produced)
    }
}
