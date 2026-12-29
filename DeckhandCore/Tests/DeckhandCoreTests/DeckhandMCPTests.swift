import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import DeckhandCore

private let adb = "/sdk/platform-tools/adb"
private let serial = "emulator-5554"

private struct ChunkStreamer: ByteStreaming {
    let chunks: [Data]
    func stream(_ executable: String, _ arguments: [String]) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { continuation in
            for chunk in chunks { continuation.yield(chunk) }
            continuation.finish()
        }
    }
}

/// One running simulator and one running emulator, behind a mock shell.
@MainActor
private struct Harness {
    let runner = MockShellRunner()
    let mcp: DeckhandMCP
    let server: MCPServer
    let location: LocationViewModel

    init(baguette: String? = nil, streamer: any ByteStreaming = ChunkStreamer(chunks: []), android: Bool = true, inApp: AppToolsServer? = nil) async {
        runner.responses["/usr/bin/xcrun simctl list devices --json"] = .success(
            #"{"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-18-5":[{"udid":"SIM-1","name":"iPhone 16","state":"Booted","isAvailable":true},{"udid":"SIM-2","name":"iPad Air","state":"Shutdown","isAvailable":true}]}}"#)
        runner.responses["\(adb) -s \(serial) emu avd name"] = .success("Pixel_8\r\nOK\r\n")
        if android {
            runner.responses["/sdk/emulator/emulator -list-avds"] = .success("Pixel_8\n")
            runner.responses["\(adb) devices"] = .success("List of devices attached\n\(serial)\tdevice\n")
        } else {
            runner.responses["/sdk/emulator/emulator -list-avds"] = .success("")
            runner.responses["\(adb) devices"] = .success("List of devices attached\n")
        }
        let sdk: @Sendable () -> AndroidSDK? = { AndroidSDK(root: "/sdk") }
        let devices = DeviceListViewModel(runner: runner, locateSDK: sdk)
        let tools = DeviceToolsViewModel(runner: runner, finalizeDelay: .milliseconds(1), captureDirectory: { "/nonexistent-deckhand" },
                                        locateFFmpeg: { "/opt/homebrew/bin/ffmpeg" }, locateSDK: sdk)
        let network = NetworkViewModel(runner: runner, locateSDK: sdk)
        network.radioSettle = .zero
        let camera = VirtualCameraViewModel()
        let library = ApkLibraryViewModel(runner: runner, directory: NSTemporaryDirectory() + "mcp-library-\(UUID().uuidString)",
                                          locateSDK: sdk)
        location = LocationViewModel(store: LocationStore(directory: NSTemporaryDirectory() + "mcp-location-\(UUID().uuidString)"), runner: runner,
                                     fetch: { _ in (Data(), 500) }, debounce: .milliseconds(1), locateSDK: sdk)
        mcp = DeckhandMCP(devices: devices, tools: tools, network: network, camera: camera, apkLibrary: library,
                          inspector: InspectorService(socketDirectory: NSTemporaryDirectory()), flows: FlowRecordingViewModel(), location: location, inApp: inApp, runner: runner, streamer: streamer, locateBaguette: { baguette }, locateSDK: sdk)
        server = mcp.makeServer(version: "test")
        await devices.refresh()
    }

    struct Result {
        let text: String
        let isError: Bool
        let content: [JSONValue]
    }

    func call(_ name: String, _ arguments: [String: JSONValue] = [:]) async throws -> Result {
        let message: JSONValue = ["jsonrpc": "2.0", "id": 1, "method": "tools/call",
                                  "params": ["name": .string(name), "arguments": .object(arguments)]]
        let data = try #require(await server.handle(try JSONEncoder().encode(message)))
        let answer = try JSONDecoder().decode(JSONValue.self, from: data)
        let result = try #require(answer["result"], "no result: \(answer.text)")
        let content = result["content"]?.array ?? []
        return Result(text: content.compactMap { $0["text"]?.string }.joined(separator: "\n"),
                      isError: result["isError"]?.bool ?? false, content: content)
    }
}

private let loginScreen = """
    <?xml version='1.0' encoding='UTF-8' standalone='yes' ?>
    <hierarchy rotation="0">
      <node index="0" text="" resource-id="" class="android.widget.FrameLayout" package="com.example" content-desc="" clickable="false" enabled="true" scrollable="false" bounds="[0,0][1080,2400]">
        <node index="0" text="Welcome back" resource-id="com.example:id/title" class="android.widget.TextView" package="com.example" content-desc="" clickable="false" enabled="true" scrollable="false" bounds="[100,300][980,420]" />
        <node index="1" text="" resource-id="com.example:id/email" class="android.widget.EditText" package="com.example" content-desc="" clickable="true" enabled="true" focused="true" scrollable="false" bounds="[100,500][980,640]" />
        <node index="2" text="Sign in" resource-id="com.example:id/login" class="android.widget.Button" package="com.example" content-desc="" clickable="true" enabled="true" scrollable="false" bounds="[100,800][980,960]" />
        <node index="3" text="" resource-id="" class="android.view.View" package="com.example" content-desc="" clickable="false" enabled="true" scrollable="false" bounds="[0,1000][1080,1000]" />
      </node>
    </hierarchy>
    UI hierchary dumped to: /dev/stdout
    """

@MainActor
@Suite("Deckhand MCP tools")
struct DeckhandMCPTests {
    @Test("keep_awake is for an iPhone: on a simulator it says so")
    func keepAwakeIsForPhones() async throws {
        let harness = await Harness()

        let result = try await harness.call("keep_awake", ["device": "SIM-1", "enabled": true])

        #expect(result.isError)
        #expect(result.text == "Not available for an iOS simulator.")
    }

    @Test("list_devices shows every device with its kind and state")
    func listDevices() async throws {
        let harness = await Harness()
        let result = try await harness.call("list_devices")
        let devices = try #require(try JSONDecoder().decode(JSONValue.self, from: Data(result.text.utf8))["devices"]?.array)
        #expect(devices.count == 3)
        let phone = try #require(devices.first { $0["id"] == "SIM-1" })
        #expect(phone["kind"] == "simulator")
        #expect(phone["state"] == "running")
        #expect(devices.first { $0["id"] == "SIM-2" }?["state"] == "stopped")
        #expect(devices.first { $0["id"] == "Pixel_8" }?["serial"] == "emulator-5554")
    }

    @Test("a device is found by id, serial, name or a part of the name")
    func resolving() async throws {
        let harness = await Harness()
        for reference in ["SIM-1", "iphone 16", "iPhone", "emulator-5554", "pixel"] {
            let result = try await harness.call("set_appearance", ["device": .string(reference), "mode": "dark"])
            #expect(!result.text.contains("No device matches"), "\(reference): \(result.text)")
        }
        let nothing = try await harness.call("screenshot", ["device": "Galaxy"])
        #expect(nothing.isError)
        #expect(nothing.text.contains("No device matches “Galaxy”"))
    }

    @Test("with two devices running one must be named, and a stopped one is refused")
    func choosing() async throws {
        let harness = await Harness()
        let ambiguous = try await harness.call("ui_tree")
        #expect(ambiguous.isError)
        #expect(ambiguous.text.contains("Several devices are running"))
        let stopped = try await harness.call("screenshot", ["device": "iPad Air"])
        #expect(stopped.isError)
        #expect(stopped.text.contains("iPad Air is not running. Start it with device_start"))
    }

    @Test("the only running device is the default")
    func onlyOne() async throws {
        let harness = await Harness(android: false)
        harness.runner.responses["\(adb) -s \(serial) shell input tap 1 1"] = .success("")
        harness.mcp.screen.geometry.remember(ScreenSize(width: 10, height: 10), of: harness.mcp.devices.iosDevices[0])
        let result = try await harness.call("set_appearance", ["mode": "dark"])
        #expect(!result.isError)
        #expect(harness.runner.commands.contains("/usr/bin/xcrun simctl ui SIM-1 appearance dark"))
    }

    @Test("ui_tree reads uiautomator, keeping what a person sees or touches and giving each its centre")
    func androidTree() async throws {
        let harness = await Harness()
        harness.runner.responses["\(adb) -s \(serial) shell \(DeviceScreen.androidDumpCommand)"] = .success(loginScreen)
        let result = try await harness.call("ui_tree", ["device": "emulator-5554"])
        #expect(!result.isError)
        #expect(result.text.hasPrefix("screen 1080x2400 px, app: com.example, 3 elements"))
        #expect(result.text.contains("Button “Sign in” id=com.example:id/login at (540, 880) size 880x160 [interactive]"))
        #expect(result.text.contains("TextView “Welcome back”"))
        #expect(result.text.contains("EditText id=com.example:id/email at (540, 570) size 880x140 [focused, interactive]"))
        #expect(!result.text.contains("1000"))
        let filtered = try await harness.call("ui_tree", ["device": "emulator-5554", "query": "SIGN"])
        #expect(filtered.text.contains("1 elements"))
    }

