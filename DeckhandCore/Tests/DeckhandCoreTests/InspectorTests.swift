import Darwin
import Foundation
import Testing
@testable import DeckhandCore

/// An app's inspector library, played by the test: it connects to the server and answers with what it is given.
private final class FakeApp: @unchecked Sendable {
    let channel: SocketChannel
    let reader: ByteReader

    init(path: String, udid: String, name: String = "Docs", active: Bool = true) throws {
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8CString)
        withUnsafeMutablePointer(to: &address.sun_path) {
            $0.withMemoryRebound(to: CChar.self, capacity: bytes.count) { pointer in
                for (index, byte) in bytes.enumerated() { pointer[index] = byte }
            }
        }
        let status = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard status == 0 else { throw InspectorError.bind("fake app could not connect") }
        channel = SocketChannel(descriptor: descriptor)
        reader = ByteReader(channel)
        try send(["t": "hello", "version": 1, "pid": 4242, "bundle": "com.example.docs", "name": .string(name),
                  "udid": .string(udid), "active": .bool(active)])
    }

    func send(_ message: JSONValue) throws {
        var data = try JSONEncoder.sorted.encode(message)
        data.append(0x0a)
        try channel.write(data)
    }

    /// The next request the server sent.
    func nextRequest() throws -> JSONValue {
        let line = try #require(try reader.readLine())
        return try JSONDecoder().decode(JSONValue.self, from: line)
    }

    func close() { channel.close() }
}

private func socketPath() -> String { "/tmp/dh-test-\(UUID().uuidString.prefix(8)).sock" }

private func waitFor(_ condition: @Sendable () -> Bool) async {
    for _ in 0..<300 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
}

@Suite("Inspector server")
struct InspectorServerTests {
    @Test("an app that says hello is listed under its simulator")
    func hello() async throws {
        let server = InspectorServer(path: socketPath())
        try server.start()
        defer { server.stop() }
        let app = try FakeApp(path: server.path, udid: "SIM-1", name: "Docs")
        defer { app.close() }
        await waitFor { !server.apps(udid: "SIM-1").isEmpty }
        let listed = try #require(server.apps(udid: "SIM-1").first)
        #expect(listed.name == "Docs")
        #expect(listed.bundleId == "com.example.docs")
        #expect(listed.pid == 4242)
        #expect(listed.isActive)
        #expect(server.apps(udid: "SIM-2").isEmpty)
    }

    @Test("the socket is private to the user")
    func permissions() throws {
        let server = InspectorServer(path: socketPath())
        try server.start()
        defer { server.stop() }
        var info = stat()
        #expect(stat(server.path, &info) == 0)
        #expect(info.st_mode & 0o777 == 0o600)
    }

    @Test("a request goes to the app and its answer comes back")
    func request() async throws {
        let server = InspectorServer(path: socketPath())
        try server.start()
        defer { server.stop() }
        let app = try FakeApp(path: server.path, udid: "SIM-1")
        defer { app.close() }
        await waitFor { !server.apps(udid: "SIM-1").isEmpty }
        let answer = Task { try await server.request(udid: "SIM-1", op: "set", ["ref": "0xabc", "key": "hidden", "value": true]) }
        let received = try app.nextRequest()
        #expect(received["t"] == "req")
        #expect(received["op"] == "set")
        #expect(received["ref"] == "0xabc")
        #expect(received["value"] == true)
        try app.send(["t": "res", "id": received["id"] ?? .null, "ok": true, "props": []])
        let result = try await answer.value
        #expect(result["props"] == [])
    }

    @Test("an app that refuses has its message passed on")
    func refusal() async throws {
        let server = InspectorServer(path: socketPath())
        try server.start()
        defer { server.stop() }
        let app = try FakeApp(path: server.path, udid: "SIM-1")
        defer { app.close() }
        await waitFor { !server.apps(udid: "SIM-1").isEmpty }
        let answer = Task { try await server.request(udid: "SIM-1", op: "props", ["ref": "0x1"]) }
        let received = try app.nextRequest()
        try app.send(["t": "res", "id": received["id"] ?? .null, "ok": false, "error": "That view is gone"])
        await #expect(throws: InspectorError.app("That view is gone")) { try await answer.value }
    }

