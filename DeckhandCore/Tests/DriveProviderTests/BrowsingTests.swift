import DriveKit
import Foundation
import Testing
@testable import DriveProvider

@Test func theRootListsItsItemsByNameWithParentsAndCapabilities() async throws {
    let f = await Fixture.make { fs in
        await fs.addFile(dev("/Zebra.txt"), text: "z")
        await fs.addFile(dev("/apple.txt"), text: "a")
    }
    let page = try await f.service.folderContent(ProviderID.root, page: nil)
    #expect(page.items.map(\.name) == ["apple.txt", "DCIM", "Download", "Music", "notes.txt", "Zebra.txt"])
    #expect(page.next == nil)
    let dcim = try #require(page.items.first { $0.name == "DCIM" })
    #expect(dcim.identifier == pid(dev("/DCIM")))
    #expect(dcim.parentIdentifier == ProviderID.root)
    #expect(dcim.kind == .folder)
    #expect(dcim.size == 0)
    #expect(dcim.capabilities == .all)
    let notes = try #require(page.items.first { $0.name == "notes.txt" })
    #expect(notes.size == 5)
    #expect(notes.kind == .file)
    let root = try await f.service.item(ProviderID.root)
    #expect(root.identifier == ProviderID.root)
    #expect(root.isFolder)
    #expect(root.capabilities == [.reading, .writing])
}

@Test func aFolderBelowTheRootNamesItsParent() async throws {
    let f = await Fixture.make()
    let page = try await f.service.folderContent(pid(dev("/DCIM")), page: nil)
    #expect(page.items.map(\.name) == ["Camera"])
    #expect(page.items[0].parentIdentifier == pid(dev("/DCIM")))
    let camera = try await f.service.folderContent(pid(dev("/DCIM/Camera")), page: nil)
    #expect(camera.items[0].identifier == pid(dev("/DCIM/Camera/a.jpg")))
    #expect(camera.items[0].parentIdentifier == pid(dev("/DCIM/Camera")))
}

@Test func foldersArePagedInAStableOrder() async throws {
    let f = await Fixture.make { fs in
        for index in 0..<25 { await fs.addFile(dev("/Many/file\(String(format: "%02d", index)).txt"), text: "\(index)") }
    }
    let first = try await f.service.folderContent(pid(dev("/Many")), page: nil, pageSize: 10)
    #expect(first.items.count == 10)
    let cursor = try #require(first.next)
    // A file that appears on the device between two pages changes nothing in the pages.
    await f.fs.addFile(dev("/Many/file00a.txt"), text: "new")
    let second = try await f.service.folderContent(pid(dev("/Many")), page: cursor, pageSize: 10)
    let third = try await f.service.folderContent(pid(dev("/Many")), page: second.next, pageSize: 10)
    #expect(third.next == nil)
    #expect(third.items.count == 5)
    let all = (first.items + second.items + third.items).map(\.name)
    #expect(all == (0..<25).map { "file\(String(format: "%02d", $0)).txt" })
    #expect(Set(all).count == 25)
}

@Test func theLaterPagesDoNotAskTheDevice() async throws {
    let f = await Fixture.make { fs in
        for index in 0..<30 { await fs.addFile(dev("/Many/f\(index).txt"), text: "x") }
    }
    var page: Data?
    repeat {
        page = try await f.service.folderContent(pid(dev("/Many")), page: page, pageSize: 7).next
    } while page != nil
    #expect(await f.fs.listCalls == [dev("/Many")])
}

@Test func aBadCursorExpires() async throws {
    let f = await Fixture.make()
    await #expect(throws: ProviderError.syncAnchorExpired) {
        _ = try await f.service.folderContent(ProviderID.root, page: Data("nonsense".utf8))
    }
}

@Test func theStatStormAfterAListingStaysOffTheDevice() async throws {
    let f = await Fixture.make { fs in
        for index in 0..<50 { await fs.addFile(dev("/Many/f\(index).txt"), text: "x") }
    }
    let items = try await f.service.folderContent(pid(dev("/Many")), page: nil, pageSize: 100).items
    await f.fs.resetCounters()
    for item in items {
        let again = try await f.service.item(item.identifier)
        #expect(again == item)
    }
    #expect(await f.fs.attributeCalls.isEmpty)
    #expect(await f.fs.listCalls.isEmpty)
}