    @Test("view_tree lists the real views of an Android app with their classes")
    func viewTree() async throws {
        let harness = await Harness()
        harness.runner.responses["\(adb) -s \(serial) shell dumpsys activity activities | grep -m3 -E 'topResumedActivity|ResumedActivity'"] = .success(
            "  topResumedActivity=ActivityRecord{1 u0 app.example/.Main t1}")
        harness.runner.responses["\(adb) -s \(serial) shell dumpsys activity app.example"] = .success("""
            TASK 1:app.example id=1 userId=0
              ACTIVITY app.example/.Main 1 pid=2
                mResumed=true
                View Hierarchy:
                  DecorView@1[Main]
                    android.widget.FrameLayout{1 V.E...... ......ID 0,0-1080,2400 #1020002 android:id/content}
                      android.widget.Button{2 VFED..C.. ......ID 100,200-500,300 #7f08 app:id/login}
                      android.widget.TextView{3 G.ED..... ......ID 0,0-10,10 #7f09 app:id/hidden}
                Looper (main, tid 2) {1}
            """)
        let all = try await harness.call("view_tree", ["device": "pixel"])
        #expect(!all.isError, "\(all.text)")
        #expect(all.text.hasPrefix("screen 1080x2400 px, app: app.example, 4 views"))
        #expect(all.text.contains("  FrameLayout #android:id/content [0,0 1080x2400]"))
        #expect(all.text.contains("    Button #app:id/login [100,200 400x100] (focusable, clickable)"))
        #expect(all.text.contains("    TextView #app:id/hidden [0,0 10x10] (gone)"))
        let found = try await harness.call("view_tree", ["device": "pixel", "query": "login"])
        #expect(found.text.contains("Button #app:id/login"))
        #expect(found.text.contains("FrameLayout"))
        #expect(!found.text.contains("hidden"))
        let trimmed = try await harness.call("view_tree", ["device": "pixel", "hide_gone": true, "max_depth": 1])
        #expect(!trimmed.text.contains("Button"))
        #expect(!trimmed.text.contains("hidden"))
    }

    @Test("wait_for_element finds an element at once, and says what it saw when it never comes")
    func waitForElement() async throws {
        let harness = await Harness()
        harness.runner.responses["\(adb) -s \(serial) shell \(DeviceScreen.androidDumpCommand)"] = .success(loginScreen)
        let found = try await harness.call("wait_for_element", ["device": "emulator-5554", "label": "Sign in", "timeout_seconds": 0])
        #expect(!found.isError, "\(found.text)")
        #expect(found.text.hasPrefix("Button “Sign in” id=com.example:id/login at (540, 880) is on the screen"))
        let missing = try await harness.call("wait_for_element", ["device": "emulator-5554", "label": "Register", "timeout_seconds": 0])
        #expect(missing.isError)
        #expect(missing.text.contains("did not appear within 0 s"))
        #expect(missing.text.contains("Welcome back"))
        let gone = try await harness.call("wait_for_element", ["device": "emulator-5554", "label": "Register", "state": "absent", "timeout_seconds": 0])
        #expect(!gone.isError)
        let stays = try await harness.call("wait_for_element", ["device": "emulator-5554", "label": "Sign in", "state": "absent", "timeout_seconds": 0])
        #expect(stays.isError)
        let nothing = try await harness.call("wait_for_element", ["device": "emulator-5554"])
        #expect(nothing.text.contains("Give a “label” or an “id”"))
    }

    @Test("tap_view needs the inspector in the app in front, and says so")
    func tapViewNeedsInspector() async throws {
        let harness = await Harness()
        let result = try await harness.call("tap_view", ["device": "emulator-5554", "ref": "0x1"])
        #expect(result.isError)
        #expect(result.text.contains("does not have the inspector"))
    }

    @Test("get_crashes reads the crash buffer and the ANRs of an Android device")
    func androidCrashes() async throws {
        let harness = await Harness()
        harness.runner.responses["\(adb) -s \(serial) logcat -b crash -d -v threadtime -t 600"] = .success("""
            12-05 23:00:01.100  4242  4242 E AndroidRuntime: FATAL EXCEPTION: main
            12-05 23:00:01.100  4242  4242 E AndroidRuntime: Process: app.example, PID: 4242
            12-05 23:00:01.100  4242  4242 E AndroidRuntime: java.lang.NullPointerException: no title
            12-05 23:00:01.100  4242  4242 E AndroidRuntime: \tat app.example.Main.onCreate(Main.kt:12)
            12-05 23:00:01.100  4242  4242 E AndroidRuntime: \tat android.app.Activity.performCreate(Activity.java:8000)
            """)
        harness.runner.responses["\(adb) -s \(serial) shell logcat -b events -d -t 2000 | grep am_anr"] = .success(
            "12-05 23:01:00.000  1000  1100 I am_anr  : [0,5555,app.slow,949906118,Input dispatching timed out]")
        let result = try await harness.call("get_crashes", ["device": "emulator-5554"])
        #expect(!result.isError, "\(result.text)")
        #expect(result.text.contains("2 crashes on Pixel_8"))
        #expect(result.text.contains("app.example: java.lang.NullPointerException: no title"))
        #expect(result.text.contains("    app.example.Main.onCreate(Main.kt:12)"))
        #expect(result.text.contains("app.slow: ANR: Input dispatching timed out"))
        harness.runner.responses["\(adb) -s \(serial) logcat -b crash -d -v threadtime -t 600"] = .success("")
        harness.runner.responses["\(adb) -s \(serial) shell logcat -b events -d -t 2000 | grep am_anr"] = .success("")
        #expect(try await harness.call("get_crashes", ["device": "emulator-5554"]).text == "No crashes found on Pixel_8.")
    }

    @Test("an empty tree says why, and what to do")
    func emptyTree() {
        let text = DeckhandMCP.format(ScreenTree(size: ScreenSize(width: 100, height: 200), app: nil, elements: []),
                                      query: nil, interactiveOnly: false, limit: 10)
        #expect(text.hasPrefix("screen 100x200 px, 0 elements"))
        #expect(text.contains("Use screenshot, and tap by coordinates."))
    }

    @Test("a dump that fails because another program holds UI automation says so")
    func uiAutomationBusy() async throws {
        let harness = await Harness()
        harness.runner.responses["\(adb) -s \(serial) shell \(DeviceScreen.androidDumpCommand)"] = .success(
            "java.lang.IllegalStateException: UiAutomationService android.accessibilityservice.IAccessibilityServiceClient$Stub$Proxy@af81374already registered!\nKilled")
        let result = try await harness.call("ui_tree", ["device": "emulator-5554"])
        #expect(result.isError)
        #expect(result.text.contains("Another program probably holds it"))
        harness.runner.responses["\(adb) -s \(serial) shell \(DeviceScreen.androidDumpCommand)"] = .success("Killed\n")
        #expect(try await harness.call("ui_tree", ["device": "emulator-5554"]).text.contains("Another program probably holds it"))
    }

    @Test("tap_element finds the element on the screen and taps its centre")
    func tapElement() async throws {
        let harness = await Harness()
        harness.runner.responses["\(adb) -s \(serial) shell \(DeviceScreen.androidDumpCommand)"] = .success(loginScreen)
        let result = try await harness.call("tap_element", ["device": "emulator-5554", "label": "sign in"])
        #expect(!result.isError, "\(result.text)")
        #expect(result.text.contains("Tapped Button “Sign in”"))
        #expect(harness.runner.commands.contains("\(adb) -s \(serial) shell input tap 540 880"))
        let byId = try await harness.call("tap_element", ["device": "emulator-5554", "id": "com.example:id/email"])
        #expect(!byId.isError)
        #expect(harness.runner.commands.contains("\(adb) -s \(serial) shell input tap 540 570"))
        let missing = try await harness.call("tap_element", ["device": "emulator-5554", "label": "Register"])
        #expect(missing.isError)
        #expect(missing.text.contains("Nothing on the screen matches “Register”"))
    }

    @Test("tap and swipe use the screen's pixels, and refuse a point outside it")
    func tapAndSwipe() async throws {
        let harness = await Harness()
        let phone = try #require(harness.mcp.devices.androidDevices.first)
        harness.mcp.screen.geometry.remember(ScreenSize(width: 1080, height: 2400), of: phone)
        _ = try await harness.call("tap", ["device": "pixel", "x": 100, "y": 200])
        _ = try await harness.call("tap", ["device": "pixel", "x": 100, "y": 200, "hold_ms": 800])
        _ = try await harness.call("swipe", ["device": "pixel", "from_x": 500, "from_y": 1800, "to_x": 500, "to_y": 600])
        #expect(harness.runner.commands.contains("\(adb) -s \(serial) shell input tap 100 200"))
        #expect(harness.runner.commands.contains("\(adb) -s \(serial) shell input swipe 100 200 100 200 800"))
        #expect(harness.runner.commands.contains("\(adb) -s \(serial) shell input swipe 500 1800 500 600 300"))
        // press-then-drag: Android's draganddrop presses for the long-press time, then moves for the rest of the duration
        let dragged = try await harness.call("swipe", ["device": "pixel", "from_x": 300, "from_y": 1600, "to_x": 700, "to_y": 1600,
                                                       "hold_ms": 600, "duration_ms": 400])
        #expect(!dragged.isError && dragged.text.contains("after pressing and holding"))
        #expect(harness.runner.commands.contains("\(adb) -s \(serial) shell input draganddrop 300 1600 700 1600 1000"))
        _ = try await harness.call("swipe", ["device": "pixel", "from_x": 300, "from_y": 1600, "to_x": 700, "to_y": 1600, "hold_ms": 100])
        #expect(harness.runner.commands.contains("\(adb) -s \(serial) shell input draganddrop 300 1600 700 1600 800"))
        let outside = try await harness.call("tap", ["device": "pixel", "x": 5000, "y": 10])
        #expect(outside.isError)
        #expect(outside.text.contains("outside the screen, which is 1080x2400 px"))
    }

