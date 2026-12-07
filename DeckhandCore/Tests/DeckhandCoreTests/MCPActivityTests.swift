import Foundation
import Testing
@testable import DeckhandCore

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func bump() { lock.withLock { value += 1 } }
    var count: Int { lock.withLock { value } }
}

@MainActor
private struct Rig {
    let policy = MCPPolicy()
    let log = MCPActivityLog()
    let ran = Counter()
    let server: MCPServer

    init() {
        let policy = policy, log = log, ran = ran
        server = MCPServer(name: "t", version: "1", tools: [
            MCPTool(name: "look", description: "", properties: ["device": Schema.string("")], readOnly: true) { _ in ran.bump(); return .text("seen") },
            MCPTool(name: "tap", description: "", properties: ["x": Schema.integer("")]) { _ in ran.bump(); return .text("tapped") },
            MCPTool(name: "erase", description: "", destructive: true) { _ in ran.bump(); return .text("erased") },
            MCPTool(name: "break", description: "") { _ in ran.bump(); throw MCPToolError("It broke") }
        ], gate: MCPActivityGate(policy: policy, log: log))
    }

    func call(_ name: String, _ arguments: [String: JSONValue] = [:]) async throws -> (text: String, isError: Bool) {
        let message: JSONValue = ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": .string(name), "arguments": .object(arguments)]]
        let data = try #require(await server.handle(try JSONEncoder().encode(message)))
        let result = try #require(try JSONDecoder().decode(JSONValue.self, from: data)["result"])
        return (result["content"]?.array?.first?["text"]?.string ?? "", result["isError"]?.bool ?? false)
    }
}

@MainActor
@Suite("AI activity and limits")
struct MCPActivityTests {
    @Test("a call is written down with what was asked, how it ended and how long it took")
    func logs() async throws {
        let rig = Rig()
        _ = try await rig.call("look", ["device": "iPhone 16"])
        _ = try await rig.call("break")
        let calls = rig.log.calls
        #expect(calls.map(\.tool) == ["look", "break"])
        #expect(calls[0].summary == "device=iPhone 16")
        #expect(calls[0].outcome == .succeeded)
        #expect(calls[0].duration != nil)
        #expect(calls[1].outcome == .failed("It broke"))
    }

    @Test("paused, nothing runs, not even a look, and the model is told why")
    func paused() async throws {
        let rig = Rig()
        rig.policy.paused = true
        let result = try await rig.call("look")
        #expect(result.isError)
        #expect(result.text.contains("paused AI control"))
        #expect(rig.ran.count == 0)
        guard case .refused = rig.log.calls[0].outcome else { Issue.record("not refused"); return }
        rig.policy.paused = false
        #expect(try await rig.call("look").text == "seen")
    }

    @Test("read-only lets what changes nothing through and refuses the rest")
    func readOnly() async throws {
        let rig = Rig()
        rig.policy.readOnly = true
        #expect(try await rig.call("look").text == "seen")
        let refused = try await rig.call("tap", ["x": 1])
        #expect(refused.isError)
        #expect(refused.text.contains("read-only"))
        #expect(rig.ran.count == 1)
    }

    @Test("destructive tools can be switched off alone")
    func destructive() async throws {
        let rig = Rig()
        rig.policy.allowsDestructive = false
        #expect(try await rig.call("tap").text == "tapped")
        let refused = try await rig.call("erase")
        #expect(refused.isError)
        #expect(refused.text.contains("Destructive tools are switched off"))
        #expect(rig.ran.count == 1)
    }

    @Test("long values are cut in the summary, and the log keeps only so many calls")
    func summaryAndLimit() async throws {
        #expect(MCPActivityGate.summary(of: MCPArguments(["text": .string(String(repeating: "a", count: 100))])).count < 60)
        let log = MCPActivityLog(limit: 3)
        for index in 0..<5 { let id = log.begin(tool: "t\(index)", summary: "", refusal: nil); log.finish(id, .text("ok")) }
        #expect(log.calls.map(\.tool) == ["t2", "t3", "t4"])
        let running = log.begin(tool: "slow", summary: "", refusal: nil)
        log.clear()
        #expect(log.calls.map(\.id) == [running])
    }
}