@Test func anItemNotInAListingIsAskedOfTheDevice() async throws {
    let f = await Fixture.make()
    let item = try await f.service.item(pid(dev("/notes.txt")))
    #expect(item.name == "notes.txt")
    #expect(await f.fs.attributeCalls == [dev("/notes.txt")])
    await #expect(throws: ProviderError.noSuchItem(dev("/missing.txt"))) {
        _ = try await f.service.item(pid(dev("/missing.txt")))
    }
    await #expect(throws: ProviderError.noSuchItem("p:/etc/passwd")) { _ = try await f.service.item("p:/etc/passwd") }
}

@Test func anExpiredListingIsAskedAgain() async throws {
    let f = await Fixture.make(configure: { $0.attributeTTL = .zero })
    let items = try await f.service.folderContent(ProviderID.root, page: nil).items
    await f.fs.resetCounters()
    _ = try await f.service.item(items[0].identifier)
    #expect(await f.fs.attributeCalls.count == 1)
}

@Test func hiddenLinksAndOddFilesAreHandled() async throws {
    let f = await Fixture.make { fs in
        await fs.addFile(dev("/.hidden"), text: "h")
        await fs.addLink(dev("/shortcut"), to: "/storage/emulated/0/Music")
        await fs.addOther(dev("/socket"))
    }
    let items = try await f.service.folderContent(ProviderID.root, page: nil).items
    #expect(!items.contains { $0.name == "socket" })
    let hidden = try #require(items.first { $0.name == ".hidden" })
    #expect(hidden.isHidden)
    let link = try #require(items.first { $0.name == "shortcut" })
    #expect(link.kind == .symlink)
    #expect(link.symlinkTarget == "/storage/emulated/0/Music")
    #expect(!link.capabilities.contains(.writing))
}

@Test func aFolderWithTooManyLinksShowsTheFirstOnes() async throws {
    let f = await Fixture.make(populate: { fs in
        for name in ["l1", "l2", "l3"] { await fs.addLink(dev("/Links/\(name)"), to: "/x") }
    }, configure: { $0.maximumLinkLookups = 2 })
    let names = try await f.names(pid(dev("/Links")))
    #expect(names == ["l1", "l2"])
}

@Test func readOnlyDevicesAndFilesOfferNoWriting() async throws {
    let f = await Fixture.make(configure: { $0.readOnly = true })
    let items = try await f.service.folderContent(ProviderID.root, page: nil).items
    #expect(items.allSatisfy { $0.capabilities == .readOnly })
    #expect(try await f.service.item(ProviderID.root).capabilities == .readOnly)
    let g = await Fixture.make { fs in await fs.addFile(dev("/locked.bin"), Data([1]), permissions: 0o444) }
    let locked = try #require(try await g.service.folderContent(ProviderID.root, page: nil).items.first { $0.name == "locked.bin" })
    #expect(locked.capabilities == .readOnly)
}

@Test func theDeviceGoingAwayIsReportedAsUnreachable() async throws {
    let f = await Fixture.make()
    await f.fs.setFailure(.deviceGone("emulator-5554"))
    await #expect(throws: ProviderError.self) { _ = try await f.service.folderContent(ProviderID.root, page: nil) }
    do {
        _ = try await f.service.item(pid(dev("/notes.txt")))
        Issue.record("expected an error")
    } catch let error as ProviderError {
        guard case .unreachable = error else {
            Issue.record("unexpected \(error)")
            return
        }
    }
}

@Test func aMissingFolderIsNoSuchItem() async throws {
    let f = await Fixture.make()
    await #expect(throws: ProviderError.noSuchItem(dev("/nope"))) {
        _ = try await f.service.folderContent(pid(dev("/nope")), page: nil)
    }
}

// MARK: Change tracking

private func updatedNames(_ changes: ProviderChanges) -> [String] { changes.updated.map(\.name) }

@Test func changesOnTheDeviceAreReportedFromAnAnchor() async throws {
    let f = await Fixture.make()
    _ = try await f.service.folderContent(ProviderID.root, page: nil)
    let anchor = await f.service.currentAnchor()
    await f.fs.addFile(dev("/new.txt"), text: "new")
    await f.fs.overwrite(dev("/notes.txt"), Data("changed!".utf8))
    await f.fs.delete(dev("/Download"))
    #expect(await f.service.pollNow(path: deviceRoot))
    let changes = try await f.service.changes(in: ProviderID.workingSet, since: anchor)
    #expect(Set(updatedNames(changes)) == ["new.txt", "notes.txt"])
    #expect(changes.deleted == [pid(dev("/Download"))])
    #expect(!changes.moreComing)
    #expect(changes.anchor != anchor)
    let notes = try #require(changes.updated.first { $0.name == "notes.txt" })
    #expect(notes.size == 8)
    // From the new anchor there is nothing more.
    let next = try await f.service.changes(in: ProviderID.workingSet, since: changes.anchor)
    #expect(next.updated.isEmpty && next.deleted.isEmpty)
    #expect(next.anchor == changes.anchor)
}

