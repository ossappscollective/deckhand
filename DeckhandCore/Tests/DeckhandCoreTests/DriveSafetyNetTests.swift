import Foundation
import Testing
@testable import DeckhandCore

private func tempFolder() throws -> String {
    let path = NSTemporaryDirectory() + "dh-safety-\(UUID().uuidString)"
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    return path
}

/// A program that records its arguments (a NUL after each) in the file `out` next to it.
private func recordingProgram(in folder: String) throws -> String {
    let path = folder + "/fake umount"
    let script = "#!/bin/sh\nfor argument in \"$@\"; do printf '%s\\0' \"$argument\" >> \"$(dirname \"$0\")/out\"; done\n"
    try script.write(toFile: path, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    return path
}

private func arguments(in file: String) -> [String] {
    guard let data = FileManager.default.contents(atPath: file) else { return [] }
    return data.split(separator: 0, omittingEmptySubsequences: true).map { String(decoding: $0, as: UTF8.self) }
}

/// The pid of a process that has ended.
private func deadPID() throws -> Int32 {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/true")
    try process.run()
    process.waitUntilExit()
    return process.processIdentifier
}

private let hostileMountPoints = [
    "/Volumes/it's a \"Pixel\"",
    "/Volumes/a'; touch PWNED1; echo '",
    "/Volumes/$(touch PWNED2)",
    "/Volumes/`touch PWNED3`",
    "/Volumes/line\nbreak; touch PWNED4",
    "/Volumes/back\\slash $HOME * ? [a]",
    "/Volumes/-f",
    "/Volumes/ünï cödé 📱",
    "/Volumes/'",
    "/Volumes/'''",
    "/Volumes/ ; rm -rf / ; #",
]

@Suite(.timeLimit(.minutes(1)))
struct DriveWatchdogScriptTests {
    @Test func quotingKeepsEverythingInsideOneWord() {
        #expect(DriveWatchdogScript.quote("/Volumes/Pixel 8") == "'/Volumes/Pixel 8'")
        #expect(DriveWatchdogScript.quote("it's") == "'it'\\''s'")
        #expect(DriveWatchdogScript.quote("") == "''")
        #expect(DriveWatchdogScript.quote("a\0b") == "'ab'")
    }

    @Test func theScriptWaitsForTheAppThenUnmountsEachMountPoint() {
        let script = DriveWatchdogScript.make(parentPID: 123, mounts: [
            DriveWatchedMount(mountPoint: "/Volumes/A", removeFolder: true),
            DriveWatchedMount(mountPoint: "/Volumes/B", removeFolder: false),
        ])
        #expect(script.hasPrefix("while kill -0 123 2>/dev/null; do '/bin/sleep' 1; done; "))
        #expect(script.contains("'/sbin/umount' -f '/Volumes/A'"))
        #expect(script.contains("'/bin/rmdir' '/Volumes/A'"))
        #expect(script.contains("'/sbin/umount' -f '/Volumes/B'"))
        #expect(!script.contains("rmdir' '/Volumes/B'"))
    }

    @Test func aRelativePathIsNotPutInTheScript() {
        let script = DriveWatchdogScript.make(parentPID: 1, mounts: [DriveWatchedMount(mountPoint: "Pixel", removeFolder: true)])
        #expect(!script.contains("umount"))
    }

    @Test func hostileNamesReachTheUnmountAsPlainArguments() async throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let program = try recordingProgram(in: folder)
        let output = folder + "/out"
        let script = DriveWatchdogScript.make(
            parentPID: try deadPID(), mounts: hostileMountPoints.map { DriveWatchedMount(mountPoint: $0, removeFolder: false) }, umount: program)

        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        shell.arguments = ["-c", script]
        shell.currentDirectoryURL = URL(fileURLWithPath: folder)
        shell.environment = ["PATH": "/usr/bin:/bin"]
        try shell.run()
        shell.waitUntilExit()

        #expect(shell.terminationStatus == 0)
        #expect(arguments(in: output) == hostileMountPoints.flatMap { ["-f", $0] })
        for name in ["PWNED1", "PWNED2", "PWNED3", "PWNED4"] {
            #expect(!FileManager.default.fileExists(atPath: folder + "/" + name), "\(name) was made")
        }
    }

    @Test func aFolderIsRemovedOnlyWhenAsked() async throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let program = try recordingProgram(in: folder)
        try FileManager.default.createDirectory(atPath: folder + "/gone", withIntermediateDirectories: false)
        try FileManager.default.createDirectory(atPath: folder + "/kept", withIntermediateDirectories: false)
        let script = DriveWatchdogScript.make(parentPID: try deadPID(), mounts: [
            DriveWatchedMount(mountPoint: folder + "/gone", removeFolder: true),
            DriveWatchedMount(mountPoint: folder + "/kept", removeFolder: false),
        ], umount: program)
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        shell.arguments = ["-c", script]
        shell.environment = ["PATH": "/usr/bin:/bin"]
        try shell.run()
        shell.waitUntilExit()
        #expect(!FileManager.default.fileExists(atPath: folder + "/gone"))
        #expect(FileManager.default.fileExists(atPath: folder + "/kept"))
    }
}