    @Test("keys and text go to the device; Android types ASCII only; iOS has no Back")
    func keysAndText() async throws {
        let harness = await Harness()
        _ = try await harness.call("press_key", ["device": "pixel", "key": "back"])
        _ = try await harness.call("type_text", ["device": "pixel", "text": "hi there"])
        #expect(harness.runner.commands.contains("\(adb) -s \(serial) shell input keyevent 4"))
        #expect(harness.runner.commands.contains("\(adb) -s \(serial) shell input text 'hi%sthere'"))
        let accents = try await harness.call("type_text", ["device": "pixel", "text": "café"])
        #expect(accents.isError)
        let back = try await harness.call("press_key", ["device": "iphone", "key": "back"])
        #expect(back.isError)
        #expect(back.text.contains("iOS has no Back key"))
        let unknown = try await harness.call("press_key", ["device": "pixel", "key": "f13"])
        #expect(unknown.text.contains("Unknown key “f13”"))
    }

    @Test("touching a simulator without Baguette says how to get it")
    func noBaguette() async throws {
        let harness = await Harness()
        let tree = try await harness.call("ui_tree", ["device": "iphone"])
        #expect(tree.isError)
        #expect(tree.text.contains("brew install baguette"))
        let tap = try await harness.call("press_key", ["device": "iphone", "key": "home"])
        #expect(tap.text.contains("brew install baguette"))
    }

    @Test("screenshot returns a JPEG and its size")
    func screenshot() async throws {
        let harness = await Harness(streamer: ChunkStreamer(chunks: [try png(width: 40, height: 80)]))
        let result = try await harness.call("screenshot", ["device": "pixel"])
        #expect(!result.isError, "\(result.text)")
        let image = try #require(result.content.first { $0["type"] == "image" })
        #expect(image["mimeType"] == "image/jpeg")
        let bytes = try #require(Data(base64Encoded: image["data"]?.string ?? ""))
        #expect(bytes.starts(with: [0xff, 0xd8]))
        #expect(result.text.contains("40x80 px"))
    }

    @Test("get_logs reads logcat, names the app of each line and filters")
    func logs() async throws {
        let harness = await Harness()
        harness.runner.responses["\(adb) -s \(serial) logcat -d -v threadtime -t 6000"] = .success("""
            --------- beginning of main
            12-05 21:47:01.100  4242  4242 I MainActivity: started
            12-05 21:47:02.200  4242  4300 E Network: request failed 500
            12-05 21:47:03.300  9999  9999 D Other: noise
            """)
        harness.runner.responses["\(adb) -s \(serial) shell ps -A -o PID,NAME"] = .success("PID NAME\n4242 com.example\n9999 com.other\n")
        let errors = try await harness.call("get_logs", ["device": "pixel", "min_level": "error"])
        #expect(errors.text == "1 lines\n21:47:02.200 E com.example Network: request failed 500")
        let app = try await harness.call("get_logs", ["device": "pixel", "app": "com.other"])
        #expect(app.text.contains("noise"))
        #expect(!app.text.contains("started"))
        let none = try await harness.call("get_logs", ["device": "pixel", "query": "zzz"])
        #expect(none.text == "No log lines match.")
        let bad = try await harness.call("get_logs", ["device": "pixel", "query": "(", "regex": true])
        #expect(bad.text.contains("not a valid regular expression"))
    }

    @Test("adb_shell is for Android only")
    func shell() async throws {
        let harness = await Harness()
        harness.runner.responses["\(adb) -s \(serial) shell getprop ro.product.model"] = .success("sdk_gphone\n")
        let ok = try await harness.call("adb_shell", ["device": "pixel", "command": "getprop ro.product.model"])
        #expect(ok.text == "sdk_gphone\n")
        let sim = try await harness.call("adb_shell", ["device": "iphone", "command": "ls"])
        #expect(sim.isError)
    }

    @Test("an app of the wrong kind is refused before anything runs")
    func installFit() async throws {
        let harness = await Harness()
        let result = try await harness.call("install_app", ["device": "pixel", "source": "/tmp/Thing.app"])
        #expect(result.isError)
        #expect(result.text.contains("is not a build Pixel_8 takes"))
        #expect(!harness.runner.commands.contains { $0.contains("install") })
    }

    @Test("an app is launched through the app's own tool")
    func launch() async throws {
        let harness = await Harness()
        let result = try await harness.call("launch_app", ["device": "iphone", "app": "com.example.app"])
        #expect(!result.isError)
        #expect(harness.runner.commands.contains("/usr/bin/xcrun simctl launch SIM-1 com.example.app"))
    }

    @Test("share_to_app takes one of text, a file and a list of files, and checks the files are there")
    func sharingSeveralFiles() async throws {
        let harness = await Harness(android: true)
        let first = NSTemporaryDirectory() + "share-a-\(UUID().uuidString).txt", second = NSTemporaryDirectory() + "share-b-\(UUID().uuidString).txt"
        for path in [first, second] { try "x".write(toFile: path, atomically: true, encoding: .utf8) }
        defer { for path in [first, second] { try? FileManager.default.removeItem(atPath: path) } }

        let both = try await harness.call("share_to_app", ["device": "Pixel_8", "text": "hi", "paths": [.string(first), .string(second)]])
        #expect(both.isError)
        #expect(both.text.contains("one of `text`, `path` and `paths`"))
        let missing = try await harness.call("share_to_app", ["device": "Pixel_8", "paths": [.string(first), "/nonexistent/b.png"]])
        #expect(missing.isError)
        #expect(missing.text.contains("There is no file at /nonexistent/b.png"))
        let notAList = try await harness.call("share_to_app", ["device": "Pixel_8", "paths": "a.png"])
        #expect(notAList.isError)
        #expect(notAList.text.contains("must be a list of strings"))
        // this harness has no helper app, which several files need
        let several = try await harness.call("share_to_app", ["device": "Pixel_8", "paths": [.string(first), .string(second)]])
        #expect(several.isError)
        #expect(several.text.contains("no helper app"))
    }

    @Test("a failing command is reported as it failed")
    func failure() async throws {
        let harness = await Harness()
        harness.runner.responses["/usr/bin/xcrun simctl launch SIM-1 nope"] = .failure(
            ShellError(command: "simctl", exitCode: 1, stderr: "The request was denied"))
        let result = try await harness.call("launch_app", ["device": "iphone", "app": "nope"])
        #expect(result.isError)
        #expect(result.text == "The request was denied")
    }

    @Test("with nothing captured, network_requests says how to start")
    func networkIdle() async throws {
        let harness = await Harness()
        let result = try await harness.call("network_requests")
        #expect(result.text.contains("start with network_start"))
        let missing = try await harness.call("network_request", ["id": 4])
        #expect(missing.isError)
    }

    @Test("rules are added, listed, switched and removed, and a mock says what it will do")
    func networkRules() async throws {
        let harness = await Harness()
        #expect(try await harness.call("network_rules").text.contains("No rules"))
        let mock = try await harness.call("network_mock", ["url_pattern": "https://api.example.com/v1/*", "method": "get", "status": 503,
                                                          "body": "{\"error\":\"down\"}", "headers": ["X-Test": "1"], "name": "outage"])
        #expect(!mock.isError, "\(mock.text)")
        #expect(mock.text.contains("outage  →  Respond 503 with 16 bytes"))
        #expect(mock.text.contains("network_start"))
        _ = try await harness.call("network_block", ["url_pattern": "*/tracking"])
        _ = try await harness.call("network_delay", ["url_pattern": "*/slow", "milliseconds": 900])
        let list = try await harness.call("network_rules")
        let lines = list.text.split(separator: "\n").map(String.init)
        #expect(lines.count == 3)
        #expect(lines[0].contains("on   GET https://api.example.com/v1/*  →  Respond 503 with 16 bytes  (0 used)"))
        #expect(lines[1].contains("*/tracking  →  Block"))
        #expect(lines[2].contains("Delay 900 ms"))
        let id = String(lines[1].prefix(8))
        #expect(try await harness.call("network_set_rule", ["id": .string(id), "enabled": false]).text.contains("is off"))
        #expect(try await harness.call("network_rules").text.contains("off  */tracking"))
        #expect(try await harness.call("network_remove_rule", ["id": .string(id)]).text.contains("Removed"))
        #expect(try await harness.call("network_rules").text.split(separator: "\n").count == 2)
        let unknown = try await harness.call("network_remove_rule", ["id": "zzzz"])
        #expect(unknown.isError)
        #expect(try await harness.call("network_remove_rule").text == "Removed every rule.")
        let missing = try await harness.call("network_map_local", ["url_pattern": "*/a", "path": "/no/such/file.json"])
        #expect(missing.isError)
        let badStatus = try await harness.call("network_mock", ["url_pattern": "*/a", "status": 99])
        #expect(badStatus.isError)
        let repeated = try await harness.call("network_repeat", ["id": 4])
        #expect(repeated.isError)
    }

