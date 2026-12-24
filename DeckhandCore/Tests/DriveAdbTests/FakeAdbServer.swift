import Darwin
import Foundation

/// An adb server for tests: it listens on an ephemeral port of 127.0.0.1 and speaks what the client needs of the real one
/// (the host queries, `host:transport:`, `sync:` in versions 1 and 2, `exec:` and `shell,v2`), with a folder of the Mac standing
/// in for the device: a path on the "device" is the same path on the Mac, `sync` frames are answered from it, and commands run
/// in `/bin/sh`, so shell quoting meets a real shell. Knobs make it misbehave the way the real one does: stall, hang up
/// half-way, restart, lose the device.
///
/// `@unchecked Sendable`: the knobs and counters are guarded by `lock`; connection threads own their sockets.
final class FakeAdbServer: @unchecked Sendable {
    let serial: String
    /// The folder that stands for the device's storage.
    let storage: URL

    private let lock = NSLock()
    private var listener: Int32 = -1
    private var acceptFinished: DispatchSemaphore?
    private var connections: Set<Int32> = []
    private var running = false
    /// Counts the stops: a thread that plays dead (see `stall`) goes on when it changes.
    private var epoch = 0
    private var _port: UInt16 = 0
    private var _features: Set<String> = ["stat_v2", "ls_v2", "sendrecv_v2", "shell_v2", "cmd", "fixed_push_mkdir"]
    private var _serials: Set<String>
    private var _stallOps: Set<String> = []
    private var _hangUpAfterBytes: Int?
    private var _acceptedConnections = 0
    private var _syncOps: [String: Int] = [:]
    private var _commands: [String] = []
    private var _transportRequests = 0
    private var _stallCommands = false
    private var _dribble = false
    private var _stallUploadAfter: Int?
    private var _openSync = 0
    private var _peakSync = 0

    init(serial: String = "FAKE0001") throws {
        self.serial = serial
        _serials = [serial]
        // resolve links so a path of the device is the one the Mac reports
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("dh-fake-adb-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        storage = URL(fileURLWithPath: base.path.withCString { String(cString: realpath($0, nil)) })
    }

    /// What a test calls when it is done (the tests' `Rig` does in its `deinit`): hangs up on everything, ends the accept thread and
    /// the threads that serve connections, and removes the folder of the device. Safe to call twice.
    func teardown() {
        stop()
        try? FileManager.default.removeItem(at: storage)
    }

    deinit { teardown() }

    // MARK: knobs and counters

    var port: UInt16 { lock.withLock { _port } }
    var features: Set<String> {
        get { lock.withLock { _features } }
        set { lock.withLock { _features = newValue } }
    }
    /// The serials the server knows; any other gets `device not found`.
    var serials: Set<String> {
        get { lock.withLock { _serials } }
        set { lock.withLock { _serials = newValue } }
    }
    /// Sync request ids (`LIST`, `RECV`, ...) the server accepts and then never answers.
    var stalledOps: Set<String> {
        get { lock.withLock { _stallOps } }
        set { lock.withLock { _stallOps = newValue } }
    }
    var stallsCommands: Bool {
        get { lock.withLock { _stallCommands } }
        set { lock.withLock { _stallCommands = newValue } }
    }
    /// Hang up after this many bytes of a `RECV` answer.
    var hangUpAfterBytes: Int? {
        get { lock.withLock { _hangUpAfterBytes } }
        set { lock.withLock { _hangUpAfterBytes = newValue } }
    }
    /// Answers in pieces of three bytes, so the client sees partial reads everywhere.
    var dribbles: Bool {
        get { lock.withLock { _dribble } }
        set { lock.withLock { _dribble = newValue } }
    }
    /// The most sync connections open at the same time.
    /// An upload stops being read, with its file half written, after this many bytes.
    var stallsUploadAfterBytes: Int? {
        get { lock.withLock { _stallUploadAfter } }
        set { lock.withLock { _stallUploadAfter = newValue } }
    }
    var peakSyncConnections: Int { lock.withLock { _peakSync } }
    var acceptedConnections: Int { lock.withLock { _acceptedConnections } }
    var transportRequests: Int { lock.withLock { _transportRequests } }
    func syncCount(_ id: String) -> Int { lock.withLock { _syncOps[id, default: 0] } }
    var commands: [String] { lock.withLock { _commands } }

    func resetCounters() {
        lock.withLock {
            _acceptedConnections = 0
            _syncOps = [:]
            _commands = []
            _transportRequests = 0
        }
    }

    // MARK: files of the device

    func path(_ relative: String) -> String { storage.path + "/" + relative }

    func write(_ relative: String, _ data: Data, modified: Date? = nil) throws {
        let url = URL(fileURLWithPath: path(relative))
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
        if let modified { try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path) }
    }

