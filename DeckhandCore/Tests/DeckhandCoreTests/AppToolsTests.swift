import Foundation
import Testing
@testable import DeckhandCore

// MARK: The messages

@Suite("App tools protocol")
struct AppToolsProtocolTests {
    private func frame(_ value: JSONValue) -> Data { (try? JSONEncoder.sorted.encode(value)) ?? Data() }

    private func hello(version: Int = 1, device: JSONValue? = nil, token: String? = nil) -> Data {
        var fields: [String: JSONValue] = [
            "type": "hello", "protocolVersion": .int(version),
            "device": device ?? ["deviceId": "d1", "name": "demo", "platform": "ios", "protocol": 1,
                                 "tools": [["name": "nav.go", "description": "go"], ["name": "ping"]]]
        ]
        if let token { fields["token"] = .string(token) }
        return frame(.object(fields))
    }

    @Test func readsAHello() throws {
        let message = try AppToolsCodec.decode(hello(token: "secret"))
        guard case .hello(let value) = message else { Issue.record("not a hello"); return }
        #expect(value.deviceId == "d1")
        #expect(value.token == "secret")
        #expect(value.tools == [AppToolInfo(name: "nav.go", description: "go"), AppToolInfo(name: "ping")])
        #expect(value.pin == "demo|ios|")
        #expect(value.udid == nil)
    }

    @Test func readsTheSimulatorOfAnApp() throws {
        let device: JSONValue = ["deviceId": "d1", "name": "demo", "platform": "ios", "runtime": "nativescript", "udid": "ABC", "tools": []]
        guard case .hello(let value) = try AppToolsCodec.decode(hello(device: device)) else { Issue.record("not a hello"); return }
        #expect(value.udid == "ABC")
        #expect(value.pin == "demo|ios|nativescript")
    }

    @Test func theFrameworkIsTheRuntimeLabelOfAnApp() throws {
        let device: JSONValue = ["deviceId": "d1", "name": "demo", "platform": "ios", "runtime": "ios", "framework": "nativescript", "tools": []]
        guard case .hello(let value) = try AppToolsCodec.decode(hello(device: device)) else { Issue.record("not a hello"); return }
        #expect(value.runtime == "ios")
        #expect(value.framework == "nativescript")
        #expect(value.runtimeLabel == "nativescript")
        #expect(value.pin == "demo|ios|nativescript")
    }

    @Test func theRuntimeIsTheLabelWithoutAFramework() throws {
        // any text is a runtime, not only the ones agent-bridge knows
        let device: JSONValue = ["deviceId": "d1", "name": "demo", "platform": "ios", "runtime": "flutter", "framework": "", "tools": []]
        guard case .hello(let value) = try AppToolsCodec.decode(hello(device: device)) else { Issue.record("not a hello"); return }
        #expect(value.framework == nil)
        #expect(value.runtimeLabel == "flutter")
        #expect(value.pin == "demo|ios|flutter")
    }

    @Test func aLongFrameworkIsCut() throws {
        let device: JSONValue = ["deviceId": "d1", "name": "demo", "platform": "ios", "framework": .string(String(repeating: "x", count: 500)), "tools": []]
        guard case .hello(let value) = try AppToolsCodec.decode(hello(device: device)) else { Issue.record("not a hello"); return }
        #expect(value.framework?.count == AppToolsCodec.maxLabelLength)
    }

    @Test func refusesAnotherVersion() {
        #expect(throws: AppToolsFrameError(code: .protocolVersion, message: "This Deckhand speaks protocol 1, the app 2")) {
            try AppToolsCodec.decode(hello(version: 2))
        }
    }

    @Test func refusesAHelloWithoutADevice() {
        #expect(throws: AppToolsFrameError.self) { try AppToolsCodec.decode(hello(device: ["name": "demo"])) }
        #expect(throws: AppToolsFrameError.self) { try AppToolsCodec.decode(Data("[1]".utf8)) }
        #expect(throws: AppToolsFrameError.self) { try AppToolsCodec.decode(Data("nope".utf8)) }
        #expect(throws: AppToolsFrameError.self) { try AppToolsCodec.decode(frame(["no": "type"])) }
    }

    @Test func refusesAHelloOver64KiB() {
        let big = String(repeating: "x", count: AppToolsCodec.maxHelloBytes)
        let device: JSONValue = ["deviceId": "d1", "name": .string(big), "platform": "ios", "tools": []]
        #expect(throws: AppToolsFrameError.self) { try AppToolsCodec.decode(hello(device: device)) }
    }

    @Test func ignoresWhatItDoesNotKnow() throws {
        #expect(try AppToolsCodec.decode(frame(["type": "future", "x": 1])) == .unknown("future"))
    }

    @Test func readsAnAnswer() throws {
        let ok = try AppToolsCodec.decode(frame(["type": "result", "id": "1", "from": "d1", "ok": true, "value": ["a": 1], "ms": 3.5]))
        #expect(ok == .result(AppToolsResult(id: "1", from: "d1", ok: true, value: ["a": 1], milliseconds: 3.5)))
        let failed = try AppToolsCodec.decode(frame(["type": "result", "id": "2", "ok": false, "error": "no"]))
        #expect(failed == .result(AppToolsResult(id: "2", ok: false, error: "no")))
        #expect(throws: AppToolsFrameError.self) { try AppToolsCodec.decode(frame(["type": "result", "id": "2"])) }
    }

    @Test func readsAnEventAndAChangeOfTools() throws {
        #expect(try AppToolsCodec.decode(frame(["type": "event", "name": "route", "data": ["to": "/x"]])) == .event(name: "route", data: ["to": "/x"]))
        #expect(try AppToolsCodec.decode(frame(["type": "toolsChanged", "tools": [["name": "a"]]])) == .toolsChanged([AppToolInfo(name: "a")]))
        #expect(throws: AppToolsFrameError.self) { try AppToolsCodec.decode(frame(["type": "toolsChanged", "tools": [["x": 1]]])) }
    }

    @Test func writesWhatTheDaemonSends() {
        #expect(String(decoding: AppToolsCodec.welcome(), as: UTF8.self) == #"{"protocolVersion":1,"type":"welcome"}"#)
        #expect(String(decoding: AppToolsCodec.listTools(), as: UTF8.self) == #"{"type":"listTools"}"#)
        #expect(String(decoding: AppToolsCodec.error(.duplicate, "x"), as: UTF8.self) == #"{"code":"duplicate","message":"x","type":"error"}"#)
        #expect(String(decoding: AppToolsCodec.call(id: "7", tool: "t", args: [1, "a"]), as: UTF8.self) == #"{"args":[1,"a"],"id":"7","tool":"t","type":"call"}"#)
        #expect(String(decoding: AppToolsCodec.call(id: "7", tool: "t", args: []), as: UTF8.self) == #"{"id":"7","tool":"t","type":"call"}"#)
    }

    @Test func splitsAPictureFromTheRest() {
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let value: JSONValue = ["image": .string("data:image/png;base64," + png.base64EncodedString()), "width": 10]
        let split = AppToolsImage.split(value)
        #expect(split?.data == png)
        #expect(split?.mimeType == "image/png")
        #expect(split?.rest == ["width": 10])
        let only = AppToolsImage.split(["image": .string("data:image/png;base64," + png.base64EncodedString())])
        #expect(only?.rest == nil)
    }

    @Test func leavesAnythingElseAsJSON() {
        let png = Data([0x89, 0x50, 0x4E, 0x47])
        // the bytes are not a gif
        #expect(AppToolsImage.split(["image": .string("data:image/gif;base64," + png.base64EncodedString())]) == nil)
        // a type that is not allowed, and a string that is not a data URL
        #expect(AppToolsImage.split(["image": .string("data:image/svg+xml;base64,PHN2Zz4=")]) == nil)
        #expect(AppToolsImage.split(["image": "http://x/y.png"]) == nil)
        #expect(AppToolsImage.split("text") == nil)
        let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0])
        #expect(AppToolsImage.split(["image": .string("data:image/jpeg;base64," + jpeg.base64EncodedString())])?.mimeType == "image/jpeg")
        let webp = Data("RIFF".utf8) + Data([0, 0, 0, 0]) + Data("WEBP".utf8)
        #expect(AppToolsImage.split(["image": .string("data:image/webp;base64," + webp.base64EncodedString())])?.mimeType == "image/webp")
    }
}