    @Test("no app, a silent app and an app that leaves are told apart")
    func failures() async throws {
        let server = InspectorServer(path: socketPath())
        try server.start()
        defer { server.stop() }
        await #expect(throws: InspectorError.noApp) { try await server.request(udid: "SIM-1", op: "tree") }
        let app = try FakeApp(path: server.path, udid: "SIM-1")
        await waitFor { !server.apps(udid: "SIM-1").isEmpty }
        await #expect(throws: InspectorError.timeout) {
            try await server.request(udid: "SIM-1", op: "tree", timeout: .milliseconds(80))
        }
        let pending = Task { try await server.request(udid: "SIM-1", op: "tree") }
        _ = try app.nextRequest()
        _ = try app.nextRequest()
        app.close()
        await #expect(throws: InspectorError.disconnected) { try await pending.value }
        await waitFor { server.apps(udid: "SIM-1").isEmpty }
        #expect(server.apps(udid: "SIM-1").isEmpty)
    }

    @Test("an app in the background is not asked: the app in front without the inspector gets none")
    func backgroundIsNotAsked() async throws {
        let server = InspectorServer(path: socketPath())
        try server.start()
        defer { server.stop() }
        let background = try FakeApp(path: server.path, udid: "SIM-1", name: "RN", active: false)
        defer { background.close() }
        await waitFor { !server.apps(udid: "SIM-1").isEmpty }
        await #expect(throws: InspectorError.noApp) { try await server.request(udid: "SIM-1", op: "tree") }
        // it comes to the front: now it answers
        try background.send(["t": "active", "active": true])
        await waitFor { server.apps(udid: "SIM-1").first?.isActive == true }
        let answer = Task { try await server.request(udid: "SIM-1", op: "tree") }
        let received = try background.nextRequest()
        try background.send(["t": "res", "id": received["id"] ?? .null, "ok": true, "windows": []])
        _ = try await answer.value
        // and goes to the back again
        try background.send(["t": "active", "active": false])
        await waitFor { server.apps(udid: "SIM-1").first?.isActive == false }
        await #expect(throws: InspectorError.noApp) { try await server.request(udid: "SIM-1", op: "tree") }
    }

    @Test("putting everything back reaches every app, in front or not")
    func resetReachesAll() async throws {
        let server = InspectorServer(path: socketPath())
        try server.start()
        defer { server.stop() }
        let first = try FakeApp(path: server.path, udid: "SIM-1", name: "A", active: false)
        let second = try FakeApp(path: server.path, udid: "SIM-1", name: "B", active: true)
        defer { first.close(); second.close() }
        await waitFor { server.apps(udid: "SIM-1").count == 2 }
        let done = Task { try await server.requestAll(udid: "SIM-1", op: "reset") }
        for app in [first, second] {
            let received = try app.nextRequest()
            #expect(received["op"] == "reset")
            try app.send(["t": "res", "id": received["id"] ?? .null, "ok": true])
        }
        try await done.value
    }

    @Test("the app in front is the one asked, and is listed first")
    func front() async throws {
        let server = InspectorServer(path: socketPath())
        try server.start()
        defer { server.stop() }
        let first = try FakeApp(path: server.path, udid: "SIM-1", name: "Front", active: true)
        defer { first.close() }
        await waitFor { server.apps(udid: "SIM-1").count == 1 }
        let second = try FakeApp(path: server.path, udid: "SIM-1", name: "Back", active: false)
        defer { second.close() }
        await waitFor { server.apps(udid: "SIM-1").count == 2 }
        #expect(server.apps(udid: "SIM-1").map(\.name) == ["Front", "Back"])
        try second.send(["t": "active", "active": true])
        try first.send(["t": "active", "active": false])
        await waitFor { server.apps(udid: "SIM-1").first?.name == "Back" }
        #expect(server.apps(udid: "SIM-1").first?.name == "Back")
    }
}

@Suite("Inspector tree")
struct InspectorTreeTests {
    private let answer: JSONValue = [
        "screen": ["w": 100, "h": 200, "scale": 3],
        "windows": [
            ["ref": "0x1", "class": "UIWindow", "frame": [0, 0, 100, 200], "hidden": false, "alpha": 1, "traits": [], "children": [
                ["ref": "0x2", "class": "SwiftUI.ListCollectionViewCell", "frame": [10, 20, 80, 40], "hidden": false, "alpha": 1,
                 "id": "row", "label": "Inbox", "traits": ["clips"], "children": [
                    ["ref": "0x3", "class": "UILabel", "frame": [12, 22, 30, 10], "hidden": true, "alpha": 1,
                     "traits": ["disabled"], "children": []]]],
                ["ref": "0x4", "class": "UIView", "frame": [0, 0, 5, 5], "hidden": false, "alpha": 0, "traits": [], "children": []]]]
        ]
    ]

