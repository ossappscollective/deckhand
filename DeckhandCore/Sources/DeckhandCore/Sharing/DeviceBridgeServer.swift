import Darwin
import Foundation

/// What a device shared to the Mac.
public enum ReceivedShare: Equatable, Sendable {
    case text(String)
    /// A file, saved at this place.
    case file(URL)
}

/// What the helper app on an Android device talks to: a unix socket for each device (`adb reverse` joins the device's
/// `localabstract:deckhand-bridge` to it), with a line of JSON for each request and each answer, and the bytes of a file or a text after
/// the line that announces them. The helper connects out, and every request has the device's token, which the helper keeps in
/// its private storage: another app on the device can reach the socket but cannot make a request.
///
/// Requests (`op`): `hello` (is anyone there), `text` (`size` bytes follow) and `file` (`name`, `size`, then the bytes) that the
/// device shares to the Mac, and `list`, `stat` and `read` (the answer says its `size`, then the bytes) of the shared folders.
public final class DeviceBridgeServer: @unchecked Sendable {
    public static let socketName = "deckhand-bridge"
    static let maxText = 8 * 1024 * 1024

    private struct Listener {
        let descriptor: Int32
        let path: String
        let token: String
        /// One socket for all the simulators: a request says which one it comes from.
        let namesDevice: Bool
    }

    private let saveDirectory: @Sendable () -> URL
    private let folders: @Sendable () -> [URL]
    private let copyText: @Sendable (String) -> Void
    /// Called, off the main thread, with what arrived and the id of the device it came from.
    public var onReceive: (@Sendable (ReceivedShare, String) -> Void)?

    private let lock = NSLock()
    private var listeners: [String: Listener] = [:]

    public init(saveDirectory: @escaping @Sendable () -> URL, folders: @escaping @Sendable () -> [URL],
                copyText: @escaping @Sendable (String) -> Void) {
        self.saveDirectory = saveDirectory
        self.folders = folders
        self.copyText = copyText
    }

    public func isListening(deviceId: String) -> Bool { lock.withLock { listeners[deviceId] != nil } }

    /// Listens on `path` for the helper of `deviceId`, which has to say `token`. With `namesDevice`, the requests say which device they
    /// come from (a simulator's id), as one socket serves all the simulators.
    public func listen(path: String, deviceId: String, token: String, namesDevice: Bool = false) throws {
        stopListening(deviceId: deviceId)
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
        let listener = Listener(descriptor: descriptor, path: path, token: token, namesDevice: namesDevice)
        lock.withLock { listeners[deviceId] = listener }
        let thread = Thread { [weak self] in self?.acceptLoop(listener, deviceId: deviceId) }
        thread.name = "deckhand.bridge.accept"
        thread.start()
    }

    public func stopListening(deviceId: String) {
        guard let listener = lock.withLock({ listeners.removeValue(forKey: deviceId) }) else { return }
        shutdown(listener.descriptor, SHUT_RDWR)
        Darwin.close(listener.descriptor)
        unlink(listener.path)
    }

    public func stop() {
        for id in lock.withLock({ Array(listeners.keys) }) { stopListening(deviceId: id) }
    }

    private func acceptLoop(_ listener: Listener, deviceId: String) {
        while lock.withLock({ listeners[deviceId]?.descriptor == listener.descriptor }) {
            let client = accept(listener.descriptor, nil, nil)
            if client < 0 {
                if errno == EINTR { continue }
                return
            }
            let channel = SocketChannel(descriptor: client)
            let thread = Thread { [weak self] in
                self?.serve(channel, token: listener.token, deviceId: deviceId, namesDevice: listener.namesDevice)
                channel.close()
            }
            thread.name = "deckhand.bridge.client"
            thread.start()
        }
    }

    // MARK: Requests

    private func serve(_ channel: SocketChannel, token: String, deviceId: String, namesDevice: Bool) {
        let reader = ByteReader(channel)
        while let line = try? reader.readLine() {
            guard let request = try? JSONDecoder().decode(JSONValue.self, from: line), request["token"]?.string == token else {
                try? Self.send(channel, ["ok": .bool(false), "error": .string("Deckhand did not recognise this device")])
                return
            }
            do {
                let source = namesDevice ? (request["device"]?.string.flatMap { $0.isEmpty ? nil : $0 } ?? deviceId) : deviceId
                try handle(request, reader: reader, channel: channel, deviceId: source)
            } catch let error as ChannelError {
                // the connection is gone or out of step: nothing more to say on it
                _ = error
                return
            } catch {
                guard (try? Self.send(channel, ["ok": .bool(false), "error": .string(error.localizedDescription)])) != nil else { return }
            }
        }
    }