// MARK: The server, with a real WebSocket

@Suite("App tools server", .serialized)
struct AppToolsServerTests {
    @Test func welcomesAnAppAndListsItsTools() async throws {
        let server = AppToolsServer()
        let port = try await server.listen()
        defer { server.stop() }
        let app = FakeToolsApp(port: port)
        try await app.hello(udid: "SIM-1")
        #expect(await app.receive() == ["type": "welcome", "protocolVersion": 1])
        #expect(await eventually { server.apps().count == 1 })
        let listed = server.apps()[0]
        #expect(listed.id == "d1")
        #expect(listed.name == "demo")
        #expect(listed.udid == "SIM-1")
        #expect(listed.boundDeviceId == nil)
        #expect(listed.tools.map(\.name) == ["ping", "nav.go"])
        app.close()
        #expect(await eventually { server.apps().isEmpty })
    }

    @Test func letsOnChangeAskWhatIsConnected() async throws {
        let server = AppToolsServer()
        let counts = Counts()
        server.onChange = { counts.add(server.apps().count) }
        let port = try await server.listen()
        defer { server.stop() }
        let app = FakeToolsApp(port: port)
        try await app.hello()
        _ = await app.receive()
        #expect(await eventually { counts.values.contains(1) })
    }

    @Test func listsTheFrameworkOfAnApp() async throws {
        let server = AppToolsServer()
        let port = try await server.listen()
        defer { server.stop() }
        let app = FakeToolsApp(port: port)
        try await app.hello(runtime: "ios", framework: "nativescript")
        _ = await app.receive()
        #expect(await eventually { server.apps().count == 1 })
        #expect(server.apps()[0].runtime == "nativescript")
    }

    @Test func keepsTwoAppsOfTheSameNameWithAnotherFramework() async throws {
        let server = AppToolsServer(replacementWait: 0.3)
        let port = try await server.listen()
        defer { server.stop() }
        let first = FakeToolsApp(port: port)
        try await first.hello(id: "one", framework: "nativescript")
        _ = await first.receive()
        let second = FakeToolsApp(port: port)
        try await second.hello(id: "two", framework: "flutter")
        _ = await second.receive()
        // the first says nothing, and is not asked: another framework is not the same app
        try await Task.sleep(for: .milliseconds(700))
        #expect(Set(server.apps().map(\.id)) == ["one", "two"])
    }

    @Test func callsAToolAndReturnsTheValue() async throws {
        let server = AppToolsServer()
        let port = try await server.listen()
        defer { server.stop() }
        let app = FakeToolsApp(port: port)
        try await app.hello()
        _ = await app.receive()
        async let outcome = server.call(appId: "d1", tool: "nav.go", args: ["/settings", 2])
        let call = await app.receive()
        #expect(call?["type"] == "call")
        #expect(call?["tool"] == "nav.go")
        #expect(call?["args"] == ["/settings", 2])
        let id = try #require(call?["id"]?.string)
        try await app.send(["type": "result", "id": .string(id), "from": "d1", "ok": true, "value": ["page": "settings"], "ms": 4])
        let result = try await outcome
        #expect(result.value == ["page": "settings"])
        #expect(result.milliseconds == 4)
    }

