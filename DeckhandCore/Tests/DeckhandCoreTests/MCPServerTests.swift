import Foundation
import Testing
@testable import DeckhandCore

private func makeServer() -> MCPServer {
    MCPServer(name: "deckhand", version: "1.2.3", instructions: "hello", tools: [
        MCPTool(name: "echo", description: "Says it back", properties: ["text": Schema.string("What")], required: ["text"],
                readOnly: true) { arguments in .text(try arguments.string("text")) },
        MCPTool(name: "boom", description: "Fails", destructive: true) { _ in throw MCPToolError("It broke") },
        MCPTool(name: "shell", description: "Fails the shell way") { _ in
            throw ShellError(command: "adb", exitCode: 1, stderr: "device offline")
        },
        MCPTool(name: "picture", description: "An image") { _ in
            MCPToolResult([.image(Data([1, 2, 3]), mimeType: "image/jpeg"), .text("3 bytes")])
        }
    ])
}

private func send(_ server: MCPServer, _ message: JSONValue) async throws -> JSONValue? {
    guard let data = await server.handle(try JSONEncoder().encode(message)) else { return nil }
    return try JSONDecoder().decode(JSONValue.self, from: data)
}

private func request(_ id: Int, _ method: String, _ params: JSONValue = [:]) -> JSONValue {
    ["jsonrpc": "2.0", "id": .int(id), "method": .string(method), "params": params]
}

@Suite("MCP server")
struct MCPServerTests {
    @Test("initialize agrees on a version the client offers, and says who the server is")
    func initialize() async throws {
        let answer = try #require(try await send(makeServer(), request(1, "initialize", ["protocolVersion": "2025-03-26"])))
        #expect(answer["id"] == .int(1))
        #expect(answer["result"]?["protocolVersion"] == "2025-03-26")
        #expect(answer["result"]?["serverInfo"]?["name"] == "deckhand")
        #expect(answer["result"]?["serverInfo"]?["version"] == "1.2.3")
        #expect(answer["result"]?["instructions"] == "hello")
        #expect(answer["result"]?["capabilities"]?["tools"] != nil)
    }

    @Test("an unknown version gets the newest the server is sure of")
    func unknownVersion() async throws {
        let answer = try #require(try await send(makeServer(), request(1, "initialize", ["protocolVersion": "1999-01-01"])))
        #expect(answer["result"]?["protocolVersion"] == "2025-06-18")
    }

    @Test("tools/list gives the schema and the hints of each tool, in order")
    func list() async throws {
        let answer = try #require(try await send(makeServer(), request(2, "tools/list")))
        let tools = try #require(answer["result"]?["tools"]?.array)
        #expect(tools.compactMap { $0["name"]?.string } == ["echo", "boom", "shell", "picture"])
        #expect(tools[0]["inputSchema"]?["required"] == ["text"])
        #expect(tools[0]["inputSchema"]?["properties"]?["text"]?["type"] == "string")
        #expect(tools[0]["annotations"]?["readOnlyHint"] == true)
        #expect(tools[1]["annotations"]?["destructiveHint"] == true)
    }

    @Test("tools/call runs the tool and answers with its content")
    func call() async throws {
        let answer = try #require(try await send(makeServer(), request(3, "tools/call", ["name": "echo", "arguments": ["text": "hi"]])))
        #expect(answer["result"]?["isError"] == false)
        #expect(answer["result"]?["content"]?.array?.first?["text"] == "hi")
    }

    @Test("images go out as base64 with their type")
    func image() async throws {
        let answer = try #require(try await send(makeServer(), request(3, "tools/call", ["name": "picture"])))
        let content = try #require(answer["result"]?["content"]?.array)
        #expect(content[0]["type"] == "image")
        #expect(content[0]["data"] == .string(Data([1, 2, 3]).base64EncodedString()))
        #expect(content[0]["mimeType"] == "image/jpeg")
    }

    @Test("a tool that fails answers with an error result the model can read, not a protocol error")
    func toolFailure() async throws {
        let boom = try #require(try await send(makeServer(), request(4, "tools/call", ["name": "boom"])))
        #expect(boom["error"] == nil)
        #expect(boom["result"]?["isError"] == true)
        #expect(boom["result"]?["content"]?.array?.first?["text"] == "It broke")
        let shell = try #require(try await send(makeServer(), request(5, "tools/call", ["name": "shell"])))
        #expect(shell["result"]?["content"]?.array?.first?["text"] == "device offline")
    }

