import Foundation
import Testing
@testable import DeckhandCore

private let safari = "/private/var/run/cryptexd/RuntimeRoot/Applications/MobileSafari.app/MobileSafari"

private func logLine(pid: Int = 71494, path: String = safari, subsystem: String = "com.apple.cameracapture",
                     message: String = "<<<< AVCaptureDevice >>>> _registerVideoDevicesOnce: Did not find front wide camera.") -> String {
    let entry: [String: Any] = ["processID": pid, "processImagePath": path, "subsystem": subsystem, "eventMessage": message]
    return String(decoding: try! JSONSerialization.data(withJSONObject: entry), as: UTF8.self)
}

@Suite("Camera requests")
struct CameraRequestTests {
    @Test("an app that lists the cameras is a request, named after its bundle")
    func appRequest() {
        let request = CameraRequestParser.request(fromLine: logLine()) { _ in "com.apple.mobilesafari" }
        #expect(request == CameraRequest(pid: 71494, appName: "MobileSafari", bundleId: "com.apple.mobilesafari"))
    }

    @Test("a new capture session is a request too, so a second opening of the camera screen is told")
    func newSession() {
        let message = "<<<< AVCaptureSession >>>> -[AVCaptureSession init]: (0x116afea70) called"
        let request = CameraRequestParser.request(fromLine: logLine(message: message)) { _ in "x" }
        #expect(request?.pid == 71494)
        #expect(CameraRequestParser.predicate.contains("-[AVCaptureSession init]"))
        #expect(CameraRequestParser.predicate.contains("_registerVideoDevicesOnce"))
    }

    @Test("other lines of the camera framework are not")
    func otherLines() {
        #expect(CameraRequestParser.request(fromLine: logLine(message: "_setUpCameraHistoryOnce: changed")) { _ in "x" } == nil)
        #expect(CameraRequestParser.request(fromLine: logLine(subsystem: "com.apple.TCC")) { _ in "x" } == nil)
        #expect(CameraRequestParser.request(fromLine: "not json") { _ in "x" } == nil)
    }

    @Test("daemons and extensions are not asked about")
    func notApps() {
        #expect(CameraRequestParser.request(fromLine: logLine(path: "/usr/libexec/mediaserverd")) { _ in "x" } == nil)
        let extensionPath = "/Containers/Bundle/Application/ABC/Foo.app/PlugIns/Share.appex/Share"
        #expect(CameraRequestParser.request(fromLine: logLine(path: extensionPath)) { _ in "x" } == nil)
    }

    @Test("an app whose bundle cannot be read is still reported, by name")
    func unreadableBundle() {
        let request = CameraRequestParser.request(fromLine: logLine(path: "/x/Foo.app/Foo")) { _ in nil }
        #expect(request?.appName == "Foo")
        #expect(request?.bundleId == nil)
    }

    @Test("the watcher reports a process once per burst, whatever it logs and however the lines are cut")
    func watcher() async {
        let lines = logLine(pid: 1) + "\n" + logLine(pid: 1) + "\n" + logLine(pid: 2, path: "/x/Foo.app/Foo") + "\n"
        let bytes = Array(lines.utf8)
        let chunks = [Data(bytes[0..<40]), Data(bytes[40..<(bytes.count - 5)]), Data(bytes[(bytes.count - 5)...])]
        let received = Received()
        let watcher = CameraRequestWatcher(udid: "UDID", streamer: ChunkStreamer(chunks: chunks), bundleIdentifier: { _ in nil })
        watcher.start { received.add($0.pid) }
        for _ in 0..<100 where received.pids.count < 2 { try? await Task.sleep(for: .milliseconds(10)) }
        watcher.stop()
        #expect(received.pids == [1, 2])
    }

    @Test("an app that opens the camera screen again after the quiet period is reported again")
    func reportedAgainAfterTheQuietPeriod() async {
        let clock = Clock()
        let line = Data((logLine(pid: 7) + "\n").utf8)
        // the clock moves just before the watcher is handed a line, which it asks for once it is done with the one before
        let streamer = SteppedStreamer(steps: [(0, line),     // first opening
                                               (1, line),     // more lines of the same opening
                                               (10, line)],   // the next opening
                                       clock: clock)
        let received = Received()
        let watcher = CameraRequestWatcher(udid: "UDID", streamer: streamer, quietPeriod: 3, now: { clock.now },
                                           bundleIdentifier: { _ in nil })
        watcher.start { received.add($0.pid) }
        for _ in 0..<500 where received.pids.count < 2 { try? await Task.sleep(for: .milliseconds(10)) }
        watcher.stop()
        #expect(received.pids == [7, 7])
    }