    @Test func answersOverlappingCallsEachToItsOwn() async throws {
        let server = AppToolsServer()
        let port = try await server.listen()
        defer { server.stop() }
        let app = FakeToolsApp(port: port)
        try await app.hello()
        _ = await app.receive()
        async let first = server.call(appId: "d1", tool: "a")
        async let second = server.call(appId: "d1", tool: "b")
        var calls: [String: String] = [:]
        for _ in 0..<2 {
            let call = await app.receive()
            calls[call?["tool"]?.string ?? ""] = call?["id"]?.string
        }
        // answered in the other order
        try await app.send(["type": "result", "id": .string(try #require(calls["b"])), "ok": true, "value": "from b"])
        try await app.send(["type": "result", "id": .string(try #require(calls["a"])), "ok": true, "value": "from a"])
        #expect(try await first.value == "from a")
        #expect(try await second.value == "from b")
    }

    @Test func passesOnAToolThatFailed() async throws {
        let server = AppToolsServer()
        let port = try await server.listen()
        defer { server.stop() }
        let app = FakeToolsApp(port: port)
        try await app.hello()
        _ = await app.receive()
        let outcome = Task { try await server.call(appId: "d1", tool: "boom") }
        let call = await app.receive()
        try await app.send(["type": "result", "id": .string(call?["id"]?.string ?? ""), "ok": false, "error": "no such page"])
        await #expect(throws: AppToolsError.failed("no such page")) { try await outcome.value }
    }

    @Test func failsACallWhenTheAppGoes() async throws {
        let server = AppToolsServer()
        let port = try await server.listen()
        defer { server.stop() }
        let app = FakeToolsApp(port: port)
        try await app.hello()
        _ = await app.receive()
        let outcome = Task { try await server.call(appId: "d1", tool: "slow") }
        _ = await app.receive()
        app.close()
        await #expect(throws: AppToolsError.disconnected) { try await outcome.value }
    }

    @Test func failsACallThatNobodyAnswers() async throws {
        let server = AppToolsServer()
        let port = try await server.listen()
        defer { server.stop() }
        let app = FakeToolsApp(port: port)
        try await app.hello()
        _ = await app.receive()
        await #expect(throws: AppToolsError.timeout("slow")) { try await server.call(appId: "d1", tool: "slow", timeout: .milliseconds(200)) }
        await #expect(throws: AppToolsError.notConnected("zzz")) { try await server.call(appId: "zzz", tool: "x") }
    }

    @Test func ignoresAnAnswerThatIsNotForThatApp() async throws {
        let server = AppToolsServer()
        let port = try await server.listen()
        defer { server.stop() }
        let first = FakeToolsApp(port: port)
        try await first.hello(id: "one", name: "one")
        _ = await first.receive()
        let second = FakeToolsApp(port: port)
        try await second.hello(id: "two", name: "two")
        _ = await second.receive()
        let outcome = Task { try await server.call(appId: "one", tool: "t", timeout: .seconds(1)) }
        let call = await first.receive()
        // the other app answers the call of this one: not trusted
        try await second.send(["type": "result", "id": .string(call?["id"]?.string ?? ""), "ok": true, "value": "forged"])
        await #expect(throws: AppToolsError.timeout("t")) { try await outcome.value }
    }

    @Test func keepsTheEventsOfApps() async throws {
        let server = AppToolsServer()
        let port = try await server.listen()
        defer { server.stop() }
        let app = FakeToolsApp(port: port)
        try await app.hello()
        _ = await app.receive()
        try await app.send(["type": "event", "name": "route", "data": ["to": "/a"]])
        #expect(await eventually { !server.events().isEmpty })
        let event = server.events()[0]
        #expect(event.name == "route")
        #expect(event.appName == "demo")
        #expect(event.data == ["to": "/a"])
    }

    @Test func updatesTheToolsWhenTheAppChangesThem() async throws {
        let server = AppToolsServer()
        let port = try await server.listen()
        defer { server.stop() }
        let app = FakeToolsApp(port: port)
        try await app.hello()
        _ = await app.receive()
        try await app.send(["type": "toolsChanged", "tools": [["name": "only"]]])
        #expect(await eventually { server.apps().first?.tools.map(\.name) == ["only"] })
    }

    @Test func refusesAFirstMessageThatIsNotAHello() async throws {
        let server = AppToolsServer()
        let port = try await server.listen()
        defer { server.stop() }
        let app = FakeToolsApp(port: port)
        try await app.sendRaw("this is not json")
        let answer = await app.receive()
        #expect(answer?["type"] == "error")
        #expect(answer?["code"] == "bad-message")
        #expect(await app.receive(within: 2) == nil)
        #expect(server.apps().isEmpty)
    }

    @Test func refusesAnotherProtocolVersion() async throws {
        let server = AppToolsServer()
        let port = try await server.listen()
        defer { server.stop() }
        let app = FakeToolsApp(port: port)
        try await app.send(["type": "hello", "protocolVersion": 9, "device": ["deviceId": "d", "name": "n", "platform": "ios", "tools": []]])
        #expect(await app.receive()?["code"] == "protocol")
    }

    @Test func ignoresWhatIsWrongAfterTheHello() async throws {
        let server = AppToolsServer()
        let port = try await server.listen()
        defer { server.stop() }
        let app = FakeToolsApp(port: port)
        try await app.hello()
        _ = await app.receive()
        try await app.sendRaw("{{{")
        try await app.sendRaw(#"{"type":"never-heard-of-it"}"#)
        try await app.sendRaw(#"{"type":"result"}"#)
        // still connected and still answering
        async let outcome = server.call(appId: "d1", tool: "x")
        let call = await app.receive()
        try await app.send(["type": "result", "id": .string(call?["id"]?.string ?? ""), "ok": true, "value": 1])
        #expect(try await outcome.value == 1)
    }

    @Test func refusesAWrongTokenAfterAWait() async throws {
        let server = AppToolsServer(token: "secret")
        let port = try await server.listen()
        defer { server.stop() }
        let wrong = FakeToolsApp(port: port)
        let started = Date()
        try await wrong.hello(token: "guess")
        let answer = await wrong.receive()
        #expect(answer?["code"] == "unauthorized")
        #expect(Date().timeIntervalSince(started) >= 0.5)
        #expect(server.apps().isEmpty)
        let right = FakeToolsApp(port: port)
        try await right.hello(token: "secret")
        #expect(await right.receive()?["type"] == "welcome")
    }

    @Test func refusesAPageOfAnotherOriginWithoutAToken() async throws {
        let server = AppToolsServer()
        let port = try await server.listen()
        defer { server.stop() }
        let page = FakeToolsApp(port: port, origin: "https://evil.example")
        try? await page.hello()
        #expect(await page.receive(within: 2) == nil)
        #expect(server.apps().isEmpty)
        for origin in ["http://localhost:3000", "http://127.0.0.1:8081", "http://10.0.2.2:8081"] {
            let local = FakeToolsApp(port: port, origin: origin)
            try await local.hello(id: origin)
            #expect(await local.receive()?["type"] == "welcome")
        }
    }

    @Test func letsAnyOriginInWithAToken() async throws {
        let server = AppToolsServer(token: "t")
        let port = try await server.listen()
        defer { server.stop() }
        let page = FakeToolsApp(port: port, origin: "https://example.com")
        try await page.hello(token: "t")
        #expect(await page.receive()?["type"] == "welcome")
    }

    @Test func tagsTheAppsOfADevicesOwnListener() async throws {
        let server = AppToolsServer()
        let main = try await server.listen()
        let device = try await server.listen(boundDeviceId: "emulator-5554")
        defer { server.stop() }
        #expect(main != device)
        let viaReverse = FakeToolsApp(port: device)
        try await viaReverse.hello(id: "a", name: "reversed", platform: "android")
        _ = await viaReverse.receive()
        let direct = FakeToolsApp(port: main)
        try await direct.hello(id: "b", name: "direct", platform: "android")
        _ = await direct.receive()
        #expect(await eventually { server.apps().count == 2 })
        #expect(server.apps().first { $0.name == "reversed" }?.boundDeviceId == "emulator-5554")
        #expect(server.apps().first { $0.name == "direct" }?.boundDeviceId == nil)
        server.stopListening(boundDeviceId: "emulator-5554")
        #expect(await eventually { server.apps().map(\.name) == ["direct"] })
    }

    @Test func keepsTwoDevicesRunningTheSameAppWhenBothAnswer() async throws {
        let server = AppToolsServer(replacementWait: 0.4)
        let port = try await server.listen()
        defer { server.stop() }
        let first = FakeToolsApp(port: port)
        try await first.hello(id: "one")
        _ = await first.receive()
        let second = FakeToolsApp(port: port)
        try await second.hello(id: "two")
        _ = await second.receive()
        // the first is asked for its tools, and answers
        #expect(await first.receive()?["type"] == "listTools")
        try await first.send(["type": "toolsChanged", "tools": [["name": "ping"]]])
        try await Task.sleep(for: .milliseconds(700))
        #expect(Set(server.apps().map(\.id)) == ["one", "two"])
    }

    @Test func dropsTheOlderAppOfTheSamePinWhenItIsSilent() async throws {
        let server = AppToolsServer(replacementWait: 0.3)
        let port = try await server.listen()
        defer { server.stop() }
        let old = FakeToolsApp(port: port)
        try await old.hello(id: "before-reload")
        _ = await old.receive()
        let reloaded = FakeToolsApp(port: port)
        try await reloaded.hello(id: "after-reload")
        _ = await reloaded.receive()
        #expect(await eventually { server.apps().map(\.id) == ["after-reload"] })
    }

    @Test func refusesTheSameDeviceIdWhileTheFirstAnswers() async throws {
        let server = AppToolsServer(replacementWait: 0.4)
        let port = try await server.listen()
        defer { server.stop() }
        let first = FakeToolsApp(port: port)
        try await first.hello(id: "same")
        _ = await first.receive()
        let second = FakeToolsApp(port: port)
        try await second.hello(id: "same")
        #expect(await first.receive()?["type"] == "listTools")
        try await first.send(["type": "toolsChanged", "tools": [["name": "ping"]]])
        #expect(await second.receive()?["code"] == "duplicate")
        #expect(server.apps().count == 1)
    }

    @Test func letsTheNewAppReplaceTheSameDeviceIdWhenTheFirstIsGone() async throws {
        let server = AppToolsServer(replacementWait: 0.3)
        let port = try await server.listen()
        defer { server.stop() }
        let first = FakeToolsApp(port: port)
        try await first.hello(id: "same")
        _ = await first.receive()
        let second = FakeToolsApp(port: port)
        try await second.hello(id: "same")
        // the first says nothing
        #expect(await second.receive()?["type"] == "welcome")
        #expect(await eventually { server.apps().count == 1 })
    }

    @Test func dropsAnAppThatNeverSaysHello() async throws {
        let server = AppToolsServer(helloTimeout: 0.3)
        let port = try await server.listen()
        defer { server.stop() }
        let app = FakeToolsApp(port: port)
        #expect(await app.receive(within: 3) == nil)
    }
}

// MARK: Android devices

@Suite("App tools Android link", .serialized)
struct AppToolsAndroidLinkTests {
    private let adb = "/sdk/platform-tools/adb"
    private let sdk: @Sendable () -> AndroidSDK? = { AndroidSDK(root: "/sdk") }
    private let emulator = Device(id: "Pixel_8", name: "Pixel 8", platform: .android, osVersion: "15", state: .running, serial: "emulator-5554")

    @Test func reversesThePortOfTheAppToTheListenerOfTheDevice() async throws {
        let server = AppToolsServer()
        let runner = MockShellRunner()
        let link = AppToolsAndroidLink(server: server, devicePort: 8099, runner: runner, locateSDK: sdk)
        defer { server.stop() }
        await link.sync([emulator])
        #expect(server.isListening(boundDeviceId: "Pixel_8"))
        #expect(link.isReady(deviceId: "Pixel_8"))
        let reverses = runner.commands.filter { $0.hasPrefix("\(adb) -s emulator-5554 reverse tcp:8099 tcp:") }
        #expect(reverses.count == 1)
        // an app that dials the reverse is on this device
        let hostPort = try #require(UInt16(reverses[0].components(separatedBy: "tcp:").last ?? ""))
        let app = FakeToolsApp(port: hostPort)
        try await app.hello(name: "weather", platform: "android")
        _ = await app.receive()
        #expect(await eventually { server.apps().first?.boundDeviceId == "Pixel_8" })
    }

    @Test func keepsTheReverseWhileItIsThereAndRestoresItWhenAdbForgot() async throws {
        let server = AppToolsServer()
        let runner = MockShellRunner()
        let link = AppToolsAndroidLink(server: server, devicePort: 8099, runner: runner, locateSDK: sdk)
        defer { server.stop() }
        await link.sync([emulator])
        let first = try #require(runner.commands.first { $0.contains("reverse tcp:8099 tcp:") })
        let reverse = first.replacingOccurrences(of: "\(adb) -s emulator-5554 reverse ", with: "").replacingOccurrences(of: "tcp:8099 tcp:", with: "tcp:8099 tcp:")
        // adb still lists it: nothing to do
        runner.responses["\(adb) -s emulator-5554 reverse --list"] = .success("host-19 \(reverse)\n")
        await link.sync([emulator])
        #expect(runner.commands.filter { $0.contains("reverse tcp:8099 tcp:") }.count == 1)
        // adb restarted and lists nothing: it is set again
        runner.responses["\(adb) -s emulator-5554 reverse --list"] = .success("")
        await link.sync([emulator])
        #expect(runner.commands.filter { $0.contains("reverse tcp:8099 tcp:") }.count == 2)
    }

    @Test func letsGoOfADeviceThatWentAway() async throws {
        let server = AppToolsServer()
        let runner = MockShellRunner()
        let link = AppToolsAndroidLink(server: server, devicePort: 8099, runner: runner, locateSDK: sdk)
        defer { server.stop() }
        await link.sync([emulator])
        let mapping = try #require(runner.commands.first { $0.contains("reverse tcp:8099 tcp:") }?.components(separatedBy: "reverse ").last)
        runner.responses["\(adb) -s emulator-5554 reverse --list"] = .success("host-19 \(mapping)\n")
        await link.sync([])
        #expect(!server.isListening(boundDeviceId: "Pixel_8"))
        #expect(!link.isReady(deviceId: "Pixel_8"))
        #expect(runner.commands.contains("\(adb) -s emulator-5554 reverse --remove tcp:8099"))
    }

    @Test func aDeviceThatIsNotForwardedGetsNoReverseAndNoListener() async throws {
        let server = AppToolsServer()
        let runner = MockShellRunner()
        let link = AppToolsAndroidLink(server: server, devicePort: 8099, runner: runner, shouldForward: { _ in false }, locateSDK: sdk)
        defer { server.stop() }
        await link.sync([emulator])
        // only a look at what is there: nothing is set, nothing removed
        #expect(runner.commands == ["\(adb) -s emulator-5554 reverse --list"])
        #expect(!server.isListening(boundDeviceId: "Pixel_8"))
        #expect(!link.isReady(deviceId: "Pixel_8"))
    }

    @Test func turningTheForwardOffTakesAwayOurMappingAndTurningItOnPutsItBack() async throws {
        let server = AppToolsServer()
        let runner = MockShellRunner()
        let forwarding = ForwardingSwitch()
        let link = AppToolsAndroidLink(server: server, devicePort: 8099, runner: runner, shouldForward: { _ in forwarding.isOn }, locateSDK: sdk)
        defer { server.stop() }
        await link.sync([emulator])
        #expect(link.isReady(deviceId: "Pixel_8"))
        let mapping = try #require(runner.commands.first { $0.contains("reverse tcp:8099 tcp:") }?.components(separatedBy: "reverse ").last)
        runner.responses["\(adb) -s emulator-5554 reverse --list"] = .success("host-19 \(mapping)\n")
        forwarding.isOn = false
        await link.sync([emulator])
        #expect(!link.isReady(deviceId: "Pixel_8"))
        #expect(!server.isListening(boundDeviceId: "Pixel_8"))
        #expect(runner.commands.contains("\(adb) -s emulator-5554 reverse --remove tcp:8099"))
        // on again: a listener and a reverse again
        runner.responses["\(adb) -s emulator-5554 reverse --list"] = .success("")
        forwarding.isOn = true
        await link.sync([emulator])
        #expect(link.isReady(deviceId: "Pixel_8"))
        #expect(runner.commands.filter { $0.contains("reverse tcp:8099 tcp:") }.count == 2)
    }

    @Test func aReverseThatIsNotOursIsLeftWhenTheForwardGoesOff() async throws {
        let server = AppToolsServer()
        let runner = MockShellRunner()
        let forwarding = ForwardingSwitch()
        // the other port is open: somebody's daemon is behind it
        let link = AppToolsAndroidLink(server: server, devicePort: 8099, runner: runner, shouldForward: { _ in forwarding.isOn },
                                       isHostPortOpen: { _ in true }, locateSDK: sdk)
        defer { server.stop() }
        await link.sync([emulator])
        // somebody else's mapping of the same device port, to another host port
        runner.responses["\(adb) -s emulator-5554 reverse --list"] = .success("host-19 tcp:8099 tcp:1\n")
        forwarding.isOn = false
        await link.sync([emulator])
        #expect(!runner.commands.contains("\(adb) -s emulator-5554 reverse --remove tcp:8099"))
    }

    @Test func aMappingOfAnEarlierDeckhandThatLeadsNowhereIsTakenAwayFromADeviceThatIsOff() async throws {
        let server = AppToolsServer()
        let runner = MockShellRunner()
        runner.responses["\(adb) -s emulator-5554 reverse --list"] = .success("host-29 tcp:8099 tcp:57883\nhost-29 localabstract:deckhand-bridge localfilesystem:/tmp/x.sock\n")
        let link = AppToolsAndroidLink(server: server, devicePort: 8099, runner: runner, shouldForward: { _ in false },
                                       isHostPortOpen: { _ in false }, locateSDK: sdk)
        defer { server.stop() }
        await link.sync([emulator])
        #expect(runner.commands.filter { $0 == "\(adb) -s emulator-5554 reverse --remove tcp:8099" }.count == 1)
        // looked at once while the device is there, not at every pass
        await link.sync([emulator])
        #expect(runner.commands.filter { $0.contains("reverse --list") }.count == 1)
        // and the sharing reverse of Deckhand is not touched
        #expect(!runner.commands.contains { $0.contains("deckhand-bridge") })
    }

    @Test func aMappingToAPortThatIsOpenIsNotTakenAwayFromADeviceThatIsOff() async throws {
        let server = AppToolsServer()
        let runner = MockShellRunner()
        runner.responses["\(adb) -s emulator-5554 reverse --list"] = .success("host-29 tcp:8099 tcp:8099\n")
        let link = AppToolsAndroidLink(server: server, devicePort: 8099, runner: runner, shouldForward: { _ in false },
                                       isHostPortOpen: { _ in true }, locateSDK: sdk)
        defer { server.stop() }
        await link.sync([emulator])
        #expect(!runner.commands.contains { $0.contains("--remove") })
    }

    @Test func ignoresDevicesThatAreNotRunningAndIosOnes() async throws {
        let server = AppToolsServer()
        let runner = MockShellRunner()
        let link = AppToolsAndroidLink(server: server, devicePort: 8099, runner: runner, locateSDK: sdk)
        defer { server.stop() }
        let stopped = Device(id: "Other", name: "Other", platform: .android, osVersion: "15", state: .stopped, serial: nil)
        let phone = Device(id: "SIM-1", name: "iPhone", platform: .ios, osVersion: "18", state: .running)
        await link.sync([stopped, phone])
        #expect(runner.commands.isEmpty)
        #expect(!link.isReady(deviceId: "Other"))
    }
}

// MARK: Flow steps inside an app

@Suite("Flow steps inside an app")
struct FlowAppStepTests {
    private let flow = Flow(name: "Open settings", platform: "ios", app: "com.example", steps: [
        .call(tool: "nav.go", args: ["/settings", 2]),
        .call(tool: "reset", args: []),
        .assertCall(tool: "nav.current", args: [], equals: "/settings", contains: nil),
        .assertCall(tool: "state.read", args: ["theme"], equals: nil, contains: "dark")
    ])

    @Test func theFileSaysWhatIsCalledAndExpected() throws {
        let data = try flow.json()
        let text = String(decoding: data, as: UTF8.self)
        #expect(text.contains(#""do" : "call""#))
        #expect(text.contains(#""do" : "assert""#))
        #expect(text.contains(#""tool" : "nav.go""#))
        #expect(try Flow.from(json: data) == flow)
    }

    @Test func anAssertSaysWhatItExpects() {
        #expect(throws: DecodingError.self) { try Flow.from(json: Data(#"{"name":"x","steps":[{"do":"assert","tool":"t"}]}"#.utf8)) }
        #expect(throws: DecodingError.self) { try Flow.from(json: Data(#"{"name":"x","steps":[{"do":"call"}]}"#.utf8)) }
        #expect(throws: Never.self) { try Flow.from(json: Data(#"{"name":"x","steps":[{"do":"call","tool":"t"}]}"#.utf8)) }
    }

    @Test func stepsReadInTheList() {
        #expect(flow.steps.map(\.summary) == [
            #"Call nav.go("/settings", 2)"#, "Call reset", #"Check nav.current = "/settings""#, #"Check state.read("theme") contains “dark”"#
        ])
    }

    @Test func maestroKeepsThemAsNotes() {
        let lines = MaestroExport.yaml(flow).components(separatedBy: "\n")
        #expect(lines.contains(#"# Call nav.go("/settings", 2) (inside the app: no Maestro command)"#))
        #expect(lines.contains("# Call reset (inside the app: no Maestro command)"))
    }

    @Test func aCheckIsMetBySameJSONAndByAText() {
        #expect(FlowStep.meets(2, equals: .double(2), contains: nil))
        #expect(FlowStep.meets(["a": [1, 2]], equals: ["a": [.double(1), 2]], contains: nil))
        #expect(!FlowStep.meets(["a": 1], equals: ["a": 2], contains: nil))
        #expect(!FlowStep.meets(nil, equals: "x", contains: nil))
        #expect(FlowStep.meets("the dark theme", equals: nil, contains: "dark"))
        #expect(FlowStep.meets(["theme": "dark"], equals: nil, contains: "\"dark\""))
        #expect(!FlowStep.meets("light", equals: nil, contains: "dark"))
        #expect(FlowStep.meets("anything", equals: nil, contains: nil))
        #expect(!FlowStep.meets("dark", equals: "dark", contains: "light"))
    }

    @Test func aRecorderKeepsACallInOrder() {
        var recorder = FlowRecorder()
        recorder.key(.home)
        recorder.appCall(.call(tool: "nav.go", args: ["/a"]))
        #expect(recorder.steps == [.key(.home), .call(tool: "nav.go", args: ["/a"])])
    }
}

private final class Counts: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Int] = []
    var values: [Int] { lock.withLock { stored } }
    func add(_ value: Int) { lock.withLock { stored.append(value) } }
}

// MARK: Which simulator an app runs in, found from its connection

private struct FixedPeerResolver: AppToolsPeerResolving {
    let device: AppToolsPeerDevice?
    func device(forRemotePort port: UInt16) async -> AppToolsPeerDevice? { device }
}

/// A switch that a link reads on every pass and a test turns.
private final class ForwardingSwitch: @unchecked Sendable {
    private let lock = NSLock()
    private var on = true
    var isOn: Bool {
        get { lock.withLock { on } }
        set { lock.withLock { on = newValue } }
    }
}

@Suite("App tools peers", .serialized)
struct AppToolsPeerTests {
    private let udid = "4A0090E1-5C53-4D9C-B381-C26BB4F2A684"

    @Test func theSimulatorIsInThePathOfItsProcesses() {
        let app = "/Users/me/Library/Developer/CoreSimulator/Devices/\(udid)/data/Containers/Bundle/Application/1234/Weather.app/Weather"
        #expect(SimulatorProcessPaths.udid(in: app) == udid)
        #expect(SimulatorProcessPaths.udid(in: app.lowercased()) == nil || SimulatorProcessPaths.udid(in: app.lowercased()) == udid)
        #expect(SimulatorProcessPaths.udid(in: "/usr/bin/node") == nil)
        #expect(SimulatorProcessPaths.udid(in: "/Users/me/Library/Developer/CoreSimulator/Devices/not-a-udid/data/x") == nil)
    }

    @Test func theClientOfAConnectionIsTheProcessThatHoldsItsPort() {
        let output = """
            p500
            n127.0.0.1:8099->127.0.0.1:51234
            p777
            n127.0.0.1:51234->127.0.0.1:8099
            """
        #expect(SimulatorProcessPaths.clientProcess(in: output, port: 51234) == 777)
        #expect(SimulatorProcessPaths.clientProcess(in: output, port: 40000) == nil)
        #expect(SimulatorProcessPaths.clientProcess(in: "p9\nn[::1]:50000->[::1]:8099\n", port: 50000) == 9)
    }

    @Test func theProcessTableGivesTheSimulator() async {
        let runner = MockShellRunner()
        runner.responses["/usr/sbin/lsof -nP -iTCP:51234 -sTCP:ESTABLISHED -F pn"] = .success("p500\nn127.0.0.1:8099->127.0.0.1:51234\np777\nn127.0.0.1:51234->127.0.0.1:8099\n")
        runner.responses["/bin/ps -o command= -p 777"] = .success("/Users/me/Library/Developer/CoreSimulator/Devices/\(udid)/data/Containers/Bundle/Application/1/W.app/W\n")
        #expect(await ProcessTablePeerResolver(runner: runner).device(forRemotePort: 51234) == .simulator(udid: udid))
        // a process that is not in a simulator, and a port nobody holds
        runner.responses["/bin/ps -o command= -p 777"] = .success("/usr/local/bin/node server.js\n")
        #expect(await ProcessTablePeerResolver(runner: runner).device(forRemotePort: 51234) == nil)
        #expect(await ProcessTablePeerResolver(runner: runner).device(forRemotePort: 1) == nil)
    }

    @Test func anEmulatorIsKnownByTheCommandLineOfItsProcess() {
        let qemu = "/Users/me/Library/Android/sdk/emulator/qemu/darwin-aarch64/qemu-system-aarch64-headless -avd Medium_Phone_2 -no-audio -no-window -gpu host"
        #expect(EmulatorProcessCommand.parse(qemu) == .emulator(avd: "Medium_Phone_2", serial: nil))
        #expect(EmulatorProcessCommand.parse(qemu + " -port 5556") == .emulator(avd: "Medium_Phone_2", serial: "emulator-5556"))
        #expect(EmulatorProcessCommand.parse("/sdk/emulator/emulator -avd Pixel_8 -port 5554") == .emulator(avd: "Pixel_8", serial: "emulator-5554"))
        // a process that is no emulator, or has no AVD
        #expect(EmulatorProcessCommand.parse("/usr/bin/ssh -avd x host") == nil)
        #expect(EmulatorProcessCommand.parse("/sdk/emulator/qemu-system-aarch64 -machine virt") == nil)
    }

    @Test func theProcessTableGivesTheEmulatorOfAnAppThatDialsTenZeroTwoTwo() async {
        let runner = MockShellRunner()
        runner.responses["/usr/sbin/lsof -nP -iTCP:49233 -sTCP:ESTABLISHED -F pn"] = .success("p23460\nf63\nn127.0.0.1:49233->127.0.0.1:8099\np52732\nf12\nn127.0.0.1:8099->127.0.0.1:49233\n")
        runner.responses["/bin/ps -o command= -p 23460"] = .success("/sdk/emulator/qemu/darwin-aarch64/qemu-system-aarch64-headless -avd Medium_Phone_2 -no-window\n")
        #expect(await ProcessTablePeerResolver(runner: runner).device(forRemotePort: 49233) == .emulator(avd: "Medium_Phone_2", serial: nil))
    }

    @Test func anAndroidAppThatDialsTenZeroTwoTwoIsBoundToItsEmulator() async throws {
        let server = AppToolsServer(peerResolver: FixedPeerResolver(device: .emulator(avd: "Medium_Phone_2", serial: nil)))
        let port = try await server.listen()
        defer { server.stop() }
        let app = FakeToolsApp(port: port)
        try await app.hello(platform: "android", framework: "nativescript")
        _ = await app.receive()
        #expect(await eventually { server.apps().first?.avd == "Medium_Phone_2" })
        let app0 = server.apps()[0]
        let right = Device(id: "Medium_Phone_2", name: "Medium Phone 2", platform: .android, osVersion: "15", state: .running, serial: "emulator-5556")
        let other = Device(id: "Pixel_8", name: "Pixel 8", platform: .android, osVersion: "15", state: .running, serial: "emulator-5554")
        #expect(app0.fits(right))
        #expect(app0.isPinned(to: right))
        #expect(!app0.fits(other))
        // and the choice of an app for a device takes it for the one it is on
        #expect(try AppToolsSelection.choose([app0], device: right, reference: nil).id == app0.id)
        #expect(throws: MCPToolError.self) { try AppToolsSelection.choose([app0], device: other, reference: nil) }
    }

    @Test func anEmulatorWithAPortIsKnownByItsSerialToo() {
        var app = AppToolsApp(id: "a", name: "n", platform: "android", runtime: nil, udid: nil, avd: nil, serial: "emulator-5556", boundDeviceId: nil, tools: [], connectedAt: Date())
        let device = Device(id: "Whatever", name: "x", platform: .android, osVersion: "15", state: .running, serial: "emulator-5556")
        #expect(app.fits(device) && app.isPinned(to: device))
        app.serial = "emulator-5554"
        #expect(!app.fits(device))
    }

    @Test func anIosAppThatSendsNoUdidIsBoundToItsSimulator() async throws {
        let server = AppToolsServer(peerResolver: FixedPeerResolver(device: .simulator(udid: udid)))
        let port = try await server.listen()
        defer { server.stop() }
        let app = FakeToolsApp(port: port)
        try await app.hello(runtime: "rn")
        _ = await app.receive()
        #expect(await eventually { server.apps().first?.udid == udid })
        // an app that says its simulator keeps it
        let named = FakeToolsApp(port: port)
        try await named.hello(id: "named", name: "named", udid: "MINE")
        _ = await named.receive()
        #expect(await eventually { server.apps().count == 2 })
        try await Task.sleep(for: .milliseconds(200))
        #expect(server.apps().first { $0.name == "named" }?.udid == "MINE")
    }
}

// MARK: What agent-bridge's own clients send

/// The frames of the published agent-bridge runtime (React Native, web, Swift, Kotlin): its hello carries `loadId`, `installId`, `openId`
/// and `origin`, its results carry `from`, `ms`, `loadId` and, for the JS runtime, `pending`, `journal` and `journalData` (the undo
/// journal of `bridge.restore`), and it sends a `toolsChanged` after a call that changed its tools.
@Suite("App tools: clients of agent-bridge", .serialized)
struct AppToolsClientCompatibilityTests {
    @Test func helloOfTheReactNativeRuntimeIsAccepted() async throws {
        let server = AppToolsServer()
        let port = try await server.listen()
        defer { server.stop() }
        let app = FakeToolsApp(port: port)
        try await app.send(["type": "hello", "protocolVersion": 1,
                            "device": ["deviceId": "rn-1", "installId": "install-9", "loadId": "load-a", "name": "my-app", "platform": "ios",
                                       "runtime": "rn", "protocol": 1, "tools": [["name": "router.navigate", "description": "go"], ["name": "screen.snapshot"]]]])
        #expect(await app.receive() == ["type": "welcome", "protocolVersion": 1])
        #expect(await eventually { server.apps().count == 1 })
        #expect(server.apps()[0].runtime == "rn")
        #expect(server.apps()[0].tools.map(\.name) == ["router.navigate", "screen.snapshot"])
    }

    @Test func helloOfAWebPageIsAcceptedWithItsOriginAndOpenId() async throws {
        let server = AppToolsServer()
        let port = try await server.listen()
        defer { server.stop() }
        let page = FakeToolsApp(port: port, origin: "http://localhost:3000")
        try await page.send(["type": "hello", "protocolVersion": 1,
                             "device": ["deviceId": "web-1", "name": "site", "platform": "web", "runtime": "web", "protocol": 1,
                                        "origin": "http://localhost:3000", "openId": "open-1", "loadId": "l", "tools": []]])
        #expect(await page.receive()?["type"] == "welcome")
        #expect(server.apps().first?.platform != "ios")
    }

    @Test func resultsWithTheJournalOfTheRuntimeAreAnswers() async throws {
        let server = AppToolsServer()
        let port = try await server.listen()
        defer { server.stop() }
        let app = FakeToolsApp(port: port)
        try await app.hello(runtime: "rn")
        _ = await app.receive()
        let outcome = Task { try await server.call(appId: "d1", tool: "settings.set", args: ["theme", "dark"]) }
        let call = await app.receive()
        // Deckhand sends no journalAck or journalKey: only a session of agent-bridge's own CLI does
        #expect(call?["journalAck"] == nil)
        #expect(call?["journalKey"] == nil)
        try await app.send(["type": "result", "id": .string(call?["id"]?.string ?? ""), "from": "d1", "ok": true, "value": "set", "ms": 1.5,
                            "loadId": "load-a", "pending": ["settings"], "journal": 3, "journalData": ["settings": ["theme": "light"]]])
        // and tells its tools again after a call, as the runtime does when they changed
        try await app.send(["type": "toolsChanged", "tools": [["name": "settings.set"], ["name": "bridge.restore"]]])
        let result = try await outcome.value
        #expect(result.value == "set")
        #expect(result.milliseconds == 1.5)
        #expect(await eventually { server.apps().first?.tools.map(\.name) == ["settings.set", "bridge.restore"] })
    }

    @Test func aFailedResultOfTheRuntimeCarriesItsLogs() async throws {
        let server = AppToolsServer()
        let port = try await server.listen()
        defer { server.stop() }
        let app = FakeToolsApp(port: port)
        try await app.hello()
        _ = await app.receive()
        let outcome = Task { try await server.call(appId: "d1", tool: "fail") }
        let call = await app.receive()
        try await app.send(["type": "result", "id": .string(call?["id"]?.string ?? ""), "from": "d1", "ok": false, "error": "nope", "ms": 0.4,
                            "logs": [["level": "error", "message": "boom", "at": 1_700_000_000_000]]])
        await #expect(throws: AppToolsError.failedWithLogs("nope", [["level": "error", "message": "boom", "at": 1_700_000_000_000]])) {
            try await outcome.value
        }
    }

    @Test func aReloadedAppReplacesTheOldOneOfTheSamePin() async throws {
        let server = AppToolsServer(replacementWait: 0.3)
        let port = try await server.listen()
        defer { server.stop() }
        let before = FakeToolsApp(port: port)
        try await before.hello(id: "bridge-start-1", name: "my-app", runtime: "rn")
        _ = await before.receive()
        // a reload makes a new bridge start (a new deviceId); the old socket may linger without answering
        let after = FakeToolsApp(port: port)
        try await after.hello(id: "bridge-start-2", name: "my-app", runtime: "rn")
        _ = await after.receive()
        #expect(await eventually { server.apps().map(\.id) == ["bridge-start-2"] })
    }

    @Test func aPictureOfTheRuntimeIsSavedAsAnImage() {
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 0]).base64EncodedString()
        let split = AppToolsImage.split(["image": .string("data:image/png;base64," + png), "width": 1])
        #expect(split?.mimeType == "image/png")
        #expect(split?.rest == ["width": 1])
    }
}

// MARK: Whether the port is forwarded to an Android device

@Suite("App tools forwarding")
struct AppToolsForwardingTests {
    private let emulator = Device(id: "Pixel_8", name: "Pixel 8", platform: .android, osVersion: "15", state: .running, serial: "emulator-5554")
    private let phone = Device(id: "R5CT123", name: "Galaxy", platform: .android, osVersion: "15", state: .running, serial: "R5CT123", isPhysical: true)

