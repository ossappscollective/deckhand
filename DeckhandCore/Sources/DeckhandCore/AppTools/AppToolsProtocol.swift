import Foundation

/// A tool an app offers: a function inside it that an agent can call.
public struct AppToolInfo: Equatable, Sendable {
    public var name: String
    public var description: String?

    public init(name: String, description: String? = nil) {
        self.name = name
        self.description = description
    }

    var json: JSONValue {
        var entry: [String: JSONValue] = ["name": .string(name)]
        if let description { entry["description"] = .string(description) }
        return .object(entry)
    }

    static func list(_ value: JSONValue?) -> [AppToolInfo]? {
        guard let items = value?.array else { return nil }
        var tools: [AppToolInfo] = []
        for item in items {
            guard let name = item["name"]?.string, !name.isEmpty else { return nil }
            tools.append(AppToolInfo(name: name, description: item["description"]?.string))
        }
        return tools
    }
}

/// The first message of an app: who it is and what it offers.
public struct AppToolsHello: Equatable, Sendable {
    public var token: String?
    /// Random, new on every start of the app's bridge.
    public var deviceId: String
    public var installId: String?
    public var name: String
    /// `ios`, `android`, `web`…
    public var platform: String
    /// Any text: `rn`, `ios`, `flutter`…
    public var runtime: String?
    /// Ours, not part of the protocol: the framework of the app (`nativescript`), for a client whose `runtime` has to be one that
    /// the agent-bridge daemon knows (`ios`, `android`…). It is what the app is called when it is set.
    public var framework: String?
    public var origin: String?
    /// Ours, not part of the protocol: the id of the iOS simulator the app runs on (`SIMULATOR_UDID`), which says the device.
    public var udid: String?
    public var tools: [AppToolInfo]

    public init(token: String? = nil, deviceId: String, installId: String? = nil, name: String, platform: String,
                runtime: String? = nil, framework: String? = nil, origin: String? = nil, udid: String? = nil,
                tools: [AppToolInfo] = []) {
        self.token = token
        self.deviceId = deviceId
        self.installId = installId
        self.name = name
        self.platform = platform
        self.runtime = runtime
        self.framework = framework
        self.origin = origin
        self.udid = udid
        self.tools = tools
    }

    /// What the app runs on, as it is shown: its framework, or its runtime.
    public var runtimeLabel: String? { framework ?? runtime }

    /// How the same app is found again after a reload or a restart.
    public var pin: String { "\(name)|\(platform)|\(runtimeLabel ?? "")" }
}

/// The answer to one call.
public struct AppToolsResult: Equatable, Sendable {
    public var id: String
    public var from: String?
    public var ok: Bool
    public var value: JSONValue?
    public var error: String?
    /// Time spent in the app, in milliseconds.
    public var milliseconds: Double?
    /// Errors the app logged since its previous answer.
    public var logs: [JSONValue]

    public init(id: String, from: String? = nil, ok: Bool, value: JSONValue? = nil, error: String? = nil,
                milliseconds: Double? = nil, logs: [JSONValue] = []) {
        self.id = id
        self.from = from
        self.ok = ok
        self.value = value
        self.error = error
        self.milliseconds = milliseconds
        self.logs = logs
    }
}

/// What an app sends.
public enum AppToolsIncoming: Equatable, Sendable {
    case hello(AppToolsHello)
    case result(AppToolsResult)
    case toolsChanged([AppToolInfo])
    case event(name: String, data: JSONValue?)
    /// A type this version does not know: ignored.
    case unknown(String)
}

public enum AppToolsErrorCode: String, Sendable {
    case unauthorized
    case protocolVersion = "protocol"
    case badMessage = "bad-message"
    case duplicate
}

/// A message that cannot be read. The first one of a connection is refused with its `code`; later ones are ignored.
public struct AppToolsFrameError: Error, Equatable, Sendable, CustomStringConvertible {
    public let code: AppToolsErrorCode
    public let message: String

    public var description: String { message }
}

/// The messages of the app ↔ daemon protocol (version 1), in JSON text frames.
public enum AppToolsCodec {
    public static let protocolVersion = 1
    public static let maxFrameBytes = 16 * 1024 * 1024
    public static let maxHelloBytes = 64 * 1024
    public static let maxLabelLength = 64
    /// One decoder for every frame: making one costs more than reading a short answer.
    private static let decoder = JSONDecoder()

