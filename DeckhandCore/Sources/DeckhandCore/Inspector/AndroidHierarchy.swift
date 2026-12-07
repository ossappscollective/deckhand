import Foundation

public enum HierarchyError: Error, Equatable, CustomStringConvertible, Sendable {
    case notBuilt
    case failed(String)
    /// The reader is there and had nothing to read at that moment (no window is in front while one opens or closes): ask again.
    case noScreen(String)

    public var description: String {
        switch self {
        case .notBuilt: "This build of Deckhand has no screen reader for Android. DeckhandInspectorAndroid/build.sh makes it."
        case .failed(let reason), .noScreen(let reason): reason
        }
    }
}

/// What the reader of a device is talked to through: lines to it, and lines back.
public protocol HierarchyLink: Sendable {
    func send(_ line: String) async throws
    /// The next line it said, or nil when it has ended.
    func readLine() async throws -> String?
    func close() async
}

/// A reader of Android's accessibility tree that stays connected. `uiautomator dump` starts a process and waits for the screen to
/// be still, two seconds for each tap of a recording to find the element it is on; this runs a small program on the device for as
/// long as it is wanted (`DeckhandInspectorAndroid/java/com/deckhand/hierarchy`), which answers in milliseconds, and answers with
/// the screen as it is at that moment.
///
/// Only one program can use Android's UI automation at a time: while a reader is on a device, `uiautomator dump` and test
/// runners (Maestro, Appium) cannot, so Deckhand runs it only while it is needed (a recording) and stops it after.
public final class AndroidHierarchy: @unchecked Sendable {
    typealias Connect = @Sendable (_ adb: String, _ arguments: [String]) async throws -> any HierarchyLink

    private let archive: AndroidInspector
    private let runner: any ShellRunner
    private let locateSDK: @Sendable () -> AndroidSDK?
    private let connect: Connect
    private let lock = NSLock()
    private var sessions: [String: Session] = [:]

    public init(archive: AndroidInspector, runner: any ShellRunner = ProcessShellRunner(),
                locateSDK: @escaping @Sendable () -> AndroidSDK?) {
        self.archive = archive
        self.runner = runner
        self.locateSDK = locateSDK
        connect = { adb, arguments in try ProcessHierarchyLink(executable: adb, arguments: arguments) }
    }

    init(archive: AndroidInspector, runner: any ShellRunner, locateSDK: @escaping @Sendable () -> AndroidSDK?, connect: @escaping Connect) {
        self.archive = archive
        self.runner = runner
        self.locateSDK = locateSDK
        self.connect = connect
    }

    public func isRunning(_ device: Device) -> Bool { lock.withLock { sessions[device.id] != nil } }

    /// Puts the reader on the device and waits for it to be connected. Says why when it cannot: an Android before 9, or one with
    /// UI automation held by another program, is read the slow way.
    public func start(_ device: Device) async throws {
        guard !isRunning(device) else { return }
        guard let sdk = locateSDK() else { throw HierarchyError.failed("Android SDK not found — set path in Settings") }
        guard let serial = device.serial else { throw HierarchyError.failed("\(device.name) is not running") }
        let (version, directory): (String, String)
        do {
            (version, directory) = try archive.extract()
        } catch is AndroidInspectorError {
            throw HierarchyError.notBuilt
        }
        let dex = directory + "/hierarchy.dex"
        guard FileManager.default.fileExists(atPath: dex) else { throw HierarchyError.notBuilt }
        let remote = "/data/local/tmp/deckhand-hierarchy-\(version).dex"
        _ = try await runner.run(sdk.adbPath, ["-s", serial, "push", dex, remote])
        let link = try await connect(sdk.adbPath, ["-s", serial, "shell",
            "CLASSPATH=\(remote):/system/framework/uiautomator.jar app_process /system/bin com.deckhand.hierarchy.Server"])
        do {
            let first = try await withDeadline(.seconds(10), "the screen reader") { try await link.readLine() }
            guard first == "ready" else {
                throw HierarchyError.failed(first.map { $0.hasPrefix("failed ") ? String($0.dropFirst(7)) : $0 }
                    ?? "the screen reader ended before it was ready")
            }
        } catch {
            await link.close()
            throw error
        }
        lock.withLock { sessions[device.id] = Session(link: link) }
    }

    /// The tree of the window in front as `uiautomator dump` writes it.
    public func dump(_ device: Device) async throws -> String {
        guard let session = lock.withLock({ sessions[device.id] }) else { throw HierarchyError.failed("no screen reader runs on \(device.name)") }
        do {
            return try await session.dump()
        } catch let error as HierarchyError {
            // a screen that was not there for a moment is no reason to give the reader up; one that did not answer is
            if case .noScreen = error { throw error }
            stop(device)
            throw error
        } catch {
            stop(device)
            throw error
        }
    }

