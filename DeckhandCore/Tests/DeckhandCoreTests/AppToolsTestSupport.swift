import Foundation
@testable import DeckhandCore

/// An app, as a test: one WebSocket to the server.
final class FakeToolsApp: @unchecked Sendable {
    let task: URLSessionWebSocketTask

    init(port: UInt16, origin: String? = nil) {
        var request = URLRequest(url: URL(string: "ws://127.0.0.1:\(port)")!)
        if let origin { request.setValue(origin, forHTTPHeaderField: "Origin") }
        task = URLSession(configuration: .ephemeral).webSocketTask(with: request)
        task.resume()
    }

    func send(_ value: JSONValue) async throws {
        try await task.send(.string(value.text))
    }

    func sendRaw(_ text: String) async throws {
        try await task.send(.string(text))
    }

    /// The next message, or nil when the connection ends or nothing comes in time.
    func receive(within seconds: Double = 5) async -> JSONValue? {
        await withTaskGroup(of: JSONValue?.self) { group in
            group.addTask {
                guard let message = try? await self.task.receive(), case .string(let text) = message else { return nil }
                return try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(seconds))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    func hello(id: String = "d1", name: String = "demo", platform: String = "ios", runtime: String? = nil, framework: String? = nil,
               udid: String? = nil, token: String? = nil, tools: [String] = ["ping", "nav.go"]) async throws {
        var device: [String: JSONValue] = ["deviceId": .string(id), "name": .string(name), "platform": .string(platform), "protocol": 1,
                                           "tools": .array(tools.map { ["name": .string($0)] })]
        if let runtime { device["runtime"] = .string(runtime) }
        if let framework { device["framework"] = .string(framework) }
        if let udid { device["udid"] = .string(udid) }
        var frame: [String: JSONValue] = ["type": "hello", "protocolVersion": 1, "device": .object(device)]
        if let token { frame["token"] = .string(token) }
        try await send(.object(frame))
    }

    func close() { task.cancel(with: .goingAway, reason: nil) }
}

func eventually(_ seconds: Double = 5, _ condition: @Sendable () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return condition()
}