    public static func decode(_ data: Data) throws -> AppToolsIncoming {
        guard let value = try? decoder.decode(JSONValue.self, from: data), value.object != nil else {
            throw AppToolsFrameError(code: .badMessage, message: "A message is a JSON object")
        }
        guard let type = value["type"]?.string else {
            throw AppToolsFrameError(code: .badMessage, message: "A message has a “type”")
        }
        switch type {
        case "hello":
            guard data.count <= maxHelloBytes else {
                throw AppToolsFrameError(code: .badMessage, message: "hello is at most \(maxHelloBytes) bytes")
            }
            return .hello(try hello(value))
        case "result":
            guard let id = value["id"]?.string, let ok = value["ok"]?.bool else {
                throw AppToolsFrameError(code: .badMessage, message: "result needs an id and ok")
            }
            return .result(AppToolsResult(id: id, from: value["from"]?.string, ok: ok, value: value["value"],
                                          error: value["error"]?.string, milliseconds: value["ms"]?.double,
                                          logs: value["logs"]?.array ?? []))
        case "toolsChanged":
            guard let tools = AppToolInfo.list(value["tools"]) else {
                throw AppToolsFrameError(code: .badMessage, message: "toolsChanged needs a list of tools")
            }
            return .toolsChanged(tools)
        case "event":
            guard let name = value["name"]?.string else {
                throw AppToolsFrameError(code: .badMessage, message: "event needs a name")
            }
            return .event(name: name, data: value["data"])
        default:
            return .unknown(type)
        }
    }

    private static func hello(_ value: JSONValue) throws -> AppToolsHello {
        guard let version = value["protocolVersion"]?.int else {
            throw AppToolsFrameError(code: .badMessage, message: "hello needs a protocolVersion")
        }
        guard version == protocolVersion else {
            throw AppToolsFrameError(code: .protocolVersion, message: "This Deckhand speaks protocol \(protocolVersion), the app \(version)")
        }
        guard let device = value["device"], let deviceId = device["deviceId"]?.string, !deviceId.isEmpty,
              let name = device["name"]?.string, !name.isEmpty, let platform = device["platform"]?.string, !platform.isEmpty,
              let tools = AppToolInfo.list(device["tools"]) else {
            throw AppToolsFrameError(code: .badMessage, message: "hello needs a device with a deviceId, name, platform and tools")
        }
        return AppToolsHello(token: value["token"]?.string, deviceId: deviceId, installId: device["installId"]?.string, name: name,
                             platform: platform, runtime: label(device["runtime"]), framework: label(device["framework"]),
                             origin: device["origin"]?.string, udid: device["udid"]?.string, tools: tools)
    }

    /// A runtime or a framework: any text that is not empty, cut to a length that fits a list.
    private static func label(_ value: JSONValue?) -> String? {
        guard let text = value?.string, !text.isEmpty else { return nil }
        return String(text.prefix(maxLabelLength))
    }

    // MARK: What the daemon sends

    public static func welcome() -> Data { encode(["type": "welcome", "protocolVersion": .int(protocolVersion)]) }

    public static func error(_ code: AppToolsErrorCode, _ message: String) -> Data {
        encode(["type": "error", "code": .string(code.rawValue), "message": .string(message)])
    }

    public static func call(id: String, tool: String, args: [JSONValue]) -> Data {
        var frame: [String: JSONValue] = ["type": "call", "id": .string(id), "tool": .string(tool)]
        if !args.isEmpty { frame["args"] = .array(args) }
        return encode(.object(frame))
    }

    public static func listTools() -> Data { encode(["type": "listTools"]) }

    private static func encode(_ value: JSONValue) -> Data {
        (try? JSONEncoder.sorted.encode(value)) ?? Data()
    }
}

/// An image a tool returned, as the protocol says: `{ "image": "data:image/png;base64,…", …rest }`.
public enum AppToolsImage {
    /// The picture and the rest of the value, when the value is one. Only png, jpeg, webp and gif count, and only when the bytes
    /// are that type: anything else stays plain JSON.
    public static func split(_ value: JSONValue) -> (data: Data, mimeType: String, rest: JSONValue?)? {
        guard var fields = value.object, let text = fields["image"]?.string else { return nil }
        for type in ["png", "jpeg", "webp", "gif"] {
            let prefix = "data:image/\(type);base64,"
            guard text.hasPrefix(prefix), let data = Data(base64Encoded: String(text.dropFirst(prefix.count))),
                  looksLike(type, data) else { continue }
            fields["image"] = nil
            return (data, "image/\(type)", fields.isEmpty ? nil : .object(fields))
        }
        return nil
    }

    private static func looksLike(_ type: String, _ data: Data) -> Bool {
        let bytes = [UInt8](data.prefix(12))
        switch type {
        case "png": return bytes.starts(with: [0x89, 0x50, 0x4E, 0x47])
        case "jpeg": return bytes.starts(with: [0xFF, 0xD8, 0xFF])
        case "gif": return bytes.starts(with: Array("GIF8".utf8))
        case "webp": return bytes.count >= 12 && bytes.starts(with: Array("RIFF".utf8)) && Array(bytes[8..<12]) == Array("WEBP".utf8)
        default: return false
        }
    }
}