@Suite("Crash reports")
struct CrashReportTests {
    private func ips(procPath: String, name: String, signal: String = "SIGABRT") -> String {
        let header = #"{"app_name":"\(name)","timestamp":"2026-12-05 23:00:00.00 +0100"}"#
        let body = """
            {"procName":"\(name)","procPath":"\(procPath)","exception":{"type":"EXC_CRASH","signal":"\(signal)"},
             "termination":{"namespace":"SIGNAL","indicator":"Abort trap: 6"},"faultingThread":1,
             "usedImages":[{"name":"dyld"},{"name":"MyApp"}],
             "threads":[{"frames":[{"imageIndex":0,"symbol":"start"}]},
                        {"frames":[{"imageIndex":1,"symbol":"Cart.checkout()","sourceFile":"Cart.swift","sourceLine":42},
                                   {"imageIndex":0,"symbol":"abort"}]}]}
            """
        return header + "\n" + body
    }

    @Test("reports of one simulator, written lately, latest first; others are left out")
    func simulator() throws {
        let directory = NSTemporaryDirectory() + "dh-crashes-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let mine = "/Users/me/Library/Developer/CoreSimulator/Devices/SIM-1/data/Containers/Bundle/Application/X/MyApp.app/MyApp"
        let other = "/Users/me/Library/Developer/CoreSimulator/Devices/SIM-2/data/Containers/Bundle/Application/X/Other.app/Other"
        try ips(procPath: mine, name: "MyApp").write(toFile: directory + "/MyApp-1.ips", atomically: true, encoding: .utf8)
        try ips(procPath: other, name: "Other").write(toFile: directory + "/Other-1.ips", atomically: true, encoding: .utf8)
        try ips(procPath: mine, name: "Old").write(toFile: directory + "/Old-1.ips", atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-86_400)], ofItemAtPath: directory + "/Old-1.ips")
        try "not a report".write(toFile: directory + "/Notes.txt", atomically: true, encoding: .utf8)
        let reports = CrashReports.ios(udid: "SIM-1", since: Date().addingTimeInterval(-600), limit: 5, directory: directory)
        #expect(reports.map(\.app) == ["MyApp"])
        #expect(reports[0].summary == "EXC_CRASH SIGABRT · SIGNAL: Abort trap: 6")
        #expect(reports[0].frames == ["MyApp  Cart.checkout() (Cart.swift:42)", "dyld  abort"])
    }

    @Test("Java crashes, native crashes and ANRs of an Android device are read")
    func android() {
        let crash = """
            12-05 23:00:01.100  4242  4242 E AndroidRuntime: FATAL EXCEPTION: main
            12-05 23:00:01.100  4242  4242 E AndroidRuntime: Process: app.example, PID: 4242
            12-05 23:00:01.100  4242  4242 E AndroidRuntime: java.lang.IllegalStateException: boom
            12-05 23:00:01.100  4242  4242 E AndroidRuntime: \tat app.example.A.run(A.kt:1)
            12-05 23:00:01.100  4242  4242 E AndroidRuntime: Caused by: java.io.IOException: disk
            12-05 23:05:00.000  5000  5000 F libc    : Fatal signal 11 (SIGSEGV), code 1, fault addr 0x0 in tid 5000 (native)
            12-05 23:05:00.000  5000  5000 F DEBUG   : #00 pc 0000000000012345  /system/lib64/libfoo.so (bar+12)
            """
        let reports = CrashReports.android(crashLog: crash, events: "I am_anr  : [0,7,app.slow,1,Broadcast of Intent]")
        #expect(reports.count == 3)
        #expect(reports[0].app == "app.example")
        #expect(reports[0].summary == "java.lang.IllegalStateException: boom")
        #expect(reports[0].frames == ["app.example.A.run(A.kt:1)"])
        #expect(reports[1].summary.hasPrefix("Fatal signal 11 (SIGSEGV)"))
        #expect(reports[1].frames.first?.hasPrefix("#00 pc") == true)
        #expect(reports[2].summary == "ANR: Broadcast of Intent")
    }
}