    func read(_ relative: String) -> Data? { try? Data(contentsOf: URL(fileURLWithPath: path(relative))) }

    // MARK: lifecycle

    /// Starts listening; `port` 0 takes a free one, a number takes that one again (for a restart).
    func start(port requested: UInt16 = 0) throws {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw POSIXError(.EIO) }
        var on: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = requested.bigEndian
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        // a restart on the same port can meet a connection of another test that was given that number as its own (ephemeral) port
        var bound: Int32 = -1
        for attempt in 0..<20 {
            bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
            if bound == 0 || requested == 0 || errno != EADDRINUSE { break }
            Thread.sleep(forTimeInterval: 0.05 * Double(attempt + 1) / 4)
        }
        guard bound == 0, listen(descriptor, 64) == 0 else {
            Darwin.close(descriptor)
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var actual = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &actual) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) } }
        _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)
        let finished = DispatchSemaphore(value: 0)
        lock.withLock {
            listener = descriptor
            running = true
            _port = UInt16(bigEndian: actual.sin_port)
            acceptFinished = finished
        }
        // the thread holds the server only while it looks at the listener: a test that forgets `teardown` still lets it go
        Thread.detachNewThread { [weak self] in
            while let server = self, server.lock.withLock({ server.running && server.listener == descriptor }) {
                server.acceptOnce(descriptor)
            }
            Darwin.close(descriptor)
            finished.signal()
        }
    }

    /// Stops listening and hangs up on every connection: what a restart of the adb server looks like from outside. Returns once
    /// the port is free again. (The accept thread closes the listener itself: closing it from here while the thread sits in
    /// `accept` could let a new socket take the same number, and the old thread would answer its connections.)
    func stop() {
        let finished = lock.withLock { () -> DispatchSemaphore? in
            running = false
            epoch += 1
            for descriptor in connections { shutdown(descriptor, SHUT_RDWR) }   // under the lock: their threads close them
            defer { acceptFinished = nil }
            return acceptFinished
        }
        finished?.wait()
    }

    /// Hangs up on every open connection but keeps listening.
    func dropConnections() {
        lock.withLock { for descriptor in connections { shutdown(descriptor, SHUT_RDWR) } }
    }

    /// Waits up to 50 ms for a connection and, when there is one, hands it to a thread of its own.
    private func acceptOnce(_ listening: Int32) {
        var wait = pollfd(fd: listening, events: Int16(POLLIN), revents: 0)
        if poll(&wait, 1, 50) <= 0 { return }
        let client = accept(listening, nil, nil)
        if client < 0 { return }
        _ = fcntl(client, F_SETFL, fcntl(client, F_GETFL) & ~O_NONBLOCK)
        var on: Int32 = 1
        setsockopt(client, Int32(IPPROTO_TCP), TCP_NODELAY, &on, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        let keep = lock.withLock { () -> Bool in
            guard running else { return false }
            connections.insert(client)
            _acceptedConnections += 1
            return true
        }
        if !keep { Darwin.close(client); return }
        Thread.detachNewThread { [weak self] in
            if let server = self { server.serve(client) }
            // the connection is closed under the lock, as `stop` shuts it down under it
            if let server = self {
                server.lock.withLock {
                    server.connections.remove(client)
                    Darwin.close(client)
                }
            } else {
                Darwin.close(client)
            }
        }
    }

    /// A server that never answers: the thread waits until the server is stopped (or half a minute is up), then hangs up.
    private func stall() throws {
        let start = lock.withLock { epoch }
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline, lock.withLock({ epoch == start }) { Thread.sleep(forTimeInterval: 0.05) }
        throw Gone()
    }

    // MARK: smart socket

    private struct Gone: Error {}

    private func readExact(_ client: Int32, _ count: Int) throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: count)
        var done = 0
        while done < count {
            let got = bytes.withUnsafeMutableBytes { Darwin.read(client, $0.baseAddress! + done, count - done) }
            if got <= 0 { throw Gone() }
            done += got
        }
        return bytes
    }

    private func send(_ client: Int32, _ bytes: [UInt8]) throws {
        var done = 0
        let piece = dribbles ? 3 : Int.max
        while done < bytes.count {
            let wrote = bytes.withUnsafeBytes { Darwin.write(client, $0.baseAddress! + done, min(piece, bytes.count - done)) }
            if wrote <= 0 { throw Gone() }
            done += wrote
        }
    }

    private func text(_ text: String) -> [UInt8] { Array(text.utf8) }

    private func block(_ message: String) -> [UInt8] { text(String(format: "%04x", message.utf8.count) + message) }

    private func serve(_ client: Int32) {
        do {
            var transport = false
            while true {
                let head = try readExact(client, 4)
                guard let length = Int(String(decoding: head, as: UTF8.self), radix: 16) else { return }
                let request = String(decoding: try readExact(client, length), as: UTF8.self)
                if request.hasPrefix("host:transport:") {
                    lock.withLock { _transportRequests += 1 }
                    let wanted = String(request.dropFirst("host:transport:".count))
                    if !serials.contains(wanted) { try send(client, text("FAIL") + block("device '\(wanted)' not found")); return }
                    try send(client, text("OKAY"))
                    transport = true
                } else if request == "host:features" {
                    try send(client, text("OKAY") + block(features.sorted().joined(separator: ",")))
                    return
                } else if request.hasPrefix("host-serial:") {
                    let parts = request.split(separator: ":", maxSplits: 2).map(String.init)
                    guard parts.count == 3, serials.contains(parts[1]) else {
                        try send(client, text("FAIL") + block("device '\(request.split(separator: ":").dropFirst().first ?? "")' not found"))
                        return
                    }
                    if parts[2] == "features" { try send(client, text("OKAY") + block(features.sorted().joined(separator: ","))) }
                    else if parts[2] == "get-state" { try send(client, text("OKAY") + block("device")) }
                    else { try send(client, text("FAIL") + block("unknown host service")) }
                    return
                } else if transport, request == "sync:" {
                    try send(client, text("OKAY"))
                    try syncLoop(client)
                    return
                } else if transport, request.hasPrefix("exec:") {
                    try send(client, text("OKAY"))
                    try runCommand(client, String(request.dropFirst(5)), framed: false)
                    return
                } else if transport, request.hasPrefix("shell,v2,raw:") {
                    guard features.contains("shell_v2") else { try send(client, text("FAIL") + block("unknown service")); return }
                    try send(client, text("OKAY"))
                    try runCommand(client, String(request.dropFirst("shell,v2,raw:".count)), framed: true)
                    return
                } else {
                    try send(client, text("FAIL") + block("unknown host service"))
                    return
                }
            }
        } catch {
            return
        }
    }

    // MARK: commands

    private func runCommand(_ client: Int32, _ command: String, framed: Bool) throws {
        lock.withLock { _commands.append(command) }
        if stallsCommands { try stall() }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = framed ? err : out
        process.standardInput = FileHandle.nullDevice
        try process.run()
        // read the error pipe on its own thread so neither pipe fills up
        let errorBox = Box()
        let reader = Thread { errorBox.data = framed ? err.fileHandleForReading.readDataToEndOfFile() : Data(); errorBox.done.signal() }
        reader.start()
        let output = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        errorBox.done.wait()
        if framed {
            func packet(_ id: UInt8, _ data: Data) -> [UInt8] {
                var bytes: [UInt8] = [id]
                for shift in stride(from: 0, to: 32, by: 8) { bytes.append(UInt8((UInt32(data.count) >> UInt32(shift)) & 0xff)) }
                return bytes + [UInt8](data)
            }
            var all: [UInt8] = []
            if !output.isEmpty { all += packet(1, output) }
            if !errorBox.data.isEmpty { all += packet(2, errorBox.data) }
            all += packet(3, Data([UInt8(truncatingIfNeeded: process.terminationStatus)]))
            try send(client, all)
        } else {
            try send(client, [UInt8](output))
        }
    }

    private final class Box: @unchecked Sendable {
        var data = Data()
        let done = DispatchSemaphore(value: 0)
    }

    // MARK: sync

    private func le32(_ value: UInt32) -> [UInt8] { (0..<4).map { UInt8((value >> UInt32($0 * 8)) & 0xff) } }
    private func le64(_ value: UInt64) -> [UInt8] { (0..<8).map { UInt8((value >> UInt64($0 * 8)) & 0xff) } }
    private func u32(_ bytes: [UInt8], _ at: Int = 0) -> UInt32 { (0..<4).reduce(0) { $0 | UInt32(bytes[at + $1]) << UInt32($1 * 8) } }

    private func syncLoop(_ client: Int32) throws {
        lock.withLock { _openSync += 1; _peakSync = max(_peakSync, _openSync) }
        defer { lock.withLock { _openSync -= 1 } }
        while true {
            let head = try readExact(client, 8)
            let id = String(decoding: head[0..<4], as: UTF8.self)
            if id == "QUIT" { return }
            let length = Int(u32(head, 4))
            let argument = String(decoding: try readExact(client, length), as: UTF8.self)
            lock.withLock { _syncOps[id, default: 0] += 1 }
            if stalledOps.contains(id) { try stall() }
            switch id {
            case "STAT": try send(client, text("STAT") + statV1(argument))
            case "STA2", "LST2": try send(client, text(id) + statV2(argument))
            case "LIST": try listV1(client, argument)
            case "LIS2": try listV2(client, argument)
            case "RECV": try receive(client, argument)
            case "SEND": try sendFile(client, argument)
            default: try send(client, text("FAIL") + le32(UInt32("unknown".utf8.count)) + text("unknown")); return
            }
        }
    }

    private func lstat(_ path: String) -> stat? {
        var info = stat()
        return Darwin.lstat(path, &info) == 0 ? info : nil
    }

    private func statV1(_ path: String) -> [UInt8] {
        guard let info = lstat(path) else { return le32(0) + le32(0) + le32(0) }
        return le32(UInt32(info.st_mode)) + le32(UInt32(truncatingIfNeeded: info.st_size)) + le32(UInt32(truncatingIfNeeded: info.st_mtimespec.tv_sec))
    }

    private func v2Body(error: UInt32, _ info: stat?) -> [UInt8] {
        guard let info else { return le32(error) + [UInt8](repeating: 0, count: 64) }
        return le32(error) + le64(UInt64(info.st_dev)) + le64(info.st_ino) + le32(UInt32(info.st_mode)) + le32(UInt32(info.st_nlink))
            + le32(info.st_uid) + le32(info.st_gid) + le64(UInt64(info.st_size)) + le64(UInt64(bitPattern: Int64(info.st_atimespec.tv_sec)))
            + le64(UInt64(bitPattern: Int64(info.st_mtimespec.tv_sec))) + le64(UInt64(bitPattern: Int64(info.st_ctimespec.tv_sec)))
    }

    private func statV2(_ path: String) -> [UInt8] {
        var info = stat()
        guard Darwin.lstat(path, &info) == 0 else { return v2Body(error: UInt32(errno), nil) }
        return v2Body(error: 0, info)
    }

    private func names(_ path: String) -> [String]? {
        guard let directory = opendir(path) else { return nil }
        defer { closedir(directory) }
        var result: [String] = []
        while let entry = readdir(directory) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) { $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) } }
            result.append(name)
        }
        return result
    }

    private func listV1(_ client: Int32, _ path: String) throws {
        var out: [UInt8] = []
        for name in names(path) ?? [] {
            let info = statV1(path + "/" + name)
            out += text("DENT") + info.prefix(12) + le32(UInt32(name.utf8.count)) + text(name)
        }
        out += text("DONE") + [UInt8](repeating: 0, count: 16)
        try send(client, out)
    }

    private func listV2(_ client: Int32, _ path: String) throws {
        var out: [UInt8] = []
        for name in names(path) ?? [] {
            out += text("DNT2") + (lstat(path + "/" + name).map { v2Body(error: 0, $0) } ?? v2Body(error: 2, nil)) + le32(UInt32(name.utf8.count)) + text(name)
        }
        out += text("DONE") + [UInt8](repeating: 0, count: 72)
        try send(client, out)
    }

    private func fail(_ client: Int32, _ errorNumber: Int32) throws {
        let message = String(cString: strerror(errorNumber))
        try send(client, text("FAIL") + le32(UInt32(message.utf8.count)) + text(message))
    }

    private func receive(_ client: Int32, _ path: String) throws {
        let descriptor = open(path, O_RDONLY)
        guard descriptor >= 0 else { try fail(client, errno); return }
        defer { Darwin.close(descriptor) }
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var sent = 0
        let limit = hangUpAfterBytes
        while true {
            let got = buffer.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress!, $0.count) }
            if got < 0 { try fail(client, errno); return }
            if got == 0 { break }
            try send(client, text("DATA") + le32(UInt32(got)) + buffer[0..<got])
            sent += got
            if let limit, sent >= limit { throw Gone() }
        }
        try send(client, text("DONE") + le32(0))
    }

    private func sendFile(_ client: Int32, _ argument: String) throws {
        guard let comma = argument.lastIndex(of: ",") else { try fail(client, EINVAL); return }
        let path = String(argument[..<comma])
        let mode = mode_t(argument[argument.index(after: comma)...]) ?? 0o100644
        let descriptor = open(path, O_WRONLY | O_CREAT | O_TRUNC, mode & 0o7777)
        let openError = descriptor < 0 ? errno : 0
        if descriptor < 0 {
            // adbd answers at once and hangs up, whatever the client is still sending
            try fail(client, openError)
            throw Gone()
        }
        defer { Darwin.close(descriptor) }
        var received = 0
        while true {
            if let after = stallsUploadAfterBytes, received >= after { try stall() }
            let head = try readExact(client, 8)
            let id = String(decoding: head[0..<4], as: UTF8.self)
            if id == "DONE" {
                var times = [timeval(tv_sec: Int(u32(head, 4)), tv_usec: 0), timeval(tv_sec: Int(u32(head, 4)), tv_usec: 0)]
                futimes(descriptor, &times)
                fchmod(descriptor, mode & 0o7777)
                try send(client, text("OKAY") + le32(0))
                return
            }
            guard id == "DATA" else { throw Gone() }
            let payload = try readExact(client, Int(u32(head, 4)))
            _ = payload.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, payload.count) }
            received += payload.count
        }
    }
}
