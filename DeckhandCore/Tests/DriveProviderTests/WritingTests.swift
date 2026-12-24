import DriveKit
import Foundation
import Testing
@testable import DriveProvider

private func create(_ f: Fixture, _ parent: String, _ name: String, _ kind: ProviderItem.Kind = .file, text: String? = nil,
                    mayAlreadyExist: Bool = false, modified: Date? = nil) async throws -> ProviderItem {
    var contents: URL?
    if let text { contents = try temporaryFile(Data(text.utf8)) }
    defer { if let contents { try? FileManager.default.removeItem(at: contents) } }
    return try await f.service.createItem(ProviderCreateRequest(
        parentIdentifier: parent, name: name, kind: kind, contents: contents, modified: modified, mayAlreadyExist: mayAlreadyExist))
}

// MARK: Create

@Test func aFileIsCreatedWithItsContent() async throws {
    let f = await Fixture.make()
    let date = Date(timeIntervalSince1970: 1_600_000_000)
    let item = try await create(f, pid(dev("/Download")), "report.txt", text: "numbers", modified: date)
    #expect(item.identifier == pid(dev("/Download/report.txt")))
    #expect(item.parentIdentifier == pid(dev("/Download")))
    #expect(item.size == 7)
    #expect(item.modified == date)
    #expect(await f.fs.data(dev("/Download/report.txt")) == Data("numbers".utf8))
}

@Test func aFileWithoutContentIsCreatedEmpty() async throws {
    let f = await Fixture.make()
    let item = try await create(f, ProviderID.root, "empty.txt")
    #expect(item.size == 0)
    #expect(await f.fs.data(dev("/empty.txt")) == Data())
}

@Test func aFolderIsCreated() async throws {
    let f = await Fixture.make()
    let item = try await create(f, ProviderID.root, "New Folder", .folder)
    #expect(item.isFolder)
    #expect(await f.fs.exists(dev("/New Folder")))
}

@Test func aNameThatIsTakenIsACollision() async throws {
    let f = await Fixture.make()
    await #expect(throws: ProviderError.filenameCollision(existing: pid(dev("/notes.txt")))) {
        _ = try await create(f, ProviderID.root, "notes.txt", text: "x")
    }
    #expect(await f.fs.data(dev("/notes.txt")) == Data("hello".utf8))
}

@Test func anItemThatMayAlreadyExistIsReusedOrOverwritten() async throws {
    let f = await Fixture.make()
    let folder = try await create(f, ProviderID.root, "Download", .folder, mayAlreadyExist: true)
    #expect(folder.identifier == pid(dev("/Download")))
    let file = try await create(f, ProviderID.root, "notes.txt", text: "replaced", mayAlreadyExist: true)
    #expect(file.size == 8)
    await #expect(throws: ProviderError.self) { _ = try await create(f, ProviderID.root, "Music", .file, text: "x", mayAlreadyExist: true) }
}

@Test func badCreationsAreRefused() async throws {
    let f = await Fixture.make()
    await #expect(throws: ProviderError.invalidName("a/b")) { _ = try await create(f, ProviderID.root, "a/b") }
    await #expect(throws: ProviderError.invalidName("..")) { _ = try await create(f, ProviderID.root, "..") }
    await #expect(throws: ProviderError.noSuchItem(dev("/nope"))) { _ = try await create(f, pid(dev("/nope")), "x") }
    await #expect(throws: ProviderError.notAFolder(dev("/notes.txt"))) { _ = try await create(f, pid(dev("/notes.txt")), "x") }
    await #expect(throws: ProviderError.unsupported("Creating a link")) { _ = try await create(f, ProviderID.root, "l", .symlink) }
}

@Test func nothingCanBeWrittenToAReadOnlyDevice() async throws {
    let f = await Fixture.make(configure: { $0.readOnly = true })
    await #expect(throws: ProviderError.readOnly) { _ = try await create(f, ProviderID.root, "x.txt") }
    await #expect(throws: ProviderError.readOnly) { try await f.service.deleteItem(pid(dev("/notes.txt"))) }
    await #expect(throws: ProviderError.readOnly) {
        _ = try await f.service.modifyItem(ProviderModifyRequest(identifier: pid(dev("/notes.txt")), newName: "n"))
    }
    #expect(await f.fs.exists(dev("/notes.txt")))
}