    @Test("views keep their classes and addresses, in pixels, with ids that are paths")
    func parsing() throws {
        let tree = try #require(InspectorTreeParser.parse(answer, app: "Docs"))
        #expect(tree.app == "Docs")
        #expect(tree.source == .viewHierarchy)
        #expect(tree.size == ScreenSize(width: 300, height: 600))
        #expect(tree.count == 4)
        let cell = try #require(tree.node(id: "0.0"))
        #expect(cell.className == "SwiftUI.ListCollectionViewCell")
        #expect(cell.shortName == "ListCollectionViewCell")
        #expect(cell.ref == "0x2")
        #expect(cell.identifier == "row")
        #expect(cell.label == "Inbox")
        #expect((cell.x, cell.y, cell.width, cell.height) == (30, 60, 240, 120))
    }

    @Test("hidden and transparent views are not shown, nor what is in a hidden one")
    func visibility() throws {
        let tree = try #require(InspectorTreeParser.parse(answer, app: nil))
        let label = try #require(tree.node(id: "0.0.0"))
        #expect(label.visibility == .invisible)
        #expect(!label.enabled)
        #expect(tree.node(id: "0.1")?.isShown == false)
        #expect(tree.hit(x: 40, y: 70)?.id == "0.0")
    }

    @Test("frames that are infinite, NaN or enormous do not stop the parser")
    func extremes() throws {
        let big: JSONValue = [
            "screen": ["w": 100, "h": 100, "scale": 2],
            "windows": [["ref": "0x1", "class": "UIWindow", "frame": [0, 0, 100, 100], "hidden": false, "alpha": 1, "traits": [], "children": [
                ["ref": "0x2", "class": "UIView", "frame": [.double(-1.0e38), .double(1.0e30), 5, 5],
                 "hidden": false, "alpha": 1, "traits": [], "children": []]]]]
        ]
        let tree = try #require(InspectorTreeParser.parse(big, app: nil))
        let view = try #require(tree.node(id: "0.0"))
        #expect(view.x == -10_000_000)
        #expect(view.y == 10_000_000)
        #expect(Int(pixels: .nan) == 0)
        #expect(Int(pixels: .infinity) == 0)
    }

    @Test("a mangled Swift class is read back and shortened")
    func demangling() {
        let hosting = ViewNode(id: "0", className: "_TtGC7SwiftUI14_UIHostingViewVS_7AnyView_", x: 0, y: 0, width: 1, height: 1)
        #expect(hosting.readableClass == "SwiftUI._UIHostingView<SwiftUI.AnyView>")
        #expect(hosting.shortName == "_UIHostingView")
        let plain = ViewNode(id: "1", className: "UITransitionView", x: 0, y: 0, width: 1, height: 1)
        #expect(plain.readableClass == "UITransitionView")
        #expect(plain.shortName == "UITransitionView")
        let android = ViewNode(id: "2", className: "androidx.compose.ui.platform.ComposeView", x: 0, y: 0, width: 1, height: 1)
        #expect(android.shortName == "ComposeView")
        let cell = ViewNode(id: "3", className: "SwiftUI.ListCollectionViewCell", x: 0, y: 0, width: 1, height: 1)
        #expect(cell.shortName == "ListCollectionViewCell")
    }

    @Test("an answer without windows is not a tree")
    func empty() {
        #expect(InspectorTreeParser.parse(["screen": ["w": 1, "h": 1], "windows": []], app: nil) == nil)
        #expect(InspectorTreeParser.parse([:], app: nil) == nil)
    }

    @Test("properties come with their kind, range and whether they were changed")
    func properties() {
        let list = ViewProperty.parse([
            "props": [
                ["key": "alpha", "title": "Alpha", "group": "Visibility", "type": "number", "value": 0.5, "readonly": false,
                 "min": 0, "max": 1, "step": 0.05, "edited": true],
                ["key": "class", "title": "Class", "group": "Identity", "type": "info", "value": "UILabel", "readonly": true],
                ["key": "odd", "title": "Odd", "type": "mystery", "value": 1]
            ]
        ])
        #expect(list.map(\.key) == ["alpha", "class"])
        #expect(list[0].kind == .number)
        #expect(list[0].edited)
        #expect((list[0].minimum, list[0].maximum, list[0].step) == (0, 1, 0.05))
        #expect(list[1].readOnly)
    }
}