@Test func aPollWithNothingNewRecordsNothing() async throws {
    let f = await Fixture.make()
    _ = try await f.service.folderContent(ProviderID.root, page: nil)
    let anchor = await f.service.currentAnchor()
    #expect(await f.service.pollNow(path: deviceRoot) == false)
    #expect(await f.service.currentAnchor() == anchor)
}

@Test func aFolderNeverListedIsNotPolled() async throws {
    let f = await Fixture.make()
    #expect(await f.service.pollNow(path: dev("/DCIM")) == false)
    #expect(await f.fs.listCalls.isEmpty)
}

@Test func aChangedFileIsFoundThroughItsPath() async throws {
    let f = await Fixture.make()
    _ = try await f.service.folderContent(pid(dev("/DCIM/Camera")), page: nil)
    let anchor = await f.service.currentAnchor()
    await f.fs.addFile(dev("/DCIM/Camera/b.jpg"), text: "b")
    #expect(await f.service.pollNow(path: dev("/DCIM/Camera/b.jpg")))
    let changes = try await f.service.changes(in: ProviderID.workingSet, since: anchor)
    #expect(updatedNames(changes) == ["b.jpg"])
    #expect(changes.updated[0].parentIdentifier == pid(dev("/DCIM/Camera")))
}

@Test func anItemRenamedBeforeItsChangeWasTakenIsNotReportedDeleted() async throws {
    let f = await Fixture.make()
    _ = try await f.service.folderContent(pid(dev("/DCIM/Camera")), page: nil)
    let anchor = await f.service.currentAnchor()
    await f.fs.overwrite(dev("/DCIM/Camera/a.jpg"), Data("edited on the phone".utf8))
    #expect(await f.service.pollNow(path: dev("/DCIM/Camera")))
    // the user renames it in Finder before the system asks for the change
    let seen = try await f.service.item(pid(dev("/DCIM/Camera/a.jpg")))
    _ = try await f.service.modifyItem(ProviderModifyRequest(identifier: seen.identifier, newName: "b.jpg"))
    let changes = try await f.service.changes(in: ProviderID.workingSet, since: anchor)
    #expect(changes.deleted.isEmpty)
    #expect(updatedNames(changes) == ["b.jpg"])
    #expect(changes.updated[0].identifier == seen.identifier)
}

@Test func theItemsOfAFolderRenamedBeforeTheirChangeWasTakenAreNotReportedDeleted() async throws {
    let f = await Fixture.make()
    _ = try await f.service.folderContent(pid(dev("/DCIM/Camera")), page: nil)
    let anchor = await f.service.currentAnchor()
    await f.fs.overwrite(dev("/DCIM/Camera/a.jpg"), Data("edited on the phone".utf8))
    #expect(await f.service.pollNow(path: dev("/DCIM/Camera")))
    _ = try await f.service.modifyItem(ProviderModifyRequest(identifier: pid(dev("/DCIM/Camera")), newName: "Roll"))
    let changes = try await f.service.changes(in: ProviderID.workingSet, since: anchor)
    #expect(changes.deleted.isEmpty)
    #expect(updatedNames(changes).contains("a.jpg"))
}

@Test func theManyChangesToOneItemAreReportedOnce() async throws {
    let f = await Fixture.make()
    _ = try await f.service.folderContent(ProviderID.root, page: nil)
    let anchor = await f.service.currentAnchor()
    for index in 1...4 {
        await f.fs.overwrite(dev("/notes.txt"), Data(String(repeating: "x", count: index).utf8))
        await f.service.pollNow(path: deviceRoot)
    }
    let changes = try await f.service.changes(in: ProviderID.workingSet, since: anchor)
    #expect(changes.updated.count == 1)
    #expect(changes.updated[0].size == 4)
    // Created then deleted before the system asked: the system is told about a deletion, which it ignores for an unknown item.
    await f.fs.addFile(dev("/blink.txt"), text: "b")
    await f.service.pollNow(path: deviceRoot)
    await f.fs.delete(dev("/blink.txt"))
    await f.service.pollNow(path: deviceRoot)
    let later = try await f.service.changes(in: ProviderID.workingSet, since: changes.anchor)
    #expect(later.updated.isEmpty)
    #expect(later.deleted == [pid(dev("/blink.txt"))])
}