@Test func ourOwnWritesAreNotReportedAsChanges() async throws {
    let f = await Fixture.make()
    _ = try await f.service.folderContent(ProviderID.root, page: nil)
    let anchor = await f.service.currentAnchor()
    _ = try await create(f, ProviderID.root, "mine.txt", text: "m")
    _ = try await create(f, ProviderID.root, "Mine", .folder)
    _ = try await f.service.modifyItem(ProviderModifyRequest(identifier: pid(dev("/mine.txt")), newName: "renamed.txt"))
    try await f.service.deleteItem(pid(dev("/Mine")))
    #expect(await f.service.pollNow(path: deviceRoot) == false)
    #expect(await f.service.currentAnchor() == anchor)
    #expect(try await f.names().contains("renamed.txt"))
}

// MARK: Modify

@Test func newContentReplacesTheFile() async throws {
    let f = await Fixture.make()
    let before = try await f.service.item(pid(dev("/notes.txt")))
    let url = try temporaryFile(Data("hello, world".utf8))
    defer { try? FileManager.default.removeItem(at: url) }
    let result = try await f.service.modifyItem(ProviderModifyRequest(
        identifier: before.identifier, baseVersion: before.version, contents: url, modified: Date(timeIntervalSince1970: 1_650_000_000)))
    #expect(result.item.size == 12)
    #expect(result.item.identifier == before.identifier)
    #expect(result.item.modified == Date(timeIntervalSince1970: 1_650_000_000))
    #expect(!result.fetchContent)
    #expect(await f.fs.data(dev("/notes.txt")) == Data("hello, world".utf8))
}

@Test func aRenameKeepsTheIdentifierAndMovesTheItem() async throws {
    let f = await Fixture.make()
    _ = try await f.service.folderContent(ProviderID.root, page: nil)
    let before = try await f.service.item(pid(dev("/notes.txt")))
    let result = try await f.service.modifyItem(ProviderModifyRequest(identifier: before.identifier, newName: "todo.txt"))
    #expect(result.item.identifier == before.identifier)
    #expect(result.item.name == "todo.txt")
    #expect(result.item.path == dev("/todo.txt"))
    #expect(await f.fs.data(dev("/todo.txt")) == Data("hello".utf8))
    #expect(!(await f.fs.exists(dev("/notes.txt"))))
    // The old identifier now resolves to the new place, and listings agree.
    #expect(try await f.service.item(before.identifier).name == "todo.txt")
    let listing = try await f.service.folderContent(ProviderID.root, page: nil).items
    #expect(listing.first { $0.name == "todo.txt" }?.identifier == before.identifier)
}

@Test func aMoveToAnotherFolderKeepsTheIdentifier() async throws {
    let f = await Fixture.make()
    let before = try await f.service.item(pid(dev("/notes.txt")))
    let result = try await f.service.modifyItem(ProviderModifyRequest(identifier: before.identifier, newParentIdentifier: pid(dev("/Download"))))
    #expect(result.item.identifier == before.identifier)
    #expect(result.item.parentIdentifier == pid(dev("/Download")))
    #expect(await f.fs.exists(dev("/Download/notes.txt")))
}

@Test func aMovedFolderTakesItsContentAndItsIdentifiersWithIt() async throws {
    let f = await Fixture.make()
    _ = try await f.service.folderContent(pid(dev("/DCIM")), page: nil)
    _ = try await f.service.folderContent(pid(dev("/DCIM/Camera")), page: nil)
    let file = try await f.service.item(pid(dev("/DCIM/Camera/a.jpg")))
    let result = try await f.service.modifyItem(ProviderModifyRequest(identifier: pid(dev("/DCIM")), newName: "Photos"))
    #expect(result.item.identifier == pid(dev("/DCIM")))
    let moved = try await f.service.item(file.identifier)
    #expect(moved.path == dev("/Photos/Camera/a.jpg"))
    #expect(moved.identifier == file.identifier)
    let listing = try await f.service.folderContent(pid(dev("/DCIM/Camera")), page: nil).items
    #expect(listing.map(\.identifier) == [file.identifier])
    #expect(listing.map(\.path) == [dev("/Photos/Camera/a.jpg")])
    // The old name is free again, for an item of its own.
    let again = try await create(f, ProviderID.root, "DCIM", .folder)
    #expect(again.identifier != pid(dev("/DCIM")))
    #expect(try await f.service.item(again.identifier).path == dev("/DCIM"))
    #expect(try await f.service.item(pid(dev("/DCIM"))).path == dev("/Photos"))
}