    @Test("app data tools read a simulator's files and preferences, and say why an Android app is closed")
    func appData() async throws {
        let harness = await Harness()
        let root = NSTemporaryDirectory() + "mcp-appdata-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: root + "/Documents", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: root + "/Library/Preferences", withIntermediateDirectories: true)
        try "hello".write(toFile: root + "/Documents/a.txt", atomically: true, encoding: .utf8)
        try Data([0xff, 0x00, 0x10]).write(to: URL(fileURLWithPath: root + "/Documents/b.bin"))
        try PropertyListSerialization.data(fromPropertyList: ["name": "Ann"], format: .binary, options: 0)
            .write(to: URL(fileURLWithPath: root + "/Library/Preferences/com.x.plist"))
        harness.runner.responses["/usr/bin/xcrun simctl get_app_container SIM-1 com.x data"] = .success(root + "\n")

        let files = try await harness.call("app_files", ["device": "SIM-1", "app": "com.x", "path": "Documents"])
        #expect(files.text.contains("Documents/a.txt  5 bytes"))
        #expect(try await harness.call("app_file_read", ["device": "SIM-1", "app": "com.x", "path": "Documents/a.txt"]).text == "hello")
        #expect(try await harness.call("app_file_read", ["device": "SIM-1", "app": "com.x", "path": "Documents/b.bin"]).text.contains("ff 00 10"))
        #expect(try await harness.call("app_file_read", ["device": "SIM-1", "app": "com.x", "path": "../x"]).isError)
        let saved = NSTemporaryDirectory() + "mcp-saved-\(UUID().uuidString).txt"
        #expect(try await harness.call("app_file_save", ["device": "SIM-1", "app": "com.x", "path": "Documents/a.txt", "destination": .string(saved)]).text.contains("Saved"))
        #expect(try String(contentsOfFile: saved, encoding: .utf8) == "hello")
        #expect(try await harness.call("app_file_save", ["device": "SIM-1", "app": "com.x", "path": "Documents/a.txt", "destination": "relative.txt"]).isError)
        #expect(try await harness.call("app_file_upload", ["device": "SIM-1", "app": "com.x", "source": .string(saved), "folder": "Documents"]).text.contains("Copied"))
        #expect(try await harness.call("app_files", ["device": "SIM-1", "app": "com.x", "path": "Documents"]).text.contains("Documents/\((saved as NSString).lastPathComponent)"))
        #expect(try await harness.call("app_file_delete", ["device": "SIM-1", "app": "com.x", "path": "Documents/a.txt"]).text.contains("Deleted"))
        #expect(try await harness.call("app_file_read", ["device": "SIM-1", "app": "com.x", "path": "Documents/a.txt"]).isError)
        #expect(try await harness.call("app_preferences", ["device": "SIM-1", "app": "com.x"]).text.contains("name (string) = Ann"))
        let set = try await harness.call("set_app_preference", ["device": "SIM-1", "app": "com.x", "key": "count", "value": "4", "type": "int"])
        #expect(!set.isError, "\(set.text)")
        #expect(try await harness.call("app_preferences", ["device": "SIM-1", "app": "com.x", "query": "count"]).text.contains("count (int) = 4"))
        #expect(try await harness.call("set_app_preference", ["device": "SIM-1", "app": "com.x", "key": "count", "value": "x", "type": "int"]).isError)

        harness.runner.responses["\(adb) -s \(serial) shell run-as com.y ls -lA '.'"] = .failure(
            ShellError(command: "adb", exitCode: 1, stderr: "run-as: package not debuggable: com.y"))
        let closed = try await harness.call("app_files", ["device": .string(serial), "app": "com.y"])
        #expect(closed.isError)
        #expect(closed.text.contains("debuggable"))
    }

    @Test("service tools reach the simulator's and the emulator's own commands")
    func services() async throws {
        let harness = await Harness()
        harness.runner.responses["\(adb) -s \(serial) shell dumpsys activity activities | grep -m3 -E 'topResumedActivity|ResumedActivity'"] =
            .success("  topResumedActivity=ActivityRecord{1a2b u0 com.example.app/.MainActivity t12}\n")
        #expect(try await harness.call("current_app", ["device": .string(serial)]).text == "com.example.app")
        #expect(try await harness.call("current_app", ["device": "SIM-1"]).text.hasPrefix("No app"))
        let push = try await harness.call("send_notification", ["device": "SIM-1", "title": "Hi", "body": "There", "app": "com.x", "badge": 2])
        #expect(!push.isError, "\(push.text)")
        #expect(harness.runner.commands.contains { $0.hasPrefix("/usr/bin/xcrun simctl push SIM-1 com.x") })
        #expect(try await harness.call("send_notification", ["device": "SIM-1", "title": "Hi", "body": "There"]).isError)
        #expect(try await harness.call("set_app_permission", ["device": "SIM-1", "app": "com.x", "permission": "photos", "action": "grant"]).text == "Granted photos for com.x.")
        #expect(try await harness.call("set_app_permission", ["device": "SIM-1", "app": "com.x", "permission": "camera", "action": "grant"]).isError)
        #expect(try await harness.call("app_permissions", ["device": "SIM-1", "app": "com.x"]).text.contains("location-always"))
        #expect(!(try await harness.call("set_battery", ["device": .string(serial), "level": 10, "charging": false])).isError)
        #expect(harness.runner.commands.contains("\(adb) -s \(serial) emu power capacity 10"))
        #expect(try await harness.call("set_battery", ["device": .string(serial)]).isError)
        #expect(try await harness.call("set_battery", ["device": "SIM-1", "level": 10]).isError)
        #expect(!(try await harness.call("biometric", ["device": "SIM-1", "action": "no_match"])).isError)
        #expect(harness.runner.commands.contains("/usr/bin/xcrun simctl spawn SIM-1 notifyutil -p com.apple.BiometricKit_Sim.pearl.nomatch"))
        #expect(!(try await harness.call("biometric", ["device": .string(serial), "action": "match"])).isError)
        #expect(!(try await harness.call("emulator_call", ["device": .string(serial), "from": "5551234", "action": "end"])).isError)
        #expect(try await harness.call("emulator_sms", ["device": .string(serial), "from": "x;y", "text": "t"]).isError)
    }

    @Test("network_conditions refuses an unknown preset")
    func conditions() async throws {
        let harness = await Harness()
        let result = try await harness.call("network_conditions", ["device": "pixel", "preset": "Dial-up"])
        #expect(result.isError)
        #expect(result.text.contains("Unknown preset “Dial-up”"))
    }

    @Test("an Android emulator is slowed through its own console")
    func slowEmulator() async throws {
        let harness = await Harness()
        let result = try await harness.call("network_conditions", ["device": "pixel", "preset": "3G"])
        #expect(!result.isError, "\(result.text)")
        #expect(harness.runner.commands.contains("\(adb) -s \(serial) emu network delay 100"))
        #expect(result.text == "Pixel_8: 3G (780 kbps down, 330 kbps up, 100 ms).")
    }

    @Test("network_repair leaves a network that works alone, and is for emulators only")
    func repair() async throws {
        let harness = await Harness()
        let result = try await harness.call("network_repair", ["device": "pixel"])
        #expect(!result.isError, "\(result.text)")
        #expect(result.text == "The network of Pixel_8 works.")
        #expect(!harness.runner.commands.contains { $0.contains("su 0") || $0.contains("airplane-mode") })
        #expect(try await harness.call("network_repair", ["device": "SIM-1"]).isError)
    }

    @Test("network_radios switches a radio, reports the ones that are on, and is for Android devices")
    func radios() async throws {
        let harness = await Harness()
        harness.runner.responses["\(adb) -s \(serial) shell \(AndroidRadio.stateScript)"] =
            .success("wifi=0\ndata=1\nbluetooth=1\nnfc=null\nairplane=0\n")
        let result = try await harness.call("network_radios", ["device": "pixel", "radio": "wifi", "enabled": false])
        #expect(!result.isError, "\(result.text)")
        #expect(harness.runner.commands.contains("\(adb) -s \(serial) shell svc wifi disable"))
        #expect(result.text == "Pixel_8: Wi-Fi off, Mobile Data on, Bluetooth on, Airplane Mode off.")
        // a radio that did not change is an error, not a success
        let stuck = try await harness.call("network_radios", ["device": "pixel", "radio": "wifi", "enabled": true])
        #expect(stuck.isError)
        #expect(stuck.text.contains("still off"))
        // without a radio it only reports
        let before = harness.runner.commands.count
        let report = try await harness.call("network_radios", ["device": "pixel"])
        #expect(!report.isError)
        #expect(!harness.runner.commands.dropFirst(before).contains { $0.contains("svc ") })
        #expect(try await harness.call("network_radios", ["device": "SIM-1", "radio": "wifi", "enabled": false]).isError)
        #expect(try await harness.call("network_radios", ["device": "pixel", "radio": "wifi"]).isError)
    }

    @Test("device_info says what an emulator is, with what it reports of itself")
    func deviceInfo() async throws {
        let harness = await Harness()
        harness.runner.responses["\(adb) -s \(serial) shell \(DeviceInfoReader.androidScript)"] =
            .success("ro.product.manufacturer=Google\nro.product.model=sdk_gphone64_arm64\nro.build.version.release=17\n"
                     + "ro.build.version.sdk=37\nwm_size=Physical size: 1080x2400\nwm_density=Physical density: 420\n")
        let result = try await harness.call("device_info", ["device": "pixel"])
        #expect(!result.isError, "\(result.text)")
        #expect(result.text.contains("Console port"))
        #expect(result.text.contains("5554"))
        #expect(result.text.contains("Google sdk_gphone64_arm64"))
        #expect(result.text.contains("17 (API 37)"))
        #expect(result.text.contains("1080×2400, 420 dpi"))
    }