    @Test("it listens to the camera framework of that simulator only")
    func command() async {
        let streamer = RecordingStreamer()
        let watcher = CameraRequestWatcher(udid: "ABC", streamer: streamer)
        watcher.start { _ in }
        for _ in 0..<100 where streamer.arguments == nil { try? await Task.sleep(for: .milliseconds(10)) }
        watcher.stop()
        #expect(streamer.arguments?.prefix(5) == ["simctl", "spawn", "ABC", "log", "stream"])
        #expect(streamer.arguments?.last == CameraRequestParser.predicate)
    }
}

private final class Received: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Int] = []
    var pids: [Int] { lock.withLock { values } }
    func add(_ pid: Int) { lock.withLock { values.append(pid) } }
}

private struct ChunkStreamer: ByteStreaming {
    let chunks: [Data]
    func stream(_ executable: String, _ arguments: [String]) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { continuation in
            for chunk in chunks { continuation.yield(chunk) }
            continuation.finish()
        }
    }
}

private final class RecordingStreamer: ByteStreaming, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String]?
    var arguments: [String]? { lock.withLock { recorded } }
    func stream(_ executable: String, _ arguments: [String]) -> AsyncThrowingStream<Data, Error> {
        lock.withLock { recorded = arguments }
        return AsyncThrowingStream { $0.finish() }
    }
}

@Suite("Process start")
struct ProcessStartTests {
    @Test("a running process began before now, and a missing one has no start")
    func start() throws {
        let began = try #require(ProcessStart.date(ofPid: Int(ProcessInfo.processInfo.processIdentifier)))
        #expect(began <= Date())
        #expect(began > Date().addingTimeInterval(-60 * 60 * 24 * 365))
        #expect(ProcessStart.date(ofPid: 999_999) == nil)
    }
}

@Suite("Bundle identifier of a simulator app")
struct SimulatorAppBundleTests {
    @Test("it is read from the Info.plist of the app next to the executable")
    func fromInfoPlist() throws {
        let root = NSTemporaryDirectory() + "deckhand-app-\(UUID().uuidString)"
        let app = root + "/Containers/Bundle/Application/GUID/Demo.app"
        try FileManager.default.createDirectory(atPath: app, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: root) }
        try (["CFBundleIdentifier": "com.example.demo"] as NSDictionary).write(to: URL(fileURLWithPath: app + "/Info.plist"))
        #expect(CameraRequestParser.bundleIdentifier(ofExecutableAt: app + "/Demo") == "com.example.demo")
        #expect(CameraRequestParser.bundleIdentifier(ofExecutableAt: root + "/Other.app/Other") == nil)
    }
}

private final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var date = Date(timeIntervalSince1970: 1_000_000)
    var now: Date { lock.withLock { date } }
    func advance(_ seconds: TimeInterval) { lock.withLock { date += seconds } }
}

/// A stream the test feeds one chunk at a time, and waits for each to be read before going on.
private final class ScriptedStreamer: ByteStreaming, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: AsyncThrowingStream<Data, Error>.Continuation?
    func stream(_ executable: String, _ arguments: [String]) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { continuation in lock.withLock { self.continuation = continuation } }
    }
    func send(_ data: Data) {
        // the watcher subscribes on its own task: wait for it
        for _ in 0..<200 where lock.withLock({ continuation }) == nil { Thread.sleep(forTimeInterval: 0.005) }
        lock.withLock { continuation }?.yield(data)
        Thread.sleep(forTimeInterval: 0.03)
    }
}

/// A stream that hands out its chunks one at a time, moving the clock before each. Nothing is timed by sleeping, so a slow
/// machine cannot make the watcher see two chunks at the same time.
private final class SteppedStreamer: ByteStreaming, @unchecked Sendable {
    private let lock = NSLock()
    private var steps: [(advance: TimeInterval, data: Data)]
    private let clock: Clock

    init(steps: [(TimeInterval, Data)], clock: Clock) {
        self.steps = steps.map { (advance: $0.0, data: $0.1) }
        self.clock = clock
    }

    func stream(_ executable: String, _ arguments: [String]) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream(unfolding: { [self] in
            guard let step = lock.withLock({ steps.isEmpty ? nil : steps.removeFirst() }) else { return nil }
            clock.advance(step.advance)
            return step.data
        })
    }
}