@Suite("Finding the app in front")
struct ForegroundAppTests {
    @Test("the process of an accessibility tree names the app whatever its localized name is")
    func processOfATree() throws {
        let json = """
            {"role":"AXApplication","label":"OSS Docs Scanneur","nodeId":"ax1:1eb213bb-a1d3-4af1-a605-811c95037a68:4635:1796476179-278305:e61cb8e7",
             "frame":{"x":0,"y":0,"width":402,"height":874},
             "screen":{"width":402,"height":874,"target":{"pixelSize":{"width":1206,"height":2622}}},"children":[]}
            """
        let tree = try #require(BaguetteTreeParser.parseTree(json))
        #expect(tree.processId == 4635)
        #expect(tree.app == "OSS Docs Scanneur")
    }

    @Test("launchctl's list gives the bundle id of a process")
    func bundleId() {
        let listing = """
            PID\tStatus\tLabel
            4635\t0\tUIKitApplication:com.akylas.documentscanner[4a3f][rb-legacy]
            4701\t0\tUIKitApplication:com.apple.Preferences[1111][rb-legacy]
            -\t0\tcom.apple.backboardd
            4800\t0\tcom.apple.mobilesafari
            """
        #expect(SimulatorProcesses.bundleId(ofProcess: 4635, in: listing) == "com.akylas.documentscanner")
        #expect(SimulatorProcesses.bundleId(ofProcess: 4701, in: listing) == "com.apple.Preferences")
        #expect(SimulatorProcesses.bundleId(ofProcess: 4800, in: listing) == nil)
        #expect(SimulatorProcesses.bundleId(ofProcess: 1, in: listing) == nil)
    }
}

@Suite("Inspector library")
struct InspectorDylibTests {
    @Test("the library is copied to a path of its own for each version")
    func install() throws {
        let directory = NSTemporaryDirectory() + "dh-inspector-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let source = directory + "/source.dylib"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        try Data("one".utf8).write(to: URL(fileURLWithPath: source))
        let dylib = InspectorDylib(supportDirectory: directory + "/support", bundled: { source })
        let first = try dylib.install()
        #expect(first.hasSuffix("/DeckhandInspector.dylib"))
        #expect(try Data(contentsOf: URL(fileURLWithPath: first)) == Data("one".utf8))
        #expect(try dylib.install() == first)
        try Data("two".utf8).write(to: URL(fileURLWithPath: source))
        let second = try dylib.install()
        #expect(second != first)
        #expect(try Data(contentsOf: URL(fileURLWithPath: first)) == Data("one".utf8))
    }

    @Test("a zipped library is unpacked first")
    func zipped() throws {
        let directory = NSTemporaryDirectory() + "dh-inspector-zip-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: directory) }
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        try Data("library".utf8).write(to: URL(fileURLWithPath: directory + "/DeckhandInspector.dylib"))
        let archive = directory + "/DeckhandInspector.zip"
        let zip = Process()
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        zip.arguments = ["-c", "-k", directory + "/DeckhandInspector.dylib", archive]
        try zip.run()
        zip.waitUntilExit()
        let installed = try InspectorDylib(supportDirectory: directory + "/support", bundled: { archive }).install()
        #expect(try Data(contentsOf: URL(fileURLWithPath: installed)) == Data("library".utf8))
        #expect(installed.hasSuffix("/DeckhandInspector.dylib"))
    }

    @Test("a build without the library says how to make it")
    func missing() {
        let dylib = InspectorDylib(bundled: { nil })
        #expect(!dylib.isAvailable)
        #expect(throws: InspectorDylibError.notBuilt) { try dylib.install() }
        #expect(InspectorDylibError.notBuilt.description.contains("DeckhandInspector/build.sh"))
    }
}