    @Test("device_info works on a device that is stopped, with what the list knows")
    func deviceInfoOfAStoppedDevice() async throws {
        let harness = await Harness()
        harness.runner.responses["/usr/bin/xcrun simctl list devices --json"] = .success(
            #"{"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-18-5":[{"udid":"SIM-2","name":"iPad Air","state":"Shutdown","isAvailable":true,"dataPath":"/data/SIM-2","deviceTypeIdentifier":"com.apple.CoreSimulator.SimDeviceType.iPad-Air-13-inch"}]}}"#)
        let result = try await harness.call("device_info", ["device": "iPad Air"])
        #expect(!result.isError, "\(result.text)")
        #expect(result.text.contains("SIM-2"))
        #expect(result.text.contains("/data/SIM-2"))
        #expect(result.text.contains("iOS 18.5"))
    }

    @Test("device_restart stops an emulator and starts it again from its saved state")
    func deviceRestart() async throws {
        let harness = await Harness()
        // once it is killed, the emulator is gone from the list
        harness.runner.responses["\(adb) devices"] = .success("List of devices attached\n")
        let result = try await harness.call("device_restart", ["device": "pixel", "wait": false])
        #expect(!result.isError, "\(result.text)")
        #expect(result.text == "Restarting Pixel_8.")
        #expect(harness.runner.commands.contains("\(adb) -s \(serial) emu kill"))
        #expect(harness.runner.commands.contains { $0.hasPrefix("detached /sdk/emulator/emulator -avd Pixel_8") && !$0.contains("-no-snapshot-load") })
    }

    @Test("device_restart restarts a simulator without opening its window")
    func deviceRestartOfASimulator() async throws {
        let harness = await Harness()
        let result = try await harness.call("device_restart", ["device": "iPhone 16", "wait": false])
        #expect(!result.isError, "\(result.text)")
        #expect(harness.runner.commands.contains("/usr/bin/xcrun simctl shutdown SIM-1"))
        #expect(harness.runner.commands.contains("/usr/bin/xcrun simctl boot SIM-1"))
        #expect(!harness.runner.commands.contains { $0.hasPrefix("/usr/bin/open") })
    }

    @Test("the library says it is empty")
    func library() async throws {
        let harness = await Harness()
        let result = try await harness.call("apk_library_list")
        #expect(result.text.contains("The library is empty"))
        let install = try await harness.call("apk_library_install", ["device": "pixel", "build": "anything"])
        #expect(install.isError)
    }

    @Test("every tool has a name, a description and an object schema, and the names are unique")
    func catalogue() async throws {
        let harness = await Harness()
        let data = try #require(await harness.server.handle(
            try JSONEncoder().encode(["jsonrpc": "2.0", "id": 1, "method": "tools/list"] as JSONValue)))
        let tools = try #require(try JSONDecoder().decode(JSONValue.self, from: data)["result"]?["tools"]?.array)
        let names = tools.compactMap { $0["name"]?.string }
        #expect(Set(names).count == names.count)
        #expect(names.count >= 35)
        for tool in tools {
            #expect(tool["description"]?.string?.isEmpty == false, "\(tool["name"]?.string ?? "")")
            #expect(tool["inputSchema"]?["type"] == "object")
            let required = tool["inputSchema"]?["required"]?.array?.compactMap(\.string) ?? []
            let properties = tool["inputSchema"]?["properties"]?.object ?? [:]
            for name in required { #expect(properties[name] != nil, "\(tool["name"]?.string ?? "") requires \(name)") }
        }
        for expected in ["list_devices", "screenshot", "ui_tree", "tap", "tap_element", "swipe", "pinch", "two_finger_swipe", "type_text", "press_key",
                         "network_start", "network_requests", "get_logs", "camera_start", "apk_library_install"] {
            #expect(names.contains(expected), "\(expected)")
        }
    }

    @Test("pinch and two_finger_swipe refuse fingers off the screen, and need scrcpy on Android")
    func twoFingers() async throws {
        let harness = await Harness()
        let phone = try #require(harness.mcp.devices.androidDevices.first)
        harness.mcp.screen.geometry.remember(ScreenSize(width: 1080, height: 2400), of: phone)
        let outside = try await harness.call("pinch", ["device": "pixel", "x": 40, "y": 1200, "scale": 3, "distance": 200])
        #expect(outside.isError && outside.text.contains("outside the screen, which is 1080x2400 px"))
        let closed = try await harness.call("pinch", ["device": "pixel", "distance": 10, "scale": 1])
        #expect(closed.isError && closed.text.contains("less than 20 px apart"))
        let panOutside = try await harness.call("two_finger_swipe", ["device": "pixel", "from_x": 540, "from_y": 1800, "to_x": 540, "to_y": -50])
        #expect(panOutside.isError && panOutside.text.contains("outside the screen"))
        // the default pinch fits; with no scrcpy to carry the second finger it says what to install
        let pinched = try await harness.call("pinch", ["device": "pixel"])
        #expect(pinched.isError && pinched.text.contains("scrcpy"))
        let panned = try await harness.call("two_finger_swipe", ["device": "pixel", "from_x": 540, "from_y": 1800, "to_x": 540, "to_y": 600])
        #expect(panned.isError && panned.text.contains("scrcpy"))
    }

    @Test("play_route moves a simulator along waypoints and route_playback controls it")
    func playingARoute() async throws {
        let harness = await Harness()
        let waypoints: JSONValue = [["latitude": 48.8584, "longitude": 2.2945], ["latitude": 48.8606, "longitude": 2.3376]]
        let started = try await harness.call("play_route", ["device": "SIM-1", "waypoints": waypoints, "profile": "straight",
                                                            "speed_kmh": 36, "speed_factor": 2])
        #expect(!started.isError, "\(started.text)")
        #expect(started.text.hasPrefix("Playing route 3.2 km, 2 min"))
        #expect(harness.runner.commands.contains("/usr/bin/xcrun simctl location SIM-1 set 48.8584,2.2945"))
        #expect(harness.location.playback == .playing)
        #expect(harness.location.speedFactor == 2)
        let status = try await harness.call("route_playback", ["action": "status"])
        #expect(status.text.contains("State: playing") && status.text.contains("Progress: 0%"))
        let paused = try await harness.call("route_playback", ["action": "pause", "speed_factor": 4])
        #expect(paused.text.contains("State: paused") && paused.text.contains("Speed factor: 4×"))
        let moved = try await harness.call("route_playback", ["action": "seek", "fraction": 0.5])
        #expect(moved.text.contains("Progress: 50%"))
        let stopped = try await harness.call("route_playback", ["action": "stop"])
        #expect(stopped.text.contains("State: idle"))
        #expect(try await harness.call("route_playback", ["action": "seek", "fraction": 3]).isError)
    }

    @Test("play_route refuses what cannot work")
    func refusingARoute() async throws {
        let harness = await Harness()
        let one: JSONValue = [["latitude": 1, "longitude": 1]]
        #expect(try await harness.call("play_route", ["device": "SIM-1", "waypoints": one]).text.contains("at least two"))
        #expect(try await harness.call("play_route", ["device": "SIM-1"]).text.contains("either waypoints or gpx_path"))
        let two: JSONValue = [["latitude": 1, "longitude": 1], ["latitude": 1, "longitude": 1.1]]
        #expect(try await harness.call("play_route", ["device": "SIM-1", "waypoints": two, "gpx_path": "/x.gpx"]).isError)
        #expect(try await harness.call("play_route", ["device": "SIM-1", "gpx_path": "/nonexistent.gpx"]).text.contains("There is no file"))
        #expect(try await harness.call("play_route", ["device": "SIM-1", "waypoints": two, "speed_factor": 500]).isError)
        // the router is down: the answer says so, and nothing plays
        let routed = try await harness.call("play_route", ["device": "SIM-1", "waypoints": two])
        #expect(routed.isError)
        #expect(harness.location.playback == .idle)
    }

    @Test("play_route plays a GPX file at its own pace")
    func playingAGPX() async throws {
        let harness = await Harness()
        let file = NSTemporaryDirectory() + "mcp-\(UUID().uuidString).gpx"
        defer { try? FileManager.default.removeItem(atPath: file) }
        let gpx = """
        <gpx><trk><trkseg>
        <trkpt lat="48.0" lon="2.0"><time>2026-01-01T08:00:00Z</time></trkpt>
        <trkpt lat="48.001" lon="2.0"><time>2026-01-01T08:00:30Z</time></trkpt>
        </trkseg></trk></gpx>
        """
        try gpx.write(toFile: file, atomically: true, encoding: .utf8)
        let result = try await harness.call("play_route", ["device": "Pixel_8", "gpx_path": .string(file), "start": false])
        #expect(!result.isError, "\(result.text)")
        #expect(result.text.hasPrefix("Loaded route"))
        #expect(harness.location.pace == .recorded)
        #expect(harness.location.playback == .idle)
        #expect(try await harness.call("route_playback", ["action": "resume"]).text.contains("State: idle"))
    }
}

private func png(width: Int, height: Int) throws -> Data {
    let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                         space: CGColorSpaceCreateDeviceRGB(),
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let image = try #require(context.makeImage())
    let output = NSMutableData()
    let destination = try #require(CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(destination, image, nil)
    #expect(CGImageDestinationFinalize(destination))
    return output as Data
}

@Suite("Screen readers")
struct ScreenReaderTests {
    @Test("Baguette's tree is flattened into pixels: points times the screen's scale")
    func baguette() throws {
        let json = """
            {"role":"AXApplication","label":"Docs","frame":{"x":0,"y":0,"width":402,"height":874},
             "screen":{"width":402,"height":874,"orientation":"portrait","target":{"pixelSize":{"width":1206,"height":2622}}},
             "children":[
               {"role":"AXGroup","label":null,"frame":{"x":0,"y":62,"width":402,"height":54},"children":[
                 {"role":"AXButton","label":"Plus","identifier":"add","enabled":true,"frame":{"x":344,"y":66,"width":38,"height":36},"children":[]},
                 {"role":"AXHeading","label":"Documents","frame":{"x":16,"y":66,"width":160,"height":36},"children":[]}]},
               {"role":"AXTextField","label":null,"value":"hello","frame":{"x":28,"y":808,"width":226,"height":28},"children":[]},
               {"role":"AXGenericElement","label":"hidden thing","hidden":true,"frame":{"x":0,"y":0,"width":10,"height":10},"children":[]},
               {"role":"AXGenericElement","label":null,"frame":{"x":0,"y":0,"width":10,"height":10},"children":[]}]}
            """
        let tree = try #require(BaguetteTreeParser.parse(json))
        #expect(tree.size == ScreenSize(width: 1206, height: 2622))
        #expect(tree.app == "Docs")
        #expect(tree.elements.count == 3)
        let plus = try #require(tree.elements.first { $0.label == "Plus" })
        #expect(plus.role == "Button")
        #expect(plus.identifier == "add")
        #expect(plus.interactive)
        #expect((plus.x, plus.y, plus.width, plus.height) == (1032, 198, 114, 108))
        #expect((plus.centerX, plus.centerY) == (1089, 252))
        #expect(tree.elements.first { $0.role == "TextField" }?.value == "hello")
    }