@Suite(.timeLimit(.minutes(1)))
struct ShellDriveWatchdogTests {
    @Test func theAppDyingMakesItUnmount() async throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let program = try recordingProgram(in: folder)
        let output = folder + "/out"

        let app = Process()   // stands in for the app
        app.executableURL = URL(fileURLWithPath: "/bin/sleep")
        app.arguments = ["300"]
        try app.run()
        let watchdog = ShellDriveWatchdog(umount: program)
        await watchdog.watch([DriveWatchedMount(mountPoint: "/Volumes/Pixel 8", removeFolder: false)], parentPID: app.processIdentifier)
        #expect(await watchdog.isRunning)
        try await Task.sleep(for: .milliseconds(1500))
        #expect(arguments(in: output).isEmpty, "it unmounted while the app was alive")

        app.terminate()
        app.waitUntilExit()
        for _ in 0..<80 where arguments(in: output).isEmpty { try await Task.sleep(for: .milliseconds(100)) }
        #expect(arguments(in: output) == ["-f", "/Volumes/Pixel 8"])
        await watchdog.stop()
    }

    @Test func aCleanQuitEndsTheWatchdogWithoutUnmounting() async throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let program = try recordingProgram(in: folder)
        let app = Process()
        app.executableURL = URL(fileURLWithPath: "/bin/sleep")
        app.arguments = ["300"]
        try app.run()
        defer { app.terminate() }
        let watchdog = ShellDriveWatchdog(umount: program)
        await watchdog.watch([DriveWatchedMount(mountPoint: "/Volumes/x", removeFolder: false)], parentPID: app.processIdentifier)
        await watchdog.stop()
        #expect(await !watchdog.isRunning)
        app.terminate()
        app.waitUntilExit()
        try await Task.sleep(for: .milliseconds(1500))
        #expect(arguments(in: folder + "/out").isEmpty)
    }

    @Test func aChangeOfMountsReplacesTheWatcherAndNothingEndsIt() async throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let program = try recordingProgram(in: folder)
        let app = Process()
        app.executableURL = URL(fileURLWithPath: "/bin/sleep")
        app.arguments = ["300"]
        try app.run()
        defer { app.terminate() }
        let watchdog = ShellDriveWatchdog(umount: program)
        let pid = app.processIdentifier
        await watchdog.watch([DriveWatchedMount(mountPoint: "/Volumes/a", removeFolder: false)], parentPID: pid)
        await watchdog.watch([DriveWatchedMount(mountPoint: "/Volumes/a", removeFolder: false)], parentPID: pid)   // the same: kept
        await watchdog.watch([DriveWatchedMount(mountPoint: "/Volumes/a", removeFolder: false),
                              DriveWatchedMount(mountPoint: "/Volumes/b", removeFolder: false)], parentPID: pid)
        #expect(await watchdog.isRunning)
        await watchdog.watch([], parentPID: pid)
        #expect(await !watchdog.isRunning)
    }
}

@Suite(.timeLimit(.minutes(1)))
struct DriveRegistryTests {
    private let when = Date(timeIntervalSince1970: 1_700_000_000)

    @Test func theRegistryIsAFileThatSurvivesARestart() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let path = folder + "/Deckhand/drives.json"
        let store = FileDriveRegistryStore(path: path)
        #expect(store.load().isEmpty)
        let entries = [
            DriveRegistryEntry(serial: "emulator-5554", mountPoint: "/Volumes/Pixel 8", port: 50123, pid: 321, createdFolder: true, started: when),
            DriveRegistryEntry(serial: "R5CT", mountPoint: "/Volumes/it's", port: 50124, pid: 321, createdFolder: false, started: when),
        ]
        try store.save(entries)
        #expect(FileDriveRegistryStore(path: path).load() == entries)
        try store.save([])
        #expect(!FileManager.default.fileExists(atPath: path))
        #expect(store.load().isEmpty)
    }

    @Test func aFileThatIsNotTheRegistryIsEmpty() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        try "not json".write(toFile: folder + "/drives.json", atomically: true, encoding: .utf8)
        #expect(FileDriveRegistryStore(path: folder + "/drives.json").load().isEmpty)
    }

    @Test func theDefaultPlaceIsInApplicationSupport() {
        #expect(FileDriveRegistryStore.defaultPath.hasSuffix("/Library/Application Support/Deckhand/drives.json"))
    }
}