    private func handle(_ request: JSONValue, reader: ByteReader, channel: SocketChannel, deviceId: String) throws {
        switch request["op"]?.string {
        case "hello":
            try Self.send(channel, ["ok": .bool(true)])
        case "text":
            let size = request["size"]?.int ?? 0
            guard size >= 0, size <= Self.maxText else { throw BridgeError("That text is too long to copy") }
            let data = try reader.read(exactly: size)
            guard data.count == size else { throw ChannelError("short text") }
            let text = String(decoding: data, as: UTF8.self)
            copyText(text)
            onReceive?(.text(text), deviceId)
            try Self.send(channel, ["ok": .bool(true), "message": .string("Copied to the Mac's clipboard")])
        case "file":
            let url = try saveFile(request, reader: reader)
            onReceive?(.file(url), deviceId)
            try Self.send(channel, ["ok": .bool(true), "message": .string("Saved to \(url.deletingLastPathComponent().lastPathComponent)/\(url.lastPathComponent) on the Mac")])
        case "list":
            let entries = try SharedFolders(folders: folders()).list(request["path"]?.string ?? "/")
            try Self.send(channel, ["ok": .bool(true), "entries": .array(entries.map(\.json))])
        case "stat":
            let entry = try SharedFolders(folders: folders()).stat(request["path"]?.string ?? "/")
            try Self.send(channel, ["ok": .bool(true), "entry": entry.json])
        case "read":
            try readFile(request, channel: channel)
        default:
            throw BridgeError("Unknown request")
        }
    }

    private func saveFile(_ request: JSONValue, reader: ByteReader) throws -> URL {
        guard let size = request["size"]?.int, size >= 0 else { throw BridgeError("No size for the file") }
        let directory = saveDirectory()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // written under another name, so a file that is half there never looks finished
        let partial = directory.appendingPathComponent(".deckhand-\(UUID().uuidString).part")
        guard FileManager.default.createFile(atPath: partial.path, contents: nil) else { throw BridgeError("Could not write to \(directory.path)") }
        do {
            let handle = try FileHandle(forWritingTo: partial)
            defer { try? handle.close() }
            var remaining = size
            while remaining > 0 {
                let chunk = try reader.readSome(max: min(remaining, 256 * 1024))
                if chunk.isEmpty { throw ChannelError("short file") }
                try handle.write(contentsOf: chunk)
                remaining -= chunk.count
            }
        } catch {
            try? FileManager.default.removeItem(at: partial)
            throw error
        }
        let target = Self.uniqueURL(in: directory, named: Self.safeName(request["name"]?.string ?? ""))
        do {
            try FileManager.default.moveItem(at: partial, to: target)
        } catch {
            try? FileManager.default.removeItem(at: partial)
            throw error
        }
        return target
    }

    private func readFile(_ request: JSONValue, channel: SocketChannel) throws {
        let url = try SharedFolders(folders: folders()).file(request["path"]?.string ?? "")
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let size = Int((try? handle.seekToEnd()) ?? 0)
        try handle.seek(toOffset: 0)
        try Self.send(channel, ["ok": .bool(true), "size": .int(size)])
        var remaining = size
        while remaining > 0 {
            guard let chunk = try handle.read(upToCount: min(remaining, 256 * 1024)), !chunk.isEmpty else {
                // the file got shorter while it was being read: the device sees the connection end
                throw ChannelError("file changed")
            }
            try channel.write(chunk)
            remaining -= chunk.count
        }
    }

    private struct BridgeError: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    private static func send(_ channel: SocketChannel, _ fields: [String: JSONValue]) throws {
        var line = try JSONEncoder.sorted.encode(JSONValue.object(fields))
        line.append(0x0a)
        try channel.write(line)
    }

    // MARK: Names

    /// A name a device gave a file, as a name for a file of this folder: no folders, nothing hidden, never empty.
    static func safeName(_ name: String) -> String {
        let last = name.split(whereSeparator: { $0 == "/" || $0 == "\\" || $0 == ":" }).last.map(String.init) ?? ""
        let cleaned = String(last.drop(while: { $0 == "." })).filter { !$0.isNewline && $0 != "\0" }
        return cleaned.isEmpty ? "Shared file" : String(cleaned.prefix(200))
    }

    /// `name`, or `name 2`, `name 3`… (before the extension, as Finder does) when that is taken.
    static func uniqueURL(in directory: URL, named name: String) -> URL {
        let manager = FileManager.default
        var url = directory.appendingPathComponent(name)
        guard manager.fileExists(atPath: url.path) else { return url }
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var number = 2
        repeat {
            url = directory.appendingPathComponent(ext.isEmpty ? "\(base) \(number)" : "\(base) \(number).\(ext)")
            number += 1
        } while manager.fileExists(atPath: url.path)
        return url
    }
}