    @Test("something that is not a tree is not one")
    func notATree() {
        #expect(BaguetteTreeParser.parse("nope") == nil)
        #expect(BaguetteTreeParser.parse(#"{"children":[]}"#) == nil)
    }

    @Test("uiautomator bounds are read, and an error message is not a tree")
    func bounds() {
        let parsed = UIAutomatorParser.bounds("[10,20][110,70]")
        #expect(parsed?.x == 10)
        #expect(parsed?.width == 100)
        #expect(parsed?.height == 50)
        #expect(UIAutomatorParser.parse("ERROR: null root node returned by UiTestAutomationBridge.") == nil)
    }

    @Test("a PNG is made a JPEG of the same size; a JPEG is left alone")
    func compression() throws {
        let image = try DeviceScreen.compress(try png(width: 30, height: 60))
        #expect(image.size == ScreenSize(width: 30, height: 60))
        #expect(image.mimeType == "image/jpeg")
        #expect(image.data.starts(with: [0xff, 0xd8]))
        #expect(try DeviceScreen.compress(image.data).data == image.data)
        #expect(throws: ShellError.self) { try DeviceScreen.compress(Data("not a picture".utf8)) }
    }
}

@Test("what an AI does is recorded as a flow, which exports to Maestro and plays again")
@MainActor
func flowTools() async throws {
    let harness = await Harness()
    harness.runner.responses["\(adb) -s \(serial) shell \(DeviceScreen.androidDumpCommand)"] = .success(loginScreen)
    let nothing = try await harness.call("flow_export")
    #expect(nothing.isError)
    #expect(nothing.text.contains("nothing to export"))

    let started = try await harness.call("flow_record_start", ["device": "emulator-5554", "app": "com.example"])
    #expect(!started.isError, "\(started.text)")
    // the screen is read a moment after the start: the first tap says what was under it
    try await Task.sleep(for: .milliseconds(300))
    #expect(!(try await harness.call("tap_element", ["device": "emulator-5554", "label": "sign in"])).isError)
    #expect(!(try await harness.call("type_text", ["device": "emulator-5554", "text": "hello"])).isError)
    #expect(!(try await harness.call("press_key", ["device": "emulator-5554", "key": "enter"])).isError)
    #expect(!(try await harness.call("swipe", ["device": "emulator-5554", "from_x": 540, "from_y": 1800, "to_x": 540, "to_y": 600])).isError)

    let stopped = try await harness.call("flow_record_stop")
    #expect(stopped.text.hasPrefix("Recorded 4 steps."), "\(stopped.text)")
    let steps = try await harness.call("flow_steps")
    #expect(steps.text.contains("1. Tap “Sign in”"))
    #expect(steps.text.contains("2. Type “hello”"))
    #expect(steps.text.contains("3. Press enter"))
    #expect(steps.text.contains("4. Swipe 50%, 75% to 50%, 25%"))

    let maestro = try await harness.call("flow_export")
    #expect(maestro.text.contains("appId: 'com.example'"))
    #expect(maestro.text.contains("- tapOn:\n    id: 'login'"))
    #expect(maestro.text.contains("- inputText: 'hello'"))
    #expect(maestro.text.contains("- pressKey: Enter"))

    // written to a file, once
    let path = NSTemporaryDirectory() + "flow-\(UUID().uuidString).yaml"
    defer { try? FileManager.default.removeItem(atPath: path) }
    let written = try await harness.call("flow_export", ["path": .string(path)])
    #expect(!written.isError, "\(written.text)")
    #expect(try String(contentsOfFile: path, encoding: .utf8).contains("- launchApp"))
    #expect(try await harness.call("flow_export", ["path": .string(path)]).isError)
    #expect(try await harness.call("flow_export", ["path": "relative.yaml"]).isError)

    // played again: the button is found where it is now, and nothing is recorded twice
    let tapCommand = "\(adb) -s \(serial) shell input tap 540 880"
    let tapsBefore = harness.runner.commands.filter { $0 == tapCommand }.count
    let played = try await harness.call("flow_replay", ["device": "emulator-5554"])
    #expect(!played.isError, "\(played.text)")
    #expect(played.text.contains("Played 4 steps"))
    // the app of the flow is started first, as the exported test does
    #expect(harness.runner.commands.contains { $0.contains("com.example") && $0.contains("\(serial) shell") && !$0.contains("uiautomator") })
    #expect(harness.runner.commands.filter { $0 == tapCommand }.count == tapsBefore + 1)
    #expect(try await harness.call("flow_steps").text.contains("4. Swipe"))
    #expect(try await harness.call("flow_steps").text.components(separatedBy: "\n").count == 4)

    // a flow can be put back from its JSON
    let json = try await harness.call("flow_export", ["format": "json"])
    let loaded = try await harness.call("flow_import", ["json": .string(json.text)])
    #expect(loaded.text.hasPrefix("Loaded 4 steps."))
    #expect(try await harness.call("flow_import", ["json": "{}"]).isError)
}

@Test("an Android recording is saved as an MP4, and stop_recording gives that file, with what the conversion saved")
@MainActor
func recordingToolsGiveTheMP4() async throws {
    let harness = await Harness()
    let started = try await harness.call("start_recording", ["device": "emulator-5554"])
    #expect(!started.isError, "\(started.text)")
    let stopped = try await harness.call("stop_recording", ["device": "emulator-5554"])
    #expect(!stopped.isError, "\(stopped.text)")
    #expect(stopped.text.hasPrefix("Saved /nonexistent-deckhand/Pixel_8-"))
    #expect(stopped.text.hasSuffix(".mp4"))
    #expect(harness.runner.commands.contains { $0.hasPrefix("/opt/homebrew/bin/ffmpeg ") && $0.contains("-preset veryfast") })
    #expect(try await harness.call("stop_recording", ["device": "emulator-5554"]).isError)
}


@Test("display_info, pick_color and measure give a designer's numbers: the scale, a pixel's colour and the distance between elements")
@MainActor
func designTools() async throws {
    let harness = await Harness(streamer: ChunkStreamer(chunks: [try png(width: 40, height: 80)]))
    harness.runner.responses["\(adb) -s \(serial) shell wm size"] = .success("Physical size: 1080x2400\n")
    harness.runner.responses["\(adb) -s \(serial) shell wm density"] = .success("Physical density: 420\n")
    harness.runner.responses["\(adb) -s \(serial) shell \(DeviceScreen.androidDumpCommand)"] = .success(loginScreen)

    // a device that says nothing of its insets has no safe area to give
    let info = try await harness.call("display_info", ["device": "emulator-5554"])
    #expect(!info.isError, "\(info.text)")
    #expect(info.text == "Pixel_8: 1080 x 2400 px, 411 x 914 dp, scale 2.625 (1 dp = 2.625 px)")
    // and one that does: the status bar and the navigation bar, and what is left
    harness.runner.responses["\(adb) -s \(serial) shell dumpsys window displays | grep -E 'InsetsSource id|mDisplayCutout='"] = .success("""
        InsetsSource id=1 type=navigationBars frame=[0,2337][1080,2400] visible=true flags= sideHint=BOTTOM
        InsetsSource id=2 type=statusBars frame=[0,0][1080,63] visible=true flags= sideHint=TOP
        """)
    let withInsets = try await harness.call("display_info", ["device": "emulator-5554"])
    #expect(withInsets.text.contains("Safe area (what the device says): top 63 px · 24 dp, bottom 63 px · 24 dp, left 0 px · 0 dp, right 0 px · 0 dp."))
    #expect(withInsets.text.contains("Status bar: 1080 px · 411.4 dp x 63 px · 24 dp at (0, 0) px"))
    #expect(withInsets.text.contains("Navigation bar: 1080 px · 411.4 dp x 63 px · 24 dp at (0, 2337) px"))

    // the colour is the one in the picture, not a JPEG of it; two points say their contrast
    let colour = try await harness.call("pick_color", ["device": "emulator-5554", "x": 5, "y": 5])
    #expect(!colour.isError, "\(colour.text)")
    // the numbers of the file, with nothing converted
    let expected = try #require(PixelImage(data: try png(width: 40, height: 80))?.color(atX: 5, y: 5))
    #expect(colour.text == "(5, 5): \(expected.hex)  \(expected.rgb)  \(expected.hsl)")
    let pair = try await harness.call("pick_color", ["device": "emulator-5554", "x": 5, "y": 5, "x2": 30, "y2": 70])
    #expect(pair.text.contains("Contrast 1.00 : 1, Fails"))
    let outside = try await harness.call("pick_color", ["device": "emulator-5554", "x": 500, "y": 5])
    #expect(outside.isError)
    #expect(outside.text.contains("outside the screen"))

    // the gap between two elements, in pixels and dp
    let gap = try await harness.call("measure", ["device": "emulator-5554", "label": "Welcome back", "to_label": "Sign in"])
    #expect(!gap.isError, "\(gap.text)")
    #expect(gap.text.contains("Down: 380 px · 144.8 dp"))
    // the margins of one to the screen
    let margins = try await harness.call("measure", ["device": "emulator-5554", "label": "Sign in"])
    #expect(margins.text.contains("Across: 100 px · 38.1 dp"))
    #expect(margins.text.contains("Down: 800 px · 304.8 dp"))
    #expect(margins.text.contains("Down: 1440 px · 548.6 dp"))
    let missing = try await harness.call("measure", ["device": "emulator-5554", "label": "Register"])
    #expect(missing.isError)
    #expect(try await harness.call("measure", ["device": "emulator-5554"]).isError)
}

@Suite struct PhoneTreeTests {
    @Test func aPhonesTreeIsInPointsAndTakesTheScaleOfItsScreenshot() throws {
        // an iPhone's tree has the screen in points only, and no pixel size
        let json = """
            {"role":"AXApplication","label":"","screen":{"width":390,"height":844,"orientation":"portrait"},
             "children":[{"role":"AXButton","label":"Safari","hidden":false,"enabled":true,
                          "frame":{"x":100,"y":200,"width":50,"height":60},"children":[]}]}
            """
        let points = try #require(BaguetteTreeParser.parse(json))
        #expect(points.size == ScreenSize(width: 390, height: 844))
        let tree = try #require(BaguetteTreeParser.parse(json, fallbackPixels: ScreenSize(width: 1170, height: 2532)))
        #expect(tree.scale == 3)
        #expect(tree.size == ScreenSize(width: 1170, height: 2532))
        let safari = try #require(tree.elements.first { $0.label == "Safari" })
        #expect(safari.x == 300 && safari.y == 600 && safari.width == 150 && safari.height == 180)
    }
}

// MARK: Tools inside an app

@MainActor
@Suite("Deckhand MCP app tools", .serialized)
struct DeckhandMCPAppToolsTests {
    /// Answers the next call of a fake app with `value`, or with an error, and says what was called.
    private func answer(_ app: FakeToolsApp, value: JSONValue? = nil, error: String? = nil) async throws -> JSONValue? {
        let call = await app.receive()
        var frame: [String: JSONValue] = ["type": "result", "id": .string(call?["id"]?.string ?? ""), "ok": .bool(error == nil)]
        if let value { frame["value"] = value }
        if let error { frame["error"] = .string(error) }
        try await app.send(.object(frame))
        return call
    }