    public func stop(_ device: Device) {
        guard let session = lock.withLock({ sessions.removeValue(forKey: device.id) }) else { return }
        Task { await session.link.close() }
    }

    /// For quitting.
    public func stopAll() {
        let all = lock.withLock { () -> [Session] in
            defer { sessions = [:] }
            return Array(sessions.values)
        }
        for session in all { Task { await session.link.close() } }
    }

    /// One device's reader, asked one thing at a time.
    private actor Session {
        let link: any HierarchyLink

        init(link: any HierarchyLink) { self.link = link }

        func dump() async throws -> String {
            try await link.send("dump")
            let link = link
            let rows = try await withDeadline(.seconds(10), "the screen reader") { () -> [String] in
                var rows: [String] = []
                while let line = try await link.readLine() {
                    if line == "---END---" { return rows }
                    rows.append(line)
                }
                throw HierarchyError.failed("the screen reader ended")
            }
            let text = rows.joined(separator: "\n")
            if text.hasPrefix("error ") { throw HierarchyError.noScreen(String(text.dropFirst(6))) }
            return text
        }
    }
}

/// Lines that arrive on one thread and are waited for on another. A wait that is cancelled ends with nil, as the end does.
final class LineQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var rows: [String] = []
    private var waiter: CheckedContinuation<String?, Never>?
    private var isFinished = false

    func push(_ row: String) {
        let waiting = lock.withLock { () -> CheckedContinuation<String?, Never>? in
            guard let waiter else {
                rows.append(row)
                return nil
            }
            self.waiter = nil
            return waiter
        }
        waiting?.resume(returning: row)
    }

    func finish() {
        let waiting = lock.withLock { () -> CheckedContinuation<String?, Never>? in
            isFinished = true
            defer { waiter = nil }
            return waiter
        }
        waiting?.resume(returning: nil)
    }

    func next() async -> String? {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
                let ready = lock.withLock { () -> (answer: String?, now: Bool) in
                    if !rows.isEmpty { return (rows.removeFirst(), true) }
                    if isFinished { return (nil, true) }
                    waiter = continuation
                    return (nil, false)
                }
                if ready.now { continuation.resume(returning: ready.answer) }
            }
        } onCancel: {
            let waiting = lock.withLock { () -> CheckedContinuation<String?, Never>? in
                defer { waiter = nil }
                return waiter
            }
            waiting?.resume(returning: nil)
        }
    }
}

/// The reader as a process of this Mac: `adb shell` running it, its output read line by line.
final class ProcessHierarchyLink: HierarchyLink, @unchecked Sendable {
    private let process = Process()
    private let input = Pipe()
    private let queue = LineQueue()
    private let lock = NSLock()
    private var isClosed = false

    init(executable: String, arguments: [String]) throws {
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let queue = queue
        let buffer = LineBuffer(queue)
        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                queue.finish()
            } else {
                buffer.push(data)
            }
        }
        try process.run()
        ChildProcesses.shared.track(process)
    }

    func send(_ line: String) async throws {
        try input.fileHandleForWriting.write(contentsOf: Data((line + "\n").utf8))
    }

    func readLine() async throws -> String? { await queue.next() }

    func close() async {
        let first = lock.withLock { () -> Bool in
            defer { isClosed = true }
            return !isClosed
        }
        guard first else { return }
        // asked to quit; a reader that does not hear it ends with its input
        try? input.fileHandleForWriting.write(contentsOf: Data("quit\n".utf8))
        try? input.fileHandleForWriting.close()
        if process.isRunning { process.terminate() }
        ChildProcesses.shared.untrack(process)
        queue.finish()
    }

    /// Cuts what comes in at the line ends.
    private final class LineBuffer: @unchecked Sendable {
        private let queue: LineQueue
        private let lock = NSLock()
        private var pending = Data()

        init(_ queue: LineQueue) { self.queue = queue }

        func push(_ data: Data) {
            let ready = lock.withLock { () -> [String] in
                pending.append(data)
                var rows: [String] = []
                while let end = pending.firstIndex(of: 0x0A) {
                    rows.append(String(decoding: pending[pending.startIndex..<end], as: UTF8.self))
                    pending.removeSubrange(pending.startIndex...end)
                }
                return rows
            }
            for row in ready { queue.push(row) }
        }
    }
}
