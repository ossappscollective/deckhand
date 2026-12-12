import Darwin
import Foundation

struct LinkError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }

    static let notRunning = LinkError("Deckhand is not running on the Mac, or \"Share with this Mac\" is off in its Settings")
}

/// The way to Deckhand on the Mac. A simulator shares the Mac's filesystem and can reach its unix sockets, so there is no adb
/// here: Deckhand writes where its socket is and the token requests need to `Application Support/Deckhand/Sharing/ios.json`,
/// and this connects to that socket. The messages are those of the Android helper: a line of JSON (with the token) and the
/// bytes of a file or text after it, answered by a line of JSON, and for `read` the bytes of the file.
final class Link {
    private let descriptor: Int32
    private let token: String
    private let device: String
    private var buffer = [UInt8]()
    private var consumed = 0

    init() throws {
        let environment = ProcessInfo.processInfo.environment
        var home = environment["SIMULATOR_HOST_HOME"]
        if home == nil, let range = NSHomeDirectory().range(of: "/Library/Developer/CoreSimulator") {
            home = String(NSHomeDirectory()[..<range.lowerBound])
        }
        guard let home,
              let data = try? Data(contentsOf: URL(fileURLWithPath: home + "/Library/Application Support/Deckhand/Sharing/ios.json")),
              let config = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let path = config["socket"] as? String, let token = config["token"] as? String else { throw LinkError.notRunning }
        self.token = token
        device = environment["SIMULATOR_UDID"] ?? ""
        descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8CString)
        guard descriptor >= 0, bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { throw LinkError.notRunning }
        withUnsafeMutablePointer(to: &address.sun_path) {
            $0.withMemoryRebound(to: CChar.self, capacity: bytes.count) { pointer in
                for (index, byte) in bytes.enumerated() { pointer[index] = byte }
            }
        }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else {
            Darwin.close(descriptor)
            throw LinkError.notRunning
        }
        var one: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    }

    deinit { Darwin.close(descriptor) }

    /// Sends `header` and then what `body` writes, and gives the answer.
    @discardableResult
    func request(_ header: [String: Any], body: ((Link) throws -> Void)? = nil) throws -> [String: Any] {
        var header = header
        header["token"] = token
        header["device"] = device
        try write(try JSONSerialization.data(withJSONObject: header) + Data([0x0a]))
        try body?(self)
        guard let line = try readLine(), let reply = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else {
            throw LinkError.notRunning
        }
        guard reply["ok"] as? Bool == true else { throw LinkError(reply["error"] as? String ?? "Deckhand refused") }
        return reply
    }

    func write(_ data: Data) throws {
        try data.withUnsafeBytes { raw in
            var sent = 0
            while sent < raw.count {
                let count = Darwin.write(descriptor, raw.baseAddress! + sent, raw.count - sent)
                if count > 0 { sent += count } else if count < 0, errno == EINTR { continue } else { throw LinkError.notRunning }
            }
        }
    }

    private func fill() throws -> Bool {
        if consumed > 0, consumed == buffer.count {
            buffer.removeAll(keepingCapacity: true)
            consumed = 0
        }
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = Darwin.read(descriptor, &chunk, chunk.count)
            if count > 0 {
                buffer.append(contentsOf: chunk[0..<count])
                return true
            }
            if count == 0 { return false }
            if errno != EINTR { throw LinkError.notRunning }
        }
    }

    func readLine() throws -> String? {
        var from = consumed
        while true {
            if let end = buffer[from...].firstIndex(of: 0x0a) {
                let line = String(decoding: buffer[consumed..<end], as: UTF8.self)
                consumed = end + 1
                return line
            }
            from = buffer.count
            if !(try fill()) { return nil }
        }
    }

    /// Hands `count` bytes to `sink`, in pieces.
    func read(exactly count: Int, into sink: (Data) throws -> Void) throws {
        var left = count
        while left > 0 {
            if consumed == buffer.count, !(try fill()) { throw LinkError("The file ended too soon") }
            let take = min(left, buffer.count - consumed)
            try sink(Data(buffer[consumed..<consumed + take]))
            consumed += take
            left -= take
        }
    }

    // MARK: What the extensions ask

    func sendText(_ text: String) throws -> String {
        let bytes = Data(text.utf8)
        let reply = try request(["op": "text", "size": bytes.count]) { try $0.write(bytes) }
        return reply["message"] as? String ?? "Copied to the Mac's clipboard"
    }

    func sendFile(_ url: URL, named name: String) throws -> String {
        let size = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let reply = try request(["op": "file", "name": name, "size": size]) { link in
            var left = size
            while left > 0 {
                guard let chunk = try handle.read(upToCount: min(left, 256 * 1024)), !chunk.isEmpty else { throw LinkError("The file ended too soon") }
                try link.write(chunk)
                left -= chunk.count
            }
        }
        return reply["message"] as? String ?? "Saved on the Mac"
    }
}