    @Test("with no app connected the tools say how an app connects")
    func noApp() async throws {
        let server = AppToolsServer()
        let harness = await Harness(inApp: server)
        let listed = try await harness.call("app_tools")
        #expect(listed.text.contains("No app with tools is connected"))
        let called = try await harness.call("app_call", ["tool": "ping"])
        #expect(called.isError)
        #expect(called.text.contains("No app with tools is connected"))
    }

    @Test("app_tools lists an app with its tools and the device it is on")
    func listsApps() async throws {
        let server = AppToolsServer()
        let port = try await server.listen()
        defer { server.stop() }
        let harness = await Harness(inApp: server)
        let app = FakeToolsApp(port: port)
        try await app.hello(name: "weather", udid: "SIM-1", tools: ["nav.go"])
        _ = await app.receive()
        #expect(await eventually { server.apps().count == 1 })

        let listed = try await harness.call("app_tools")
        let apps = try #require(try JSONDecoder().decode(JSONValue.self, from: Data(listed.text.utf8))["apps"]?.array)
        #expect(apps.count == 1)
        #expect(apps[0]["name"] == "weather")
        #expect(apps[0]["device"] == "iPhone 16")
        #expect(apps[0]["tools"]?.array?.first?["name"] == "nav.go")

        // an app of another platform is not on this device
        #expect(try await harness.call("app_tools", ["device": "emulator-5554"]).text.contains("No app with tools is connected"))
        #expect(try await harness.call("app_tools", ["device": "SIM-1"]).text.contains("weather"))
    }

    @Test("the framework of an app is its runtime in app_tools, list_devices and app_events")
    func showsTheFramework() async throws {
        let server = AppToolsServer()
        let port = try await server.listen()
        defer { server.stop() }
        let harness = await Harness(inApp: server)
        let app = FakeToolsApp(port: port)
        try await app.hello(name: "weather", runtime: "ios", framework: "nativescript", udid: "SIM-1")
        _ = await app.receive()
        try await app.send(["type": "event", "name": "route"])
        #expect(await eventually { server.apps().count == 1 && !server.events().isEmpty })
        let listed = try await harness.call("app_tools")
        let apps = try #require(try JSONDecoder().decode(JSONValue.self, from: Data(listed.text.utf8))["apps"]?.array)
        #expect(apps[0]["runtime"] == "nativescript")
        let devices = try #require(try JSONDecoder().decode(JSONValue.self, from: Data(try await harness.call("list_devices").text.utf8))["devices"]?.array)
        #expect(devices.first { $0["id"] == "SIM-1" }?["apps_with_tools"] == ["weather (nativescript)"])
        #expect(try await harness.call("app_events").text.contains("weather (nativescript)  route"))
    }

    @Test("list_devices says which devices have an app with tools")
    func listDevicesMentionsApps() async throws {
        let server = AppToolsServer()
        let port = try await server.listen()
        defer { server.stop() }
        let harness = await Harness(inApp: server)
        let app = FakeToolsApp(port: port)
        try await app.hello(name: "weather", udid: "SIM-1")
        _ = await app.receive()
        #expect(await eventually { server.apps().count == 1 })
        let result = try await harness.call("list_devices")
        let devices = try #require(try JSONDecoder().decode(JSONValue.self, from: Data(result.text.utf8))["devices"]?.array)
        #expect(devices.first { $0["id"] == "SIM-1" }?["apps_with_tools"] == ["weather"])
        #expect(devices.first { $0["id"] == "SIM-2" }?["apps_with_tools"] == nil)
        #expect(devices.first { $0["id"] == "Pixel_8" }?["apps_with_tools"] == nil)
    }

    @Test("app_call runs a tool in the only app and returns its value")
    func callsTheOnlyApp() async throws {
        let server = AppToolsServer()
        let port = try await server.listen()
        defer { server.stop() }
        let harness = await Harness(inApp: server)
        let app = FakeToolsApp(port: port)
        try await app.hello(name: "weather", tools: ["nav.go"])
        _ = await app.receive()
        #expect(await eventually { server.apps().count == 1 })

        async let result = harness.call("app_call", ["tool": "nav.go", "args": ["/settings", 2]])
        let call = try await answer(app, value: ["page": "settings"])
        #expect(call?["args"] == ["/settings", 2])
        let outcome = try await result
        #expect(!outcome.isError)
        #expect(outcome.text.contains("\"page\" : \"settings\""))
    }

    @Test("a picture that a tool returns comes back as an image")
    func returnsPictures() async throws {
        let server = AppToolsServer()
        let port = try await server.listen()
        defer { server.stop() }
        let harness = await Harness(inApp: server)
        let app = FakeToolsApp(port: port)
        try await app.hello(tools: ["snap"])
        _ = await app.receive()
        #expect(await eventually { server.apps().count == 1 })
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        async let result = harness.call("app_call", ["tool": "snap"])
        _ = try await answer(app, value: ["image": .string("data:image/png;base64," + png.base64EncodedString()), "width": 2])
        let outcome = try await result
        let image = try #require(outcome.content.first { $0["type"] == "image" })
        #expect(image["mimeType"] == "image/png")
        #expect(image["data"]?.string == png.base64EncodedString())
        #expect(outcome.text.contains("width"))
    }

    @Test("a tool that fails, and a tool the app does not have, are errors the model can read")
    func failures() async throws {
        let server = AppToolsServer()
        let port = try await server.listen()
        defer { server.stop() }
        let harness = await Harness(inApp: server)
        let app = FakeToolsApp(port: port)
        try await app.hello(tools: ["boom"])
        _ = await app.receive()
        #expect(await eventually { server.apps().count == 1 })

        async let failed = harness.call("app_call", ["tool": "boom"])
        _ = try await answer(app, error: "no such page")
        let outcome = try await failed
        #expect(outcome.isError)
        #expect(outcome.text == "no such page")

        let unknown = try await harness.call("app_call", ["tool": "missing"])
        #expect(unknown.isError)
        #expect(unknown.text.contains("has no tool “missing”"))
        #expect(unknown.text.contains("boom"))

        let badArguments = try await harness.call("app_call", ["tool": "boom", "args": "x"])
        #expect(badArguments.isError)
    }

