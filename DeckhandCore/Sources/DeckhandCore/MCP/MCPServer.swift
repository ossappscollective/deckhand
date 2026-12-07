import Foundation

/// A Model Context Protocol server: JSON-RPC 2.0 messages in, answers out. It knows nothing of the transport.
public final class MCPServer: Sendable {
    public static let supportedVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]

    public let name: String
    public let version: String
    public let instructions: String?
    private let tools: [String: MCPTool]
    private let toolOrder: [String]
    private let gate: (any MCPGate)?

    public init(name: String, version: String, instructions: String? = nil, tools: [MCPTool], gate: (any MCPGate)? = nil) {
        self.name = name
        self.version = version
        self.instructions = instructions
        self.gate = gate
        self.tools = Dictionary(tools.map { ($0.name, $0) }, uniquingKeysWith: { _, last in last })
        toolOrder = tools.map(\.name)
    }

    /// Answers one message or a batch of them. Nil when nothing is to be sent back: a notification, or answers to the
    /// server's own requests (it makes none).
    public func handle(_ body: Data) async -> Data? {
        guard let message = try? JSONDecoder().decode(JSONValue.self, from: body) else {
            return encode(Self.error(id: .null, code: -32700, message: "Parse error"))
        }
        if let batch = message.array {
            guard !batch.isEmpty else { return encode(Self.error(id: .null, code: -32600, message: "Empty batch")) }
            var answers: [JSONValue] = []
            for item in batch { if let answer = await handle(message: item) { answers.append(answer) } }
            return answers.isEmpty ? nil : encode(.array(answers))
        }
        return await handle(message: message).flatMap(encode)
    }

    private func encode(_ value: JSONValue) -> Data? {
        try? JSONEncoder.sorted.encode(value)
    }

    private func handle(message: JSONValue) async -> JSONValue? {
        guard let object = message.object, object["jsonrpc"]?.string == "2.0" else {
            return Self.error(id: .null, code: -32600, message: "Not a JSON-RPC 2.0 message")
        }
        // a response to a request of ours, or a notification: nothing to answer
        guard let method = object["method"]?.string else { return nil }
        guard let id = object["id"], id != .null else { return nil }
        let params = object["params"]?.object ?? [:]
        do {
            return Self.result(id: id, try await dispatch(method, params))
        } catch let failure as RPCError {
            return Self.error(id: id, code: failure.code, message: failure.message)
        } catch {
            return Self.error(id: id, code: -32603, message: String(describing: error))
        }
    }

    private struct RPCError: Error {
        let code: Int
        let message: String
    }

    private func dispatch(_ method: String, _ params: [String: JSONValue]) async throws -> JSONValue {
        switch method {
        case "initialize": return initialize(params)
        case "ping": return [:]
        case "tools/list": return ["tools": .array(toolOrder.compactMap { tools[$0]?.json })]
        case "tools/call": return try await call(params)
        default: throw RPCError(code: -32601, message: "Method not found: \(method)")
        }
    }

    private func initialize(_ params: [String: JSONValue]) -> JSONValue {
        let asked = params["protocolVersion"]?.string
        let agreed = asked.flatMap { Self.supportedVersions.contains($0) ? $0 : nil } ?? Self.supportedVersions[1]
        var result: [String: JSONValue] = [
            "protocolVersion": .string(agreed),
            "capabilities": ["tools": ["listChanged": false]],
            "serverInfo": ["name": .string(name), "version": .string(version)]
        ]
        if let instructions { result["instructions"] = .string(instructions) }
        return .object(result)
    }

    private func call(_ params: [String: JSONValue]) async throws -> JSONValue {
        guard let toolName = params["name"]?.string, let tool = tools[toolName] else {
            throw RPCError(code: -32602, message: "Unknown tool: \(params["name"]?.string ?? "")")
        }
        guard params["arguments"] == nil || params["arguments"] == .null || params["arguments"]?.object != nil else {
            throw RPCError(code: -32602, message: "arguments must be an object")
        }
        let arguments = MCPArguments(params["arguments"]?.object ?? [:])
        // the person using Deckhand may have paused the AI, or kept it to reading: that is said to the model like any failure
        var ticket = 0
        if let gate {
            switch await gate.begin(tool, arguments) {
            case .refuse(let reason, let token):
                let refusal = MCPToolResult.failure(reason)
                await gate.finished(token, refusal)
                return refusal.json
            case .run(let token): ticket = token
            }
        }
        let result: MCPToolResult
        do {
            result = try await tool.handler(arguments)
        } catch let failure as MCPToolError {
            result = .failure(failure.message)
        } catch is CancellationError {
            result = .failure("Cancelled")
        } catch {
            result = .failure(ErrorMessage.friendly(error))
        }
        await gate?.finished(ticket, result)
        return result.json
    }

    static func result(id: JSONValue, _ result: JSONValue) -> JSONValue {
        ["jsonrpc": "2.0", "id": id, "result": result]
    }

    static func error(id: JSONValue, code: Int, message: String) -> JSONValue {
        ["jsonrpc": "2.0", "id": id, "error": ["code": .int(code), "message": .string(message)]]
    }
}
