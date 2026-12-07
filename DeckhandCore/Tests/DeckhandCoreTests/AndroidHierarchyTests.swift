import Foundation
import Testing
@testable import DeckhandCore

/// The reader on a device, played by the test: it says `ready` or why not, and answers each `dump` with what it was given.
private final class FakeLink: HierarchyLink, @unchecked Sendable {
    private let queue = LineQueue()
    private let lock = NSLock()
    private var answers: [[String]]
    private(set) var sent: [String] = []
    private(set) var isClosed = false

    init(first: String?, answers: [[String]] = []) {
        self.answers = answers
        if let first { queue.push(first) }
    }

    func send(_ line: String) async throws {
        let rows = lock.withLock { () -> [String]? in
            sent.append(line)
            return line == "dump" && !answers.isEmpty ? answers.removeFirst() : nil
        }
        for row in rows ?? [] { queue.push(row) }
        if rows != nil { queue.push("---END---") }
    }

    func readLine() async throws -> String? { await queue.next() }

    func close() async {
        lock.withLock { isClosed = true }
        queue.finish()
    }
}

private let adb = "/sdk/platform-tools/adb"
private let serial = "emulator-5554"
private let phone = Device(id: "Pixel_8", name: "Pixel_8", platform: .android, osVersion: "API 37", state: .running, serial: serial)

private let screenXML = """
    <?xml version='1.0' encoding='UTF-8' standalone='yes' ?><hierarchy rotation="0">\
    <node text="" resource-id="" class="android.widget.FrameLayout" package="com.app" content-desc="" clickable="false" scrollable="false" bounds="[0,0][1080,2400]">\
    <node text="Journal" resource-id="" class="android.widget.TextView" package="com.app" content-desc="" clickable="false" scrollable="false" bounds="[100,1087][248,1146]" />\
    </node></hierarchy>
    """

@Suite("Android screen reader")
struct AndroidHierarchyTests {
    /// An archive like the one the app carries, with or without the reader in it.
    private func archive(withReader: Bool = true) throws -> (inspector: AndroidInspector, directory: String) {
        let directory = NSTemporaryDirectory() + "dh-hierarchy-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: directory + "/stage", withIntermediateDirectories: true)
        try Data("dex".utf8).write(to: URL(fileURLWithPath: directory + "/stage/inspector.dex"))
        if withReader { try Data("reader".utf8).write(to: URL(fileURLWithPath: directory + "/stage/hierarchy.dex")) }
        let zip = directory + "/inspector.zip"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-c", "-k", directory + "/stage", zip]
        try process.run()
        process.waitUntilExit()
        return (AndroidInspector(supportDirectory: directory + "/support", bundled: { zip }, locateSDK: { AndroidSDK(root: "/sdk") }), directory)
    }

    private func makeReader(_ runner: MockShellRunner, link: FakeLink, withReader: Bool = true,
                        arguments: Locked<[String]> = Locked([])) throws -> AndroidHierarchy {
        AndroidHierarchy(archive: try archive(withReader: withReader).inspector, runner: runner, locateSDK: { AndroidSDK(root: "/sdk") },
                         connect: { _, command in
                             arguments.value = command
                             return link
                         })
    }

    @Test("the reader is pushed to the device, started with the tool's classes, and answers with the tree")
    func starts() async throws {
        let runner = MockShellRunner()
        let link = FakeLink(first: "ready", answers: [[screenXML]])
        let command = Locked<[String]>([])
        let reader = try makeReader(runner, link: link, arguments: command)
        #expect(!reader.isRunning(phone))
        try await reader.start(phone)
        #expect(reader.isRunning(phone))
        #expect(runner.commands.contains { $0.hasPrefix("\(adb) -s \(serial) push ") && $0.contains("hierarchy.dex /data/local/tmp/deckhand-hierarchy-") })
        #expect(command.value.prefix(3) == ["-s", serial, "shell"])
        #expect(command.value.last?.contains("app_process /system/bin com.deckhand.hierarchy.Server") == true)
        #expect(command.value.last?.contains("/system/framework/uiautomator.jar") == true)
        let xml = try await reader.dump(phone)
        #expect(UIAutomatorParser.parse(xml)?.elements.first?.label == "Journal")
        #expect(link.sent == ["dump"])
        reader.stop(phone)
        #expect(!reader.isRunning(phone))
        try await Task.sleep(for: .milliseconds(50))
        #expect(link.isClosed)
    }