private final class StubEditor: ViewEditing, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: JSONValue] = ["hidden": false, "alpha": 1]
    private(set) var resets: [String?] = []

    private func props() -> [ViewProperty] {
        [ViewProperty(key: "hidden", title: "Hidden", group: "Visibility", kind: .bool, value: values["hidden"] ?? .null),
         ViewProperty(key: "alpha", title: "Alpha", group: "Visibility", kind: .number, value: values["alpha"] ?? .null)]
    }

    func properties(of node: ViewNode, on device: Device) async throws -> [ViewProperty] { lock.withLock { props() } }

    func set(_ key: String, to value: JSONValue, on node: ViewNode, device: Device) async throws -> [ViewProperty] {
        if key == "nope" { throw InspectorError.app("This view has no property “nope” to change") }
        return lock.withLock {
            values[key] = value
            return props()
        }
    }

    func reset(_ node: ViewNode?, on device: Device) async throws {
        lock.withLock {
            resets.append(node?.ref)
            values = ["hidden": false, "alpha": 1]
        }
    }
}

@MainActor
@Suite("Picking and cycling")
struct CyclingTests {
    @Test("clicking the same place again picks the view beneath, round the stack")
    func cycles() async {
        let tree = ViewTree(size: ScreenSize(width: 100, height: 100), source: .viewHierarchy, roots: [
            ViewNode(id: "0", className: "Window", x: 0, y: 0, width: 100, height: 100, children: [
                ViewNode(id: "0.0", className: "Card", x: 0, y: 0, width: 80, height: 80, children: [
                    ViewNode(id: "0.0.0", className: "Label", x: 10, y: 10, width: 20, height: 20)])])])
        let model = ViewInspectorViewModel(interval: .seconds(60)) { _ in tree }
        model.follow(Device(id: "S", name: "S", platform: .ios, osVersion: "27", state: .running))
        for _ in 0..<200 where model.tree == nil { try? await Task.sleep(for: .milliseconds(10)) }
        model.select(atX: 15, y: 15)
        #expect(model.selectedId == "0.0.0")
        model.select(atX: 16, y: 14)
        #expect(model.selectedId == "0.0")
        model.select(atX: 15, y: 15)
        #expect(model.selectedId == "0")
        model.select(atX: 15, y: 15)
        #expect(model.selectedId == "0.0.0")
        // another place starts again from the top
        model.select(atX: 70, y: 70)
        #expect(model.selectedId == "0.0")
        model.stop()
    }
}

@MainActor
@Suite("Editing views")
struct ViewEditingTests {
    private let phone = Device(id: "SIM-1", name: "iPhone", platform: .ios, osVersion: "iOS 27", state: .running)
    private let tree = ViewTree(size: ScreenSize(width: 100, height: 100), source: .viewHierarchy, roots: [
        ViewNode(id: "0", className: "UIWindow", x: 0, y: 0, width: 100, height: 100, children: [
            ViewNode(id: "0.0", className: "UILabel", x: 0, y: 0, width: 50, height: 50, ref: "0xa")], ref: "0x0")
    ])

    private func model(_ editor: StubEditor? = StubEditor()) async -> ViewInspectorViewModel {
        let tree = tree
        let model = ViewInspectorViewModel(interval: .seconds(60)) { _ in tree }
        model.editor = editor
        model.follow(phone)
        for _ in 0..<200 where model.tree == nil { try? await Task.sleep(for: .milliseconds(10)) }
        return model
    }

    @Test("selecting a view loads its properties")
    func loads() async {
        let model = await model()
        model.selectedId = "0.0"
        for _ in 0..<200 where model.properties.isEmpty { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(model.properties.map(\.key) == ["hidden", "alpha"])
        #expect(model.canEdit)
        model.selectedId = nil
        #expect(model.properties.isEmpty)
        model.stop()
    }

    @Test("a change is sent, shown, and can be put back")
    func changes() async {
        let model = await model()
        model.selectedId = "0.0"
        for _ in 0..<200 where model.properties.isEmpty { try? await Task.sleep(for: .milliseconds(10)) }
        await model.setProperty("hidden", to: true)
        #expect(model.properties.first { $0.key == "hidden" }?.value == true)
        #expect(model.hasChanges)
        await model.reset(all: true)
        #expect(!model.hasChanges)
        #expect(model.properties.first { $0.key == "hidden" }?.value == false)
        model.stop()
    }

    @Test("a refused change says why and changes nothing")
    func refused() async {
        let model = await model()
        model.selectedId = "0.0"
        await model.setProperty("nope", to: 1)
        #expect(model.propertiesError == "This view has no property “nope” to change")
        #expect(!model.hasChanges)
        model.stop()
    }

    @Test("without an editor nothing can be changed")
    func readOnly() async {
        let model = await model(nil)
        model.selectedId = "0.0"
        #expect(!model.canEdit)
        #expect(model.properties.isEmpty)
        model.stop()
    }
}