    @Test("with several apps the call says which; a device or a name picks one")
    func severalApps() async throws {
        let server = AppToolsServer()
        let port = try await server.listen()
        defer { server.stop() }
        let harness = await Harness(inApp: server)
        let phone = FakeToolsApp(port: port)
        try await phone.hello(id: "p", name: "weather", udid: "SIM-1", tools: ["who"])
        _ = await phone.receive()
        let other = FakeToolsApp(port: port)
        try await other.hello(id: "o", name: "maps", platform: "android", tools: ["who"])
        _ = await other.receive()
        #expect(await eventually { server.apps().count == 2 })

        let ambiguous = try await harness.call("app_call", ["tool": "who"])
        #expect(ambiguous.isError)
        #expect(ambiguous.text.contains("Several apps are connected"))

        async let byDevice = harness.call("app_call", ["tool": "who", "device": "SIM-1"])
        _ = try await answer(phone, value: "weather")
        #expect(try await byDevice.text == "weather")

        async let byName = harness.call("app_call", ["tool": "who", "app": "maps"])
        _ = try await answer(other, value: "maps")
        #expect(try await byName.text == "maps")

        let wrongDevice = try await harness.call("app_call", ["tool": "who", "device": "SIM-2"])
        #expect(wrongDevice.isError)
        #expect(wrongDevice.text.contains("No connected app is on"))
        let wrongName = try await harness.call("app_call", ["tool": "who", "app": "nothing"])
        #expect(wrongName.text.contains("No connected app matches"))
    }

    @Test("an app that names its simulator wins over one that names none")
    func pinnedBeatsUnpinned() async throws {
        let server = AppToolsServer()
        let port = try await server.listen()
        defer { server.stop() }
        let harness = await Harness(inApp: server)
        let unpinned = FakeToolsApp(port: port)
        try await unpinned.hello(id: "u", name: "unpinned", tools: ["who"])
        _ = await unpinned.receive()
        let pinned = FakeToolsApp(port: port)
        try await pinned.hello(id: "p", name: "pinned", udid: "SIM-1", tools: ["who"])
        _ = await pinned.receive()
        #expect(await eventually { server.apps().count == 2 })
        async let result = harness.call("app_call", ["tool": "who", "device": "SIM-1"])
        _ = try await answer(pinned, value: "pinned")
        #expect(try await result.text == "pinned")
    }

    @Test("app_events lists what apps announced")
    func events() async throws {
        let server = AppToolsServer()
        let port = try await server.listen()
        defer { server.stop() }
        let harness = await Harness(inApp: server)
        #expect(try await harness.call("app_events").text.contains("No app has announced"))
        let app = FakeToolsApp(port: port)
        try await app.hello(name: "weather")
        _ = await app.receive()
        try await app.send(["type": "event", "name": "route", "data": ["to": "/a"]])
        #expect(await eventually { !server.events().isEmpty })
        let text = try await harness.call("app_events").text
        #expect(text.contains("weather  route"))
        #expect(text.contains("\"to\":\"/a\""))
    }

    /// Answers every call of a fake app with what `values` says for its tool, until the app is closed.
    private func answering(_ app: FakeToolsApp, _ values: [String: JSONValue]) -> Task<Void, Never> {
        Task {
            while let message = try? await app.task.receive() {
                guard case .string(let text) = message, let call = try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)),
                      call["type"] == "call" else { continue }
                let value = values[call["tool"]?.string ?? ""] ?? .null
                try? await app.send(["type": "result", "id": .string(call["id"]?.string ?? ""), "ok": true, "value": value])
            }
        }
    }

    @Test("calls made while a flow is recorded are steps, a failed check is not, and the flow plays again")
    func flowsRecordAndPlayCalls() async throws {
        let server = AppToolsServer()
        let port = try await server.listen()
        defer { server.stop() }
        let harness = await Harness(inApp: server)
        let app = FakeToolsApp(port: port)
        try await app.hello(platform: "android", tools: ["nav.go", "nav.current"])
        _ = await app.receive()
        #expect(await eventually { server.apps().count == 1 })
        let answers = answering(app, ["nav.go": "ok", "nav.current": "/settings"])
        defer { answers.cancel(); app.close() }

        let started = try await harness.call("flow_record_start", ["device": "emulator-5554", "app": "com.example"])
        #expect(!started.isError, "\(started.text)")
        #expect(!(try await harness.call("app_call", ["tool": "nav.go", "args": ["/settings"]])).isError)
        #expect(!(try await harness.call("app_call", ["tool": "nav.current", "expect": "/settings"])).isError)
        let wrong = try await harness.call("app_call", ["tool": "nav.current", "expect": "/home"])
        #expect(wrong.isError)
        #expect(wrong.text.contains("not what was expected"))
        let stopped = try await harness.call("flow_record_stop")
        #expect(stopped.text.hasPrefix("Recorded 2 steps."), "\(stopped.text)")
        let steps = try await harness.call("flow_steps")
        #expect(steps.text.contains("1. Call nav.go(\"/settings\")"))
        #expect(steps.text.contains("2. Check nav.current = \"/settings\""))

        // played again on the device: the calls go to the app, and a check that fails stops it
        let began = ContinuousClock.now
        let played = try await harness.call("flow_replay", ["device": "emulator-5554"])
        #expect(!played.isError, "\(played.text)")
        #expect(played.text.contains("Played 2 steps"))
        // a flow of calls only does not start the app and wait for it: nothing on the screen is touched
        #expect(ContinuousClock.now - began < .milliseconds(600))
        #expect(!harness.runner.commands.contains { $0.contains("com.example") })
        let json = Flow(steps: [.assertCall(tool: "nav.current", args: [], equals: "/home", contains: nil)])
        _ = try await harness.call("flow_import", ["json": .string(String(decoding: try json.json(), as: UTF8.self))])
        let failed = try await harness.call("flow_replay", ["device": "emulator-5554"])
        #expect(failed.isError)
        #expect(failed.text.contains("Step 1"))
        #expect(failed.text.contains("not what the flow expects"))
    }

    @Test("a call is not recorded when the flow is of another device")
    func noStepOnAnotherDevice() async throws {
        let server = AppToolsServer()
        let port = try await server.listen()
        defer { server.stop() }
        let harness = await Harness(inApp: server)
        let app = FakeToolsApp(port: port)
        try await app.hello(name: "weather", udid: "SIM-1", tools: ["ping"])
        _ = await app.receive()
        #expect(await eventually { server.apps().count == 1 })
        let answers = answering(app, ["ping": "pong"])
        defer { answers.cancel(); app.close() }
        _ = try await harness.call("flow_record_start", ["device": "emulator-5554"])
        #expect(!(try await harness.call("app_call", ["tool": "ping"])).isError)
        #expect(try await harness.call("flow_record_stop").text.hasPrefix("Recorded 0 steps."))
    }

    @Test("app_flow_run runs a flow file against the app, and a directory in order with bail")
    func runsScriptFlows() async throws {
        let server = AppToolsServer()
        let port = try await server.listen()
        defer { server.stop() }
        let harness = await Harness(inApp: server)
        let app = FakeToolsApp(port: port)
        try await app.hello(platform: "android", tools: ["ui.go", "ui.fail", "bridge.restore"])
        _ = await app.receive()
        #expect(await eventually { server.apps().count == 1 })
        let answers = answering(app, ["ui.go": "ok", "bridge.restore": [:]])
        defer { answers.cancel(); app.close() }

        let inline = try await harness.call("app_flow_run", ["source": "export default async ({ step }) => { await step('go there', 'ui.go', 1); };"])
        #expect(!inline.isError, "\(inline.text)")
        #expect(inline.text.contains("01 go there"))
        #expect(inline.text.contains("02 restore"))
        #expect(inline.text.contains("2 steps"))

        let directory = NSTemporaryDirectory() + "flows-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: directory) }
        try "export default async ({ step }) => { await step('first', 'ui.go'); };".write(toFile: directory + "/a.flow.mjs", atomically: true, encoding: .utf8)
        try "export default async () => { throw new Error('second broke'); };".write(toFile: directory + "/b.flow.mjs", atomically: true, encoding: .utf8)
        try "export default async ({ step }) => { await step('third', 'ui.go'); };".write(toFile: directory + "/c.flow.mjs", atomically: true, encoding: .utf8)
        let bailed = try await harness.call("app_flow_run", ["path": .string(directory), "bail": true])
        #expect(bailed.isError)
        #expect(bailed.text.contains("   FAILED: second broke"))
        #expect(bailed.text.contains("3 flows: 1 passed, 1 failed, 1 skipped"))

        let missing = try await harness.call("app_flow_run", ["path": .string(directory + "/nope")])
        #expect(missing.isError)
        #expect(missing.text.contains("does not exist"))
        #expect(try await harness.call("app_flow_run").isError)
    }

    @Test("a flow of the endpoint is run in the app the request names")
    func flowRunnerOfTheEndpoint() async throws {
        let server = AppToolsServer()
        let port = try await server.listen()
        defer { server.stop() }
        let harness = await Harness(inApp: server)
        let app = FakeToolsApp(port: port)
        try await app.hello(tools: ["ui.go"])
        _ = await app.receive()
        #expect(await eventually { server.apps().count == 1 })
        let answers = answering(app, ["ui.go": "ok"])
        defer { answers.cancel(); app.close() }
        let run = harness.mcp.flowRunner()
        let body = try JSONEncoder().encode(["source": "export default async ({ step }) => { await step('go', 'ui.go'); };"])
        let outcome = await run(body)
        #expect(outcome.passed, "\(outcome.text)")
        #expect(outcome.text.contains("01 go"))
        let bad = await run(Data("not json".utf8))
        #expect(!bad.passed)
        #expect(bad.text.contains("path or a source"))
    }

    @Test("the tools are not offered when Deckhand has no app channel")
    func notOffered() async throws {
        let harness = await Harness()
        let names = try await harness.server.handle(Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#.utf8))
            .flatMap { try? JSONDecoder().decode(JSONValue.self, from: $0) }?["result"]?["tools"]?.array?.compactMap { $0["name"]?.string } ?? []
        #expect(!names.contains("app_call"))
        #expect(names.contains("list_devices"))
    }
}