    @Test("a missing argument is said so")
    func missingArgument() async throws {
        let answer = try #require(try await send(makeServer(), request(6, "tools/call", ["name": "echo", "arguments": [:]])))
        #expect(answer["result"]?["isError"] == true)
        #expect(answer["result"]?["content"]?.array?.first?["text"] == "Missing argument “text”")
    }

    @Test("an unknown tool or method is a protocol error")
    func unknown() async throws {
        let tool = try #require(try await send(makeServer(), request(7, "tools/call", ["name": "nope"])))
        #expect(tool["error"]?["code"] == .int(-32602))
        let method = try #require(try await send(makeServer(), request(8, "resources/list")))
        #expect(method["error"]?["code"] == .int(-32601))
    }

    @Test("ping answers, and a notification gets no answer")
    func pingAndNotification() async throws {
        let ping = try #require(try await send(makeServer(), request(9, "ping")))
        #expect(ping["result"] == [:])
        let note: JSONValue = ["jsonrpc": "2.0", "method": "notifications/initialized"]
        #expect(try await send(makeServer(), note) == nil)
    }

    @Test("a string id comes back as it came")
    func stringId() async throws {
        let answer = try #require(try await send(makeServer(), ["jsonrpc": "2.0", "id": "abc", "method": "ping"]))
        #expect(answer["id"] == "abc")
    }

    @Test("garbage is a parse error, and a message that is not JSON-RPC an invalid request")
    func garbage() async throws {
        let parse = try #require(await makeServer().handle(Data("{nope".utf8)))
        #expect(try JSONDecoder().decode(JSONValue.self, from: parse)["error"]?["code"] == .int(-32700))
        let invalid = try #require(try await send(makeServer(), ["method": "ping", "id": 1]))
        #expect(invalid["error"]?["code"] == .int(-32600))
    }

    @Test("a batch is answered in one array, without the notifications")
    func batch() async throws {
        let batch: JSONValue = [request(1, "ping"), ["jsonrpc": "2.0", "method": "notifications/initialized"], request(2, "ping")]
        let answer = try #require(try await send(makeServer(), batch))
        #expect(answer.array?.compactMap { $0["id"] } == [.int(1), .int(2)])
    }
}

@Suite("JSON values")
struct JSONValueTests {
    @Test("numbers keep to whole numbers when they are")
    func numbers() throws {
        let value = try JSONDecoder().decode(JSONValue.self, from: Data(#"{"a":1,"b":1.5,"c":2.0,"d":"x","e":null,"f":[true]}"#.utf8))
        #expect(value["a"]?.int == 1)
        #expect(value["b"]?.int == nil)
        #expect(value["b"]?.double == 1.5)
        #expect(value["c"]?.int == 2)
        #expect(value["d"]?.string == "x")
        #expect(value["e"] == .null)
        #expect(value["f"]?.array == [.bool(true)])
    }

    @Test("it writes sorted keys and leaves slashes alone")
    func text() {
        let value: JSONValue = ["b": 1, "a": "http://x/y"]
        #expect(value.text == #"{"a":"http://x/y","b":1}"#)
    }
}

@Suite("MCP arguments")
struct MCPArgumentsTests {
    @Test("a wrong type is named")
    func types() {
        let arguments = MCPArguments(["n": "text", "s": 3, "f": 2.5])
        #expect(throws: MCPToolError("Argument “n” must be a whole number")) { try arguments.int("n") }
        #expect(throws: MCPToolError("Argument “s” must be a string")) { try arguments.string("s") }
        #expect(throws: MCPToolError("Argument “f” must be a whole number")) { try arguments.int("f") }
        #expect(throws: MCPToolError("Missing argument “nope”")) { try arguments.int("nope") }
    }

    @Test("optional ones may be missing or null")
    func optional() throws {
        let arguments = MCPArguments(["a": .null])
        #expect(try arguments.optionalString("a") == nil)
        #expect(try arguments.optionalInt("b") == nil)
        #expect(try arguments.bool("c", default: true))
    }
}
