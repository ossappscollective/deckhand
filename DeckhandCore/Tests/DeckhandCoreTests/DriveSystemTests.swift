import Foundation
import Testing
@testable import DeckhandCore

private func makeFolder() throws -> String {
    let path = NSTemporaryDirectory() + "dh-drive-\(UUID().uuidString)"
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    return path
}

@Suite(.timeLimit(.minutes(1)))
struct DriveProcessTests {
    @Test func aCommandsOutputAndStatusComeBack() async {
        let result = await DriveProcess.run("/bin/echo", ["hello"], timeout: 10)
        #expect(result.status == 0)
        #expect(result.output == "hello\n")
        #expect(!result.timedOut)
    }

    @Test func aFailingCommandHasItsStatus() async {
        let result = await DriveProcess.run("/usr/bin/false", [], timeout: 10)
        #expect(result.status == 1)
    }

    @Test func aCommandThatDoesNotFinishIsEnded() async {
        let start = ContinuousClock.now
        let result = await DriveProcess.run("/bin/sleep", ["60"], timeout: 0.3)
        #expect(result.timedOut)
        #expect(ContinuousClock.now - start < .seconds(10))
    }

    @Test func aCommandThatIsNotThereIsAnError() async {
        let result = await DriveProcess.run("/nonexistent/mount_nfs", [], timeout: 10)
        #expect(result.status == 127)
    }

    @Test func aChildThatKeepsTheOutputOpenDoesNotHoldTheAnswer() async {
        let start = ContinuousClock.now
        let result = await DriveProcess.run("/bin/sh", ["-c", "sleep 6 & echo hi"], timeout: 30)
        #expect(result.output == "hi\n")
        #expect(result.status == 0)
        #expect(ContinuousClock.now - start < .seconds(4))
    }

    @Test func aLotOfOutputIsKept() async {
        let result = await DriveProcess.run("/usr/bin/yes", ["abcdefghij"], timeout: 0.5)
        #expect(result.timedOut)
        #expect(result.output.hasPrefix("abcdefghij\nabcdefghij\n"))
    }

    @Test func anArgumentIsNotInterpretedByAShell() async {
        let result = await DriveProcess.run("/bin/echo", ["$(id); `id`; 'x'"], timeout: 10)
        #expect(result.output == "$(id); `id`; 'x'\n")
    }
}

@Suite(.timeLimit(.minutes(1)))
struct SystemDriveFoldersTests {
    private let folders = SystemDriveFolders()

    @Test func aFolderIsMissingEmptyOrOccupied() throws {
        let base = try makeFolder()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let target = base + "/Pixel 8"
        #expect(folders.state(of: target) == .missing)
        try folders.create(target)
        #expect(folders.state(of: target) == .emptyFolder)
        FileManager.default.createFile(atPath: target + "/a", contents: Data())
        #expect(folders.state(of: target) == .occupied)
        #expect(folders.state(of: target + "/a") == .occupied)
    }

    @Test func aLinkIsOccupied() throws {
        let base = try makeFolder()
        defer { try? FileManager.default.removeItem(atPath: base) }
        try FileManager.default.createSymbolicLink(atPath: base + "/link", withDestinationPath: "/")
        #expect(folders.state(of: base + "/link") == .occupied)
    }

    @Test func onlyAnEmptyFolderIsRemoved() throws {
        let base = try makeFolder()
        defer { try? FileManager.default.removeItem(atPath: base) }
        try folders.create(base + "/full")
        FileManager.default.createFile(atPath: base + "/full/a", contents: Data())
        #expect(!folders.removeIfEmpty(base + "/full"))
        #expect(FileManager.default.fileExists(atPath: base + "/full/a"))
        try folders.create(base + "/empty")
        #expect(folders.removeIfEmpty(base + "/empty"))
        #expect(folders.removeIfEmpty(base + "/empty"))   // already gone
    }

    @Test func foldersCanBeMadeBelowAFolderThatIsWritableOrDoesNotExistYet() throws {
        let base = try makeFolder()
        defer { try? FileManager.default.removeItem(atPath: base) }
        #expect(folders.canCreateFolders(in: base))
        #expect(folders.canCreateFolders(in: base + "/not/there/yet"))
    }

    @Test func theMarkerFileIsMadeOnce() throws {
        let base = try makeFolder()
        defer { try? FileManager.default.removeItem(atPath: base) }
        folders.createEmptyFile(at: base + "/.ql_disablethumbnails")
        folders.createEmptyFile(at: base + "/.ql_disablethumbnails")
        #expect(FileManager.default.fileExists(atPath: base + "/.ql_disablethumbnails"))
    }
}
