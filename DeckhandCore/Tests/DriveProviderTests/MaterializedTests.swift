import DriveKit
import Foundation
import Testing
@testable import DriveProvider

private func names(_ changes: ProviderChanges) -> [String] { changes.updated.map(\.name) }

/// A service that has listed the root, `Music` and `DCIM/Camera`, and has been told that the system holds them on disk.
private func fixtureWithMaterializedFolders(perRound: Int = 8) async throws -> Fixture {
    let f = await Fixture.make { _ in } configure: { $0.materializedPollsPerRound = perRound }
    for folder in [ProviderID.root, pid(dev("/Music")), pid(dev("/DCIM")), pid(dev("/DCIM/Camera"))] {
        _ = try await f.service.folderContent(folder, page: nil)
    }
    await f.service.setMaterialized([ProviderID.root, pid(dev("/Music")), pid(dev("/DCIM")), pid(dev("/DCIM/Camera"))])
    return f
}

@Test func aChangeInAFolderTheSystemHoldsOnDiskIsFoundWithoutAnyoneWatching() async throws {
    let f = try await fixtureWithMaterializedFolders()
    #expect(await f.service.watchedFolders.isEmpty)
    let anchor = await f.service.currentAnchor()
    await f.fs.addFile(dev("/Music/two.mp3"), text: "2")
    await f.fs.overwrite(dev("/DCIM/Camera/a.jpg"), Data("a longer picture".utf8))
    await f.service.pollWatched()
    let changes = try await f.service.changes(in: ProviderID.workingSet, since: anchor)
    #expect(Set(names(changes)) == ["two.mp3", "a.jpg"])
}

@Test func foldersTheSystemDoesNotHoldAreNotLookedAt() async throws {
    let f = try await fixtureWithMaterializedFolders()
    await f.service.setMaterialized([pid(dev("/Music"))])
    #expect(await f.service.materializedFolders == [dev("/Music")])
    await f.fs.resetCounters()
    await f.service.pollWatched()
    #expect(await f.fs.listCalls == [dev("/Music")])
    await f.service.setMaterialized([])
    await f.fs.resetCounters()
    await f.service.pollWatched()
    #expect(await f.fs.listCalls.isEmpty)
}

@Test func aFewFoldersAreListedPerRoundAndEachGetsItsTurn() async throws {
    let f = try await fixtureWithMaterializedFolders(perRound: 2)
    var seen: [String] = []
    for _ in 0..<2 {
        await f.fs.resetCounters()
        await f.service.pollWatched()
        let listed = await f.fs.listCalls
        #expect(listed.count == 2)
        seen += listed
    }
    #expect(Set(seen).count == 4, "\(seen)")
}

@Test func anOpenFolderIsListedOnceEvenWhenTheSystemHoldsItToo() async throws {
    let f = try await fixtureWithMaterializedFolders()
    await f.service.beginWatching(pid(dev("/Music")))
    await f.fs.resetCounters()
    await f.service.pollWatched()
    #expect(await f.fs.listCalls.filter { $0 == dev("/Music") }.count == 1)
}

@Test func aFolderThatWasNeverListedGetsItsFirstListingAsTheBase() async throws {
    let f = await Fixture.make()
    await f.service.setMaterialized([pid(dev("/Music"))])
    let anchor = await f.service.currentAnchor()
    await f.service.pollWatched()
    #expect(try await f.service.changes(in: ProviderID.workingSet, since: anchor).updated.isEmpty)
    await f.fs.addFile(dev("/Music/two.mp3"), text: "2")
    await f.service.pollWatched()
    #expect(names(try await f.service.changes(in: ProviderID.workingSet, since: anchor)) == ["two.mp3"])
}

@Test func aMaterializedFolderThatIsGoneIsReportedByItsParentAndForgotten() async throws {
    let f = try await fixtureWithMaterializedFolders()
    let anchor = await f.service.currentAnchor()
    await f.fs.delete(dev("/Music/song.mp3"))
    await f.fs.delete(dev("/Music"))
    await f.service.pollWatched()
    let changes = try await f.service.changes(in: ProviderID.workingSet, since: anchor)
    #expect(changes.deleted.contains(pid(dev("/Music"))))
    #expect(!(await f.service.materializedFolders.contains(dev("/Music"))))
}