    @Test func aDeviceIsKeptByItsAvdOrItsSerial() {
        #expect(AppToolsForwarding.key(for: emulator) == "Pixel_8")
        #expect(AppToolsForwarding.key(for: phone) == "R5CT123")
        // the serial of an emulator changes between boots, its AVD does not
        let rebooted = Device(id: "Pixel_8", name: "Pixel 8", platform: .android, osVersion: "15", state: .running, serial: "emulator-5560")
        #expect(AppToolsForwarding.key(for: rebooted) == AppToolsForwarding.key(for: emulator))
    }

    @Test func aDeviceFollowsTheGlobalSettingUnlessItSaysOtherwise() {
        #expect(AppToolsForwarding.effective(mode: .followGlobal, global: true))
        #expect(!AppToolsForwarding.effective(mode: .followGlobal, global: false))
        #expect(AppToolsForwarding.effective(mode: .on, global: false))
        #expect(!AppToolsForwarding.effective(mode: .off, global: true))
    }

    @Test func theChoicesAreKeptByDeviceAndFollowingIsTheAbsenceOfAKey() {
        var stored: [String: String] = [:]
        #expect(AppToolsForwarding.mode(for: emulator, in: stored) == .followGlobal)
        stored = AppToolsForwarding.setting(.off, for: emulator, in: stored)
        stored = AppToolsForwarding.setting(.on, for: phone, in: stored)
        #expect(stored == ["Pixel_8": "off", "R5CT123": "on"])
        #expect(AppToolsForwarding.mode(for: emulator, in: stored) == .off)
        #expect(AppToolsForwarding.mode(for: phone, in: stored) == .on)
        #expect(AppToolsForwarding.setting(.followGlobal, for: emulator, in: stored) == ["R5CT123": "on"])
        // a value that is not a mode is read as the default
        #expect(AppToolsForwarding.mode(for: emulator, in: ["Pixel_8": "maybe"]) == .followGlobal)
    }
}