@Test func aMoveOntoAnExistingNameIsACollision() async throws {
    let f = await Fixture.make()
    await #expect(throws: ProviderError.filenameCollision(existing: pid(dev("/Music")))) {
        _ = try await f.service.modifyItem(ProviderModifyRequest(identifier: pid(dev("/Download")), newName: "Music"))
    }
    await #expect(throws: ProviderError.self) {
        _ = try await f.service.modifyItem(ProviderModifyRequest(identifier: pid(dev("/DCIM")), newParentIdentifier: pid(dev("/DCIM/Camera"))))
    }
    await #expect(throws: ProviderError.invalidName("a/b")) {
        _ = try await f.service.modifyItem(ProviderModifyRequest(identifier: pid(dev("/notes.txt")), newName: "a/b"))
    }
    await #expect(throws: ProviderError.noSuchItem(dev("/gone"))) {
        _ = try await f.service.modifyItem(ProviderModifyRequest(identifier: pid(dev("/gone")), newName: "x"))
    }
    await #expect(throws: ProviderError.permissionDenied(deviceRoot)) {
        _ = try await f.service.modifyItem(ProviderModifyRequest(identifier: ProviderID.root, newName: "x"))
    }
}

@Test func theModificationDateCanBeChangedAlone() async throws {
    let f = await Fixture.make()
    let date = Date(timeIntervalSince1970: 1_500_000_000)
    let result = try await f.service.modifyItem(ProviderModifyRequest(identifier: pid(dev("/notes.txt")), modified: date))
    #expect(result.item.modified == date)
}

@Test func anEditOfAFileThatChangedOnTheDeviceIsKeptAsACopy() async throws {
    let f = await Fixture.make()
    _ = try await f.service.folderContent(ProviderID.root, page: nil)
    let seen = try await f.service.item(pid(dev("/notes.txt")))
    await f.fs.overwrite(dev("/notes.txt"), Data("changed on the phone".utf8))
    let url = try temporaryFile(Data("edited on the Mac".utf8))
    defer { try? FileManager.default.removeItem(at: url) }
    let anchor = await f.service.currentAnchor()
    let result = try await f.service.modifyItem(ProviderModifyRequest(identifier: seen.identifier, baseVersion: seen.version, contents: url))
    #expect(result.fetchContent)
    #expect(result.item.size == 20)
    #expect(await f.fs.data(dev("/notes.txt")) == Data("changed on the phone".utf8))
    #expect(await f.fs.data(dev("/notes (Mac copy).txt")) == Data("edited on the Mac".utf8))
    // The system learns about the copy, which it did not make.
    let changes = try await f.service.changes(in: ProviderID.workingSet, since: anchor)
    #expect(changes.updated.map(\.name) == ["notes (Mac copy).txt"])
    // A second conflict gets a second copy.
    let again = try await f.service.modifyItem(ProviderModifyRequest(identifier: seen.identifier, baseVersion: seen.version, contents: url))
    #expect(again.fetchContent)
    #expect(await f.fs.exists(dev("/notes (Mac copy 2).txt")))
}

@Test func aConflictCanBeRefusedInstead() async throws {
    let f = await Fixture.make()
    let seen = try await f.service.item(pid(dev("/notes.txt")))
    await f.fs.overwrite(dev("/notes.txt"), Data("changed on the phone".utf8))
    let url = try temporaryFile(Data("edited".utf8))
    defer { try? FileManager.default.removeItem(at: url) }
    await #expect(throws: ProviderError.versionConflict) {
        _ = try await f.service.modifyItem(ProviderModifyRequest(
            identifier: seen.identifier, baseVersion: seen.version, contents: url, failOnConflict: true))
    }
    #expect(await f.fs.data(dev("/notes.txt")) == Data("changed on the phone".utf8))
}

// MARK: Delete

@Test func aFileIsDeleted() async throws {
    let f = await Fixture.make()
    try await f.service.deleteItem(pid(dev("/notes.txt")))
    #expect(!(await f.fs.exists(dev("/notes.txt"))))
}

@Test func aFolderNeedsToBeEmptyOrRecursive() async throws {
    let f = await Fixture.make()
    await #expect(throws: ProviderError.directoryNotEmpty(dev("/DCIM"))) { try await f.service.deleteItem(pid(dev("/DCIM"))) }
    #expect(await f.fs.exists(dev("/DCIM/Camera/a.jpg")))
    try await f.service.deleteItem(pid(dev("/Download")))
    #expect(!(await f.fs.exists(dev("/Download"))))
    try await f.service.deleteItem(pid(dev("/DCIM")), recursive: true)
    #expect(!(await f.fs.exists(dev("/DCIM"))))
    #expect(await f.fs.exists(dev("/Music/song.mp3")))
}