    @Test("a reader that could not start says why, and is not kept")
    func failing() async throws {
        let link = FakeLink(first: "failed ClassNotFoundException: com.android.uiautomator.core.UiAutomationShellWrapper")
        let reader = try makeReader(MockShellRunner(), link: link)
        await #expect(throws: HierarchyError.failed("ClassNotFoundException: com.android.uiautomator.core.UiAutomationShellWrapper")) {
            try await reader.start(phone)
        }
        #expect(!reader.isRunning(phone))
        #expect(link.isClosed)
    }

    @Test("a reader that ends before it is ready, and an archive without it, are said")
    func ending() async throws {
        let ended = FakeLink(first: nil)
        let reader = try makeReader(MockShellRunner(), link: ended)
        Task {
            try await Task.sleep(for: .milliseconds(50))
            await ended.close()
        }
        await #expect(throws: HierarchyError.failed("the screen reader ended before it was ready")) { try await reader.start(phone) }
        #expect(!reader.isRunning(phone))
        let without = try makeReader(MockShellRunner(), link: FakeLink(first: "ready"), withReader: false)
        await #expect(throws: HierarchyError.notBuilt) { try await without.start(phone) }
    }

    @Test("a screen that was not there for a moment is asked for again, and a reader that did not answer is given up")
    func errors() async throws {
        let link = FakeLink(first: "ready", answers: [["error no window is in front"], [screenXML]])
        let reader = try makeReader(MockShellRunner(), link: link)
        try await reader.start(phone)
        await #expect(throws: HierarchyError.noScreen("no window is in front")) { try await reader.dump(phone) }
        #expect(reader.isRunning(phone))
        #expect(UIAutomatorParser.parse(try await reader.dump(phone))?.elements.first?.label == "Journal")
        // nothing more comes: the reader has ended
        await link.close()
        await #expect(throws: HierarchyError.self) { try await reader.dump(phone) }
        #expect(!reader.isRunning(phone))
        await #expect(throws: HierarchyError.self) { try await reader.dump(phone) }
    }

    @Test("the fast tree is the reader's and nothing else")
    func fastTree() async throws {
        let runner = MockShellRunner()
        let reader = try makeReader(runner, link: FakeLink(first: "ready", answers: [[screenXML], ["error no window is in front"]]))
        let screen = DeviceScreen(runner: runner, reader: reader, locateSDK: { AndroidSDK(root: "/sdk") })
        #expect(await screen.fastTree(phone) == nil)   // no reader runs
        try await reader.start(phone)
        #expect(await screen.fastTree(phone)?.elements.first?.label == "Journal")
        #expect(screen.geometry.size(of: phone) == ScreenSize(width: 1080, height: 2400))
        #expect(await screen.fastTree(phone) == nil)   // nothing to read for a moment
        #expect(runner.commands.allSatisfy { !$0.contains("uiautomator dump") })
    }

    @Test("a screen is read through the reader when it runs, and not with uiautomator")
    func screenUsesReader() async throws {
        let runner = MockShellRunner()
        let reader = try makeReader(runner, link: FakeLink(first: "ready", answers: [[screenXML], ["not a tree"]]))
        let screen = DeviceScreen(runner: runner, reader: reader, locateSDK: { AndroidSDK(root: "/sdk") })
        let dump = "\(adb) -s \(serial) shell \(DeviceScreen.androidDumpCommand)"
        runner.responses[dump] = .success(screenXML.replacingOccurrences(of: "Journal", with: "Slow"))
        // not running: the slow way
        #expect(try await screen.tree(phone).elements.first?.label == "Slow")
        try await reader.start(phone)
        runner.responses[dump] = .success(screenXML.replacingOccurrences(of: "Journal", with: "Slow"))
        let before = runner.commands.filter { $0 == dump }.count
        #expect(try await screen.tree(phone).elements.first?.label == "Journal")
        #expect(runner.commands.filter { $0 == dump }.count == before)
        // an answer that is not a tree is read the slow way
        #expect(try await screen.tree(phone).elements.first?.label == "Slow")
    }

    @Test("with a menu open the dump may be the menu's alone: the screen is the display, which the device says")
    func displaySize() async throws {
        #expect(DeviceScreen.parseWMSize("Physical size: 1080x2400\n") == ScreenSize(width: 1080, height: 2400))
        #expect(DeviceScreen.parseWMSize("Physical size: 1080x2400\nOverride size: 720x1600\n") == ScreenSize(width: 720, height: 1600))
        #expect(DeviceScreen.parseWMSize("nothing") == nil)
        let menu = screenXML.replacingOccurrences(of: "[0,0][1080,2400]", with: "[0,0][1080,1400]")
            .replacingOccurrences(of: #"<hierarchy rotation="0">"#, with: #"<hierarchy rotation="0">"#)
        let runner = MockShellRunner()
        runner.responses["\(adb) -s \(serial) shell \(DeviceScreen.androidDumpCommand)"] = .success(menu)
        runner.responses["\(adb) -s \(serial) shell wm size"] = .success("Physical size: 1080x2400\n")
        let screen = DeviceScreen(runner: runner, locateSDK: { AndroidSDK(root: "/sdk") })
        #expect(try await screen.tree(phone).size == ScreenSize(width: 1080, height: 2400))
        // turned on its side the display is the other way round
        let sideways = menu.replacingOccurrences(of: #"rotation="0""#, with: #"rotation="1""#)
        runner.responses["\(adb) -s \(serial) shell \(DeviceScreen.androidDumpCommand)"] = .success(sideways)
        #expect(try await screen.tree(phone).size == ScreenSize(width: 2400, height: 1080))
        // and a reader that says it is believed
        let sized = menu.replacingOccurrences(of: #"<hierarchy rotation="0">"#, with: #"<hierarchy rotation="0" width="1080" height="2400">"#)
        #expect(UIAutomatorParser.parse(sized)?.size == ScreenSize(width: 1080, height: 2400))
    }

    @Test("lines are waited for, and a wait that is cancelled ends with nothing")
    func lines() async {
        let queue = LineQueue()
        queue.push("a")
        #expect(await queue.next() == "a")
        let waiting = Task { await queue.next() }
        try? await Task.sleep(for: .milliseconds(20))
        queue.push("b")
        #expect(await waiting.value == "b")
        let cancelled = Task { await queue.next() }
        try? await Task.sleep(for: .milliseconds(20))
        cancelled.cancel()
        #expect(await cancelled.value == nil)
        queue.finish()
        #expect(await queue.next() == nil)
    }
}

/// A value two sides touch.
final class Locked<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}