@Suite(.timeLimit(.minutes(1)))
struct DriveSafetyNetTests {
    private func net(registry: [DriveRegistryEntry] = []) -> (DriveSafetyNet, FakeDriveStore, FakeDriveWatchdog, DriveCallLog) {
        let log = DriveCallLog()
        let store = FakeDriveStore(log: log, entries: registry)
        let watchdog = FakeDriveWatchdog(log: log)
        return (DriveSafetyNet(store: store, watchdog: watchdog, pid: 77), store, watchdog, log)
    }

    @Test func armingWritesTheMountPointDownAndWatchesIt() async throws {
        let (net, store, watchdog, log) = net()
        try await net.arm(serial: "s1", mountPoint: "/Volumes/A", port: 5001, createdFolder: true)
        let entry = try #require(store.saved.first)
        #expect(entry.serial == "s1" && entry.mountPoint == "/Volumes/A" && entry.port == 5001 && entry.pid == 77 && entry.createdFolder)
        #expect(watchdog.watched.last == FakeDriveWatchdog.Call(mounts: [DriveWatchedMount(mountPoint: "/Volumes/A", removeFolder: true)], pid: 77))
        #expect(log.entries == ["registry.save /Volumes/A", "watchdog /Volumes/A"])
    }

    @Test func disarmingForgetsItAndEndsTheWatch() async throws {
        let (net, store, watchdog, _) = net()
        try await net.arm(serial: "s1", mountPoint: "/Volumes/A", port: 5001, createdFolder: true)
        try await net.arm(serial: "s2", mountPoint: "/Volumes/B", port: 5002, createdFolder: true)
        await net.disarm(mountPoint: "/Volumes/A")
        #expect(store.saved.map(\.mountPoint) == ["/Volumes/B"])
        #expect(watchdog.lastWatched == ["/Volumes/B"])
        await net.disarm(mountPoint: "/Volumes/B")
        #expect(store.saved.isEmpty)
        #expect(watchdog.lastWatched == [])
    }

    @Test func aMountPointThatCannotBeWrittenDownIsNotWatchedEither() async {
        let (net, store, watchdog, _) = net()
        store.failsToSave = true
        await #expect(throws: DriveMountError.self) { try await net.arm(serial: "s1", mountPoint: "/Volumes/A", port: 1, createdFolder: true) }
        #expect(watchdog.watched.isEmpty)
    }

    @Test func whatAnEarlierRunLeftIsKeptButNotWatched() async throws {
        let old = DriveRegistryEntry(serial: "old", mountPoint: "/Volumes/Old", port: 9, pid: 5, createdFolder: true)
        let (net, store, watchdog, _) = net(registry: [old])
        #expect(await net.inheritedEntries() == [old])
        try await net.arm(serial: "s1", mountPoint: "/Volumes/A", port: 5001, createdFolder: true)
        #expect(Set(store.saved.map(\.mountPoint)) == ["/Volumes/Old", "/Volumes/A"])
        #expect(watchdog.lastWatched == ["/Volumes/A"])
        #expect(await net.inheritedEntries() == [old])
        await net.disarm(mountPoint: "/Volumes/Old")
        #expect(await net.inheritedEntries().isEmpty)
        #expect(watchdog.lastWatched == ["/Volumes/A"])
    }

    @Test func armingTheSamePlaceAgainReplacesTheEntry() async throws {
        let (net, store, _, _) = net()
        try await net.arm(serial: "s1", mountPoint: "/Volumes/A", port: 5001, createdFolder: true)
        try await net.arm(serial: "s1", mountPoint: "/Volumes/A", port: 5002, createdFolder: true)
        #expect(store.saved.map(\.port) == [5002])
    }

    @Test func aCleanQuitStopsTheWatchdog() async {
        let (net, _, watchdog, _) = net()
        await net.shutdown()
        #expect(watchdog.stops == 1)
    }
}