@Test func identifiersThatNameNothingAreIgnored() async throws {
    let f = await Fixture.make()
    await f.service.setMaterialized(["trash", "working-set", "garbage", pid("/etc/passwd"), pid(dev("/Music"))])
    #expect(await f.service.materializedFolders == [dev("/Music")])
}

@Test func aMovedFolderStaysInTheSet() async throws {
    let f = try await fixtureWithMaterializedFolders()
    let music = try await f.service.item(pid(dev("/Music")))
    _ = try await f.service.modifyItem(ProviderModifyRequest(identifier: music.identifier, newName: "Songs"))
    #expect(await f.service.materializedFolders.contains(dev("/Songs")))
    #expect(!(await f.service.materializedFolders.contains(dev("/Music"))))
}

@Test func theSetIsBounded() async throws {
    let f = await Fixture.make { _ in } configure: { $0.maximumMaterializedFolders = 3 }
    await f.service.setMaterialized((0..<10).map { pid(dev("/Folder\($0)")) })
    #expect(await f.service.materializedFolders.count == 3)
}

@Test func theSnapshotOfAFolderTheSystemHoldsIsNotEvicted() async throws {
    let f = await Fixture.make { _ in } configure: { $0.maximumSnapshots = 2 }
    await f.service.setMaterialized([pid(dev("/Music"))])
    _ = try await f.service.folderContent(pid(dev("/Music")), page: nil)
    for folder in [ProviderID.root, pid(dev("/DCIM")), pid(dev("/Download")), pid(dev("/DCIM/Camera"))] {
        _ = try await f.service.folderContent(folder, page: nil)
    }
    await f.fs.resetCounters()
    _ = try await f.service.folderContent(pid(dev("/Music")), page: "DHP1x".data(using: .utf8))
    #expect(await f.fs.listCalls.isEmpty, "a later page of the folder is served from the snapshot")
}

// MARK: Deleting

@Test func anIdentifierThatNamesNothingIsDeletedAlready() async throws {
    let f = await Fixture.make()
    try await f.service.deleteItem("p:/storage/emulated/0/gone\u{1F}7")
    try await f.service.deleteItem("garbage")
    try await f.service.deleteItem(pid("/somewhere/else"))
    #expect(await f.fs.exists(dev("/notes.txt")))
}

@Test func theDeletionOfAFolderWithItsContentIsReportedForWhatTheSystemKnows() async throws {
    let f = await Fixture.make()
    for folder in [ProviderID.root, pid(dev("/DCIM")), pid(dev("/DCIM/Camera"))] { _ = try await f.service.folderContent(folder, page: nil) }
    let anchor = await f.service.currentAnchor()
    let notified = Counter()
    await f.service.setChangeHandler { notified.increment() }
    try await f.service.deleteItem(pid(dev("/DCIM")), recursive: true)
    let changes = try await f.service.changes(in: ProviderID.workingSet, since: anchor)
    #expect(Set(changes.deleted) == [pid(dev("/DCIM/Camera")), pid(dev("/DCIM/Camera/a.jpg"))])
    #expect(changes.updated.isEmpty)
    #expect(notified.value == 1)
}

@Test func aDeletionThatIsNotRecursiveReportsNothingAboutTheRest() async throws {
    let f = await Fixture.make()
    for folder in [ProviderID.root, pid(dev("/DCIM")), pid(dev("/DCIM/Camera"))] { _ = try await f.service.folderContent(folder, page: nil) }
    let anchor = await f.service.currentAnchor()
    try await f.service.deleteItem(pid(dev("/DCIM/Camera/a.jpg")))
    #expect(try await f.service.changes(in: ProviderID.workingSet, since: anchor).deleted.isEmpty)
}