@Test func aDeletedFolderIsReportedOnceAndForgotten() async throws {
    let f = await Fixture.make()
    _ = try await f.service.folderContent(ProviderID.root, page: nil)
    _ = try await f.service.folderContent(pid(dev("/DCIM")), page: nil)
    _ = try await f.service.folderContent(pid(dev("/DCIM/Camera")), page: nil)
    let anchor = await f.service.currentAnchor()
    await f.fs.delete(dev("/DCIM"))
    await f.service.pollNow(path: deviceRoot)
    let changes = try await f.service.changes(in: ProviderID.workingSet, since: anchor)
    #expect(changes.deleted == [pid(dev("/DCIM"))])
    // What was below it is not polled any more.
    await f.fs.resetCounters()
    #expect(await f.service.pollNow(path: dev("/DCIM/Camera")) == false)
    #expect(await f.fs.listCalls.isEmpty)
}

@Test func changesComeInBatchesWithParentsFirst() async throws {
    let f = await Fixture.make(configure: { $0.changeBatchSize = 2 })
    _ = try await f.service.folderContent(ProviderID.root, page: nil)
    let anchor = await f.service.currentAnchor()
    for name in ["a", "b", "c", "d", "e"] { await f.fs.addFile(dev("/\(name).txt"), text: name) }
    await f.service.pollNow(path: deviceRoot)
    var seen: [String] = []
    var from = anchor
    var rounds = 0
    while true {
        let changes = try await f.service.changes(in: ProviderID.workingSet, since: from)
        seen += updatedNames(changes)
        from = changes.anchor
        rounds += 1
        if !changes.moreComing { break }
    }
    #expect(rounds == 3)
    #expect(Set(seen) == ["a.txt", "b.txt", "c.txt", "d.txt", "e.txt"])
}

@Test func aNewFolderComesBeforeWhatIsInIt() async throws {
    let f = await Fixture.make()
    _ = try await f.service.folderContent(ProviderID.root, page: nil)
    _ = try await f.service.folderContent(pid(dev("/Download")), page: nil)
    let anchor = await f.service.currentAnchor()
    await f.fs.addFile(dev("/Download/inside.txt"), text: "i")
    await f.fs.addDirectory(dev("/Fresh"))
    await f.service.pollNow(path: dev("/Download"))
    await f.service.pollNow(path: deviceRoot)
    let changes = try await f.service.changes(in: ProviderID.workingSet, since: anchor)
    let depths = changes.updated.map { $0.path.split(separator: "/").count }
    #expect(depths == depths.sorted())
    #expect(Set(updatedNames(changes)) == ["inside.txt", "Fresh"])
}

@Test func aFolderEnumeratorOnlySeesItsOwnChildren() async throws {
    let f = await Fixture.make()
    _ = try await f.service.folderContent(ProviderID.root, page: nil)
    _ = try await f.service.folderContent(pid(dev("/Download")), page: nil)
    let anchor = await f.service.currentAnchor()
    await f.fs.addFile(dev("/Download/d.txt"), text: "d")
    await f.fs.addFile(dev("/r.txt"), text: "r")
    await f.service.pollNow(path: dev("/Download"))
    await f.service.pollNow(path: deviceRoot)
    let download = try await f.service.changes(in: pid(dev("/Download")), since: anchor)
    #expect(updatedNames(download) == ["d.txt"])
    let root = try await f.service.changes(in: ProviderID.root, since: anchor)
    #expect(updatedNames(root) == ["r.txt"])
    #expect(root.anchor == download.anchor)
}

@Test func anAnchorFromAnotherRunIsExpired() async throws {
    let f = await Fixture.make()
    let other = await Fixture.make()
    let foreign = await other.service.currentAnchor()
    await #expect(throws: ProviderError.syncAnchorExpired) { _ = try await f.service.changes(in: ProviderID.workingSet, since: foreign) }
    let ahead = ProviderAnchor(epoch: await f.service.currentAnchor().epoch, sequence: 99)
    await #expect(throws: ProviderError.syncAnchorExpired) { _ = try await f.service.changes(in: ProviderID.workingSet, since: ahead) }
    let nothing = try await f.service.changes(in: ProviderID.workingSet, since: nil)
    #expect(nothing.updated.isEmpty && nothing.deleted.isEmpty && !nothing.moreComing)
}

