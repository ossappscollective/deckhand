import Foundation

/// What a tool returns: text, and pictures for the model to look at.
public enum MCPContent: Equatable, Sendable {
    case text(String)
    case image(Data, mimeType: String)

    var json: JSONValue {
        switch self {
        case .text(let text): ["type": "text", "text": .string(text)]
        case .image(let data, let mimeType):
            ["type": "image", "data": .string(data.base64EncodedString()), "mimeType": .string(mimeType)]
        }
    }
}

public struct MCPToolResult: Equatable, Sendable {
    public var content: [MCPContent]
    public var isError: Bool

    public init(_ content: [MCPContent], isError: Bool = false) {
        self.content = content
        self.isError = isError
    }

    public static func text(_ text: String) -> MCPToolResult { MCPToolResult([.text(text)]) }
    public static func json(_ value: JSONValue) -> MCPToolResult { .text(value.prettyText) }
    public static func failure(_ text: String) -> MCPToolResult { MCPToolResult([.text(text)], isError: true) }

    var json: JSONValue {
        ["content": .array(content.map(\.json)), "isError": .bool(isError)]
    }
}

/// A call the caller got wrong or a device refused: it goes back to the model as a failed tool result, which it can read
/// and act on, rather than as a protocol error.
public struct MCPToolError: Error, Equatable, Sendable, CustomStringConvertible {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }

    public var description: String { message }
}

/// The arguments of a tool call, read with the errors a model can act on.
public struct MCPArguments: Sendable {
    public let values: [String: JSONValue]

    public init(_ values: [String: JSONValue] = [:]) {
        self.values = values
    }

    public func string(_ key: String) throws -> String {
        guard let value = values[key], value != .null else { throw MCPToolError("Missing argument “\(key)”") }
        guard let text = value.string else { throw MCPToolError("Argument “\(key)” must be a string") }
        return text
    }

    public func optionalString(_ key: String) throws -> String? {
        guard let value = values[key], value != .null else { return nil }
        guard let text = value.string else { throw MCPToolError("Argument “\(key)” must be a string") }
        return text
    }

    public func optionalStrings(_ key: String) throws -> [String]? {
        guard let value = values[key], value != .null else { return nil }
        guard let items = value.array, let texts = items.map(\.string) as? [String] else {
            throw MCPToolError("Argument “\(key)” must be a list of strings")
        }
        return texts
    }

    public func double(_ key: String) throws -> Double {
        guard let value = values[key], value != .null else { throw MCPToolError("Missing argument “\(key)”") }
        guard let number = value.double else { throw MCPToolError("Argument “\(key)” must be a number") }
        return number
    }

    public func optionalDouble(_ key: String) throws -> Double? {
        guard let value = values[key], value != .null else { return nil }
        guard let number = value.double else { throw MCPToolError("Argument “\(key)” must be a number") }
        return number
    }

    public func int(_ key: String) throws -> Int {
        guard let value = values[key], value != .null else { throw MCPToolError("Missing argument “\(key)”") }
        guard let number = value.int else { throw MCPToolError("Argument “\(key)” must be a whole number") }
        return number
    }

    public func optionalInt(_ key: String) throws -> Int? {
        guard let value = values[key], value != .null else { return nil }
        guard let number = value.int else { throw MCPToolError("Argument “\(key)” must be a whole number") }
        return number
    }

    public func optionalBool(_ key: String) throws -> Bool? {
        guard let value = values[key], value != .null else { return nil }
        guard let flag = value.bool else { throw MCPToolError("Argument “\(key)” must be true or false") }
        return flag
    }

    public func bool(_ key: String, default fallback: Bool) throws -> Bool {
        guard let value = values[key], value != .null else { return fallback }
        guard let flag = value.bool else { throw MCPToolError("Argument “\(key)” must be true or false") }
        return flag
    }
}

public struct MCPTool: Sendable {
    public let name: String
    public let description: String
    /// A JSON Schema object for the arguments.
    public let inputSchema: JSONValue
    /// Only reads; changes nothing on a device or on this Mac.
    public let readOnly: Bool
    /// May lose data or cannot be undone: an erase, an uninstall, a shell.
    public let destructive: Bool
    public let handler: @Sendable (MCPArguments) async throws -> MCPToolResult

    public init(name: String, description: String, properties: [String: JSONValue] = [:], required: [String] = [],
                readOnly: Bool = false, destructive: Bool = false,
                handler: @escaping @Sendable (MCPArguments) async throws -> MCPToolResult) {
        self.name = name
        self.description = description
        var schema: [String: JSONValue] = ["type": "object", "properties": .object(properties)]
        if !required.isEmpty { schema["required"] = .array(required.map { .string($0) }) }
        self.inputSchema = .object(schema)
        self.readOnly = readOnly
        self.destructive = destructive
        self.handler = handler
    }

    var json: JSONValue {
        var annotations: [String: JSONValue] = ["readOnlyHint": .bool(readOnly), "openWorldHint": false]
        if !readOnly { annotations["destructiveHint"] = .bool(destructive) }
        return ["name": .string(name), "description": .string(description), "inputSchema": inputSchema,
                "annotations": .object(annotations)]
    }
}

/// Shorthands for the property schemas of tools.
public enum Schema {
    public static func string(_ description: String, options: [String]? = nil) -> JSONValue {
        var schema: [String: JSONValue] = ["type": "string", "description": .string(description)]
        if let options { schema["enum"] = .array(options.map { .string($0) }) }
        return .object(schema)
    }

    public static func number(_ description: String) -> JSONValue {
        ["type": "number", "description": .string(description)]
    }

    public static func integer(_ description: String) -> JSONValue {
        ["type": "integer", "description": .string(description)]
    }

    public static func boolean(_ description: String) -> JSONValue {
        ["type": "boolean", "description": .string(description)]
    }

    /// The `device` argument nearly every tool takes.
    public static let device: JSONValue = string(
        "The device: its id, serial or name, as list_devices shows them (a part of the name is enough when only one device "
        + "has it). Left out, the only running device is used.")
}