@Test func deletingWhatIsGoneAlreadyIsSuccess() async throws {
    let f = await Fixture.make()
    try await f.service.deleteItem(pid(dev("/never-was")))
    await #expect(throws: ProviderError.deletionRejected(deviceRoot)) { try await f.service.deleteItem(ProviderID.root) }
}

@Test func aFileThatChangedSinceTheSystemSawItIsNotDeleted() async throws {
    let f = await Fixture.make()
    let seen = try await f.service.item(pid(dev("/notes.txt")))
    await f.fs.overwrite(dev("/notes.txt"), Data("newer".utf8))
    await #expect(throws: ProviderError.deletionRejected(dev("/notes.txt"))) {
        try await f.service.deleteItem(seen.identifier, baseVersion: seen.version)
    }
    #expect(await f.fs.exists(dev("/notes.txt")))
}

@Test func aDeletionTheDeviceRefusesIsRejected() async throws {
    let f = await Fixture.make()
    await f.fs.setFailure(.permissionDenied("/x"))
    await #expect(throws: ProviderError.self) { try await f.service.deleteItem(pid(dev("/notes.txt"))) }
    await f.fs.setFailure(nil)
    #expect(await f.fs.exists(dev("/notes.txt")))
}


// MARK: Case-only renames and deletions of what the system has not seen

@Test func aRenameThatChangesOnlyTheCaseIsNotACollisionWithItself() async throws {
    let f = await Fixture.make()
    await f.fs.makeCaseInsensitive()
    let result = try await f.service.modifyItem(ProviderModifyRequest(identifier: pid(dev("/notes.txt")), newName: "Notes.txt"))
    #expect(result.item.name == "Notes.txt")
    #expect(await f.fs.exists(dev("/Notes.txt")))
    #expect(!(await f.fs.exists(dev("/notes.txt"))))
    // another item of that name is still a collision
    await f.fs.addFile(dev("/other.txt"), text: "o")
    await #expect(throws: ProviderError.self) {
        _ = try await f.service.modifyItem(ProviderModifyRequest(identifier: pid(dev("/other.txt")), newName: "Notes.txt"))
    }
}

@Test func aFolderDeletedWithWhatThePhoneAddedMeanwhileIsNotDeleted() async throws {
    let f = await Fixture.make()
    for folder in [ProviderID.root, pid(dev("/DCIM")), pid(dev("/DCIM/Camera"))] { _ = try await f.service.folderContent(folder, page: nil) }
    // a photo the phone took after the system was told of the folder
    await f.fs.addFile(dev("/DCIM/Camera/new.jpg"), text: "just taken")
    await #expect(throws: ProviderError.directoryNotEmpty(dev("/DCIM"))) {
        try await f.service.deleteItem(pid(dev("/DCIM")), recursive: true)
    }
    #expect(await f.fs.exists(dev("/DCIM/Camera/new.jpg")))
    #expect(await f.fs.exists(dev("/DCIM/Camera/a.jpg")))
}

@Test func aFolderWithAChangeNotYetTakenByTheSystemIsNotDeletedUntilItIs() async throws {
    let f = await Fixture.make()
    for folder in [ProviderID.root, pid(dev("/DCIM")), pid(dev("/DCIM/Camera"))] { _ = try await f.service.folderContent(folder, page: nil) }
    let anchor = await f.service.currentAnchor()
    await f.fs.addFile(dev("/DCIM/Camera/new.jpg"), text: "just taken")
    #expect(await f.service.pollNow(path: dev("/DCIM/Camera")))
    // the snapshot has it now, but the system was not told yet
    await #expect(throws: ProviderError.directoryNotEmpty(dev("/DCIM"))) {
        try await f.service.deleteItem(pid(dev("/DCIM")), recursive: true)
    }
    #expect(await f.fs.exists(dev("/DCIM/Camera/new.jpg")))
    // once the system has taken the change, it knows the photo, and the folder goes
    _ = try await f.service.changes(in: ProviderID.workingSet, since: anchor)
    try await f.service.deleteItem(pid(dev("/DCIM")), recursive: true)
    #expect(!(await f.fs.exists(dev("/DCIM"))))
}