@Test func anAnchorOlderThanTheKeptChangesIsExpired() async throws {
    let f = await Fixture.make(configure: { $0.maximumChangeRecords = 10 })
    _ = try await f.service.folderContent(ProviderID.root, page: nil)
    let old = await f.service.currentAnchor()
    for index in 0..<30 {
        await f.fs.addFile(dev("/x\(index).txt"), text: "x")
        await f.service.pollNow(path: deviceRoot)
    }
    await #expect(throws: ProviderError.syncAnchorExpired) { _ = try await f.service.changes(in: ProviderID.workingSet, since: old) }
    let recent = await f.service.currentAnchor()
    await f.fs.addFile(dev("/y.txt"), text: "y")
    await f.service.pollNow(path: deviceRoot)
    #expect(try await f.service.changes(in: ProviderID.workingSet, since: recent).updated.count == 1)
}

@Test func watchedFoldersArePolledAndOthersAreNot() async throws {
    let f = await Fixture.make()
    _ = try await f.service.folderContent(ProviderID.root, page: nil)
    _ = try await f.service.folderContent(pid(dev("/Music")), page: nil)
    await f.service.beginWatching(pid(dev("/Music")))
    await f.service.beginWatching(pid(dev("/Music")))
    #expect(await f.service.watchedFolders == [dev("/Music")])
    await f.fs.resetCounters()
    await f.fs.addFile(dev("/Music/two.mp3"), text: "2")
    await f.fs.addFile(dev("/three.txt"), text: "3")
    let anchor = await f.service.currentAnchor()
    await f.service.pollWatched()
    #expect(await f.fs.listCalls == [dev("/Music")])
    #expect(updatedNames(try await f.service.changes(in: ProviderID.workingSet, since: anchor)) == ["two.mp3"])
    await f.service.endWatching(pid(dev("/Music")))
    #expect(await f.service.watchedFolders == [dev("/Music")])
    await f.service.endWatching(pid(dev("/Music")))
    #expect(await f.service.watchedFolders.isEmpty)
}

@Test func aWatchedFolderThatWasDeletedIsReportedByItsParent() async throws {
    let f = await Fixture.make()
    _ = try await f.service.folderContent(ProviderID.root, page: nil)
    _ = try await f.service.folderContent(pid(dev("/Music")), page: nil)
    await f.service.beginWatching(pid(dev("/Music")))
    let anchor = await f.service.currentAnchor()
    await f.fs.delete(dev("/Music"))
    await f.service.pollWatched()
    let changes = try await f.service.changes(in: ProviderID.workingSet, since: anchor)
    #expect(changes.deleted == [pid(dev("/Music"))])
    #expect(await f.service.watchedFolders.isEmpty)
}

@Test func theChangeHandlerIsCalledWhenSomethingChanged() async throws {
    let f = await Fixture.make()
    let calls = Counter()
    await f.service.setChangeHandler { calls.increment() }
    _ = try await f.service.folderContent(ProviderID.root, page: nil)
    await f.service.pollNow(path: deviceRoot)
    #expect(calls.value == 0)
    await f.fs.addFile(dev("/more.txt"), text: "m")
    await f.service.pollNow(path: deviceRoot)
    #expect(calls.value == 1)
}

@Test func aListingThatRacesWithAWriteDoesNotUndoIt() async throws {
    let f = await Fixture.make()
    await f.fs.setListDelay(.milliseconds(150))
    async let page = f.service.folderContent(ProviderID.root, page: nil)
    try await Task.sleep(for: .milliseconds(40))
    let created = try await f.service.createItem(ProviderCreateRequest(parentIdentifier: ProviderID.root, name: "race.txt", kind: .file))
    let items = try await page.items
    #expect(items.contains { $0.name == "race.txt" })
    await f.fs.setListDelay(.zero)
    let anchor = await f.service.currentAnchor()
    #expect(await f.service.pollNow(path: deviceRoot) == false)
    #expect(await f.service.currentAnchor() == anchor)
    #expect(created.name == "race.txt")
}

@Test func theSnapshotsAreBoundedAndWatchedOnesStay() async throws {
    let f = await Fixture.make(populate: { fs in
        for name in ["A", "B", "C", "D"] { await fs.addDirectory(dev("/\(name)")) }
    }, configure: { $0.maximumSnapshots = 2 })
    _ = try await f.service.folderContent(pid(dev("/A")), page: nil)
    await f.service.beginWatching(pid(dev("/A")))
    for name in ["B", "C", "D"] { _ = try await f.service.folderContent(pid(dev("/\(name)")), page: nil) }
    #expect(await f.service.pollNow(path: dev("/A")) == false)
    await f.fs.resetCounters()
    await f.fs.addFile(dev("/A/x"), text: "x")
    #expect(await f.service.pollNow(path: dev("/A")))
}

final class Counter: @unchecked Sendable {
    // A lock guards the count: the handler is called from the service's executor, the test reads it from another.
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.lock(); count += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}
