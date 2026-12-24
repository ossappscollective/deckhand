import DriveKit
import Foundation
import Testing
@testable import DriveProvider

// MARK: Paths

@Test func pathsAreNormalizedAndSplit() {
    #expect(ProviderPath.normalize("/a//b/./c/../d/") == "/a/b/d")
    #expect(ProviderPath.normalize("/../..") == "/")
    #expect(ProviderPath.parent(of: "/a/b") == "/a")
    #expect(ProviderPath.parent(of: "/a") == "/")
    #expect(ProviderPath.name(of: "/a/b.txt") == "b.txt")
    #expect(ProviderPath.child("/", "a") == "/a")
    #expect(ProviderPath.child("/a", "b") == "/a/b")
    #expect(ProviderPath.contains("/a", "/a/b"))
    #expect(!ProviderPath.contains("/a", "/ab"))
    #expect(ProviderPath.replacingPrefix("/a/b/c", from: "/a/b", to: "/x") == "/x/c")
    #expect(ProviderPath.replacingPrefix("/a/bc", from: "/a/b", to: "/x") == nil)
    #expect(ProviderPath.isValidName("photo.jpg"))
    #expect(!ProviderPath.isValidName("a/b"))
    #expect(!ProviderPath.isValidName(".."))
    #expect(!ProviderPath.isValidName(""))
}

// MARK: Identifiers

@Test func identifiersRoundTripToPaths() {
    var identity = ItemIdentity(rootPath: deviceRoot)
    #expect(identity.identifier(for: deviceRoot) == ProviderID.root)
    #expect(identity.path(for: ProviderID.root) == deviceRoot)
    let id = identity.identifier(for: dev("/DCIM/a b.jpg"))
    #expect(id == "p:" + dev("/DCIM/a b.jpg"))
    #expect(identity.path(for: id) == dev("/DCIM/a b.jpg"))
    #expect(identity.path(for: ProviderID.workingSet) == nil)
    #expect(identity.path(for: ProviderID.trash) == nil)
    #expect(identity.path(for: "p:/etc/passwd") == nil)
    #expect(identity.path(for: "p:" + dev("/../../etc")) == nil)
    #expect(identity.path(for: "garbage") == nil)
}

@Test func anItemKeepsItsIdentifierWhenRenamed() {
    var identity = ItemIdentity(rootPath: deviceRoot)
    let id = identity.identifier(for: dev("/DCIM/a.jpg"))
    identity.recordMove(from: dev("/DCIM/a.jpg"), to: dev("/DCIM/b.jpg"))
    #expect(identity.path(for: id) == dev("/DCIM/b.jpg"))
    #expect(identity.identifier(for: dev("/DCIM/b.jpg")) == id)
    // A new item at the old name is a different item.
    let again = identity.identifier(for: dev("/DCIM/a.jpg"))
    #expect(again != id)
    #expect(identity.path(for: again) == dev("/DCIM/a.jpg"))
    #expect(identity.path(for: id) == dev("/DCIM/b.jpg"))
}

@Test func whatIsBelowAMovedFolderKeepsItsIdentifiers() {
    var identity = ItemIdentity(rootPath: deviceRoot)
    let folder = identity.identifier(for: dev("/A"))
    let file = identity.identifier(for: dev("/A/x/f.txt"))
    identity.recordMove(from: dev("/A"), to: dev("/B"))
    #expect(identity.path(for: folder) == dev("/B"))
    #expect(identity.path(for: file) == dev("/B/x/f.txt"))
    #expect(identity.identifier(for: dev("/B/x/f.txt")) == file)
    // An item created later at the old place does not take over the moved item's identifier.
    let fresh = identity.identifier(for: dev("/A/x/f.txt"))
    #expect(fresh != file)
    #expect(identity.path(for: fresh) == dev("/A/x/f.txt"))
    // Moves can be chained and undone.
    identity.recordMove(from: dev("/B"), to: dev("/C"))
    #expect(identity.path(for: file) == dev("/C/x/f.txt"))
    identity.recordMove(from: dev("/C"), to: dev("/A2"))
    identity.recordMove(from: dev("/A2"), to: dev("/A"))
    #expect(identity.path(for: file) == dev("/A/x/f.txt"))
    #expect(identity.path(for: folder) == dev("/A"))
}

@Test func aMintedIdentifierFollowsItsItemThroughAMove() {
    var identity = ItemIdentity(rootPath: deviceRoot)
    identity.recordMove(from: dev("/A"), to: dev("/B"))
    let minted = identity.identifier(for: dev("/A/new.txt"))
    #expect(identity.path(for: minted) == dev("/A/new.txt"))
    identity.recordMove(from: dev("/A"), to: dev("/Z"))
    #expect(identity.path(for: minted) == dev("/Z/new.txt"))
    identity.forget(under: dev("/Z"))
    #expect(identity.path(for: minted) == nil)
}

// MARK: Anchors, versions, plans

@Test func anchorsSurviveTheirEncoding() {
    let anchor = ProviderAnchor(epoch: 0xDEAD_BEEF_0000_0001, sequence: 42)
    #expect(anchor.data.count == 16)
    #expect(ProviderAnchor(data: anchor.data) == anchor)
    #expect(ProviderAnchor(data: Data([1, 2, 3])) == nil)
}

@Test func versionsChangeWithSizeOrTime() {
    let base = RemoteFileAttributes(kind: .file, size: 10, modified: Date(timeIntervalSince1970: 1000), permissions: 0o644)
    var bigger = base
    bigger.size = 11
    var newer = base
    newer.modified = Date(timeIntervalSince1970: 2000)
    var mode = base
    mode.permissions = 0o600
    #expect(ProviderItemVersion(base) == ProviderItemVersion(base))
    #expect(ProviderItemVersion(base).content != ProviderItemVersion(bigger).content)
    #expect(ProviderItemVersion(base).content != ProviderItemVersion(newer).content)
    #expect(ProviderItemVersion(base).content == ProviderItemVersion(mode).content)
    #expect(ProviderItemVersion(base).metadata != ProviderItemVersion(mode).metadata)
    let folder = RemoteFileAttributes(kind: .directory, size: 4096, modified: Date(timeIntervalSince1970: 5), permissions: 0o755)
    var changedFolder = folder
    changedFolder.size = 8192
    #expect(ProviderItemVersion(folder).content == ProviderItemVersion(changedFolder).content)
}

@Test func smallFilesAreFetchedWhole() {
    let plan = RangePlan.make(location: 100, length: 10, alignment: 4096, fileSize: 1 << 20, minimumLength: 1 << 20, wholeFileThreshold: 4 << 20)
    #expect(plan == RangePlan(start: 0, end: 1 << 20, isWholeFile: true))
    #expect(RangePlan.make(location: 0, length: 10, alignment: 4096, fileSize: 0, minimumLength: 1, wholeFileThreshold: 0).isWholeFile)
}

@Test func aRangeIsAlignedAndReadAheadOfWhatWasAsked() {
    let mib: UInt64 = 1 << 20
    let plan = RangePlan.make(location: 100 * mib + 5, length: 100, alignment: 16384, fileSize: 2_000 * mib, minimumLength: mib,
                              wholeFileThreshold: 4 * mib)
    #expect(plan.start == (100 * mib + 5) / 16384 * 16384)
    #expect(plan.start % 16384 == 0)
    #expect(plan.length == mib)
    #expect(plan.start <= 100 * mib + 5 && plan.end >= 100 * mib + 105)
    #expect(!plan.isWholeFile)
}

@Test func aBigRangeIsKeptAndTheEndIsTheEndOfTheFile() {
    let mib: UInt64 = 1 << 20
    let big = RangePlan.make(location: 10 * mib, length: 30 * mib, alignment: 4096, fileSize: 100 * mib, minimumLength: mib, wholeFileThreshold: 4 * mib)
    #expect(big == RangePlan(start: 10 * mib, end: 40 * mib, isWholeFile: false))
    let tail = RangePlan.make(location: 100 * mib + 10, length: 100, alignment: 4096, fileSize: 100 * mib + 123, minimumLength: mib,
                              wholeFileThreshold: 4 * mib)
    #expect(tail.end == 100 * mib + 123)
    #expect(tail.start % 4096 == 0)
    let whole = RangePlan.make(location: 0, length: UInt64.max, alignment: 4096, fileSize: 100 * mib, minimumLength: mib, wholeFileThreshold: 4 * mib)
    #expect(whole.isWholeFile && whole.end == 100 * mib)
    let past = RangePlan.make(location: 500 * mib, length: 10, alignment: 4096, fileSize: 100 * mib, minimumLength: mib, wholeFileThreshold: 4 * mib)
    #expect(past.end == 100 * mib && past.start <= past.end)
}

// MARK: Domains

@Test func domainIdentifiersAreStablePerDevice() {
    #expect(DriveDomain.identifier(forSerial: "emulator-5554") == "android-emulator-5554")
    #expect(DriveDomain.identifier(forSerial: "B651C2B2GEEA006000138") == "android-B651C2B2GEEA006000138")
    let wifi = DriveDomain.identifier(forSerial: "192.168.1.5:5555")
    #expect(wifi == DriveDomain.identifier(forSerial: "192.168.1.5:5555"))
    #expect(wifi != DriveDomain.identifier(forSerial: "192.168.1.5_5555"))
    #expect(!wifi.contains(":"))
    #expect(DriveDomain.isDeckhandDomain(wifi))
    #expect(!DriveDomain.isDeckhandDomain("com.apple.CloudDocs"))
}

@Test func domainNamesAreUniqueAndSafeInAFolderName() {
    #expect(DriveDomain.displayName(deviceName: "Pixel 7", serial: "a", taken: []) == "Pixel 7")
    #expect(DriveDomain.displayName(deviceName: "A/B: C", serial: "a", taken: []) == "A-B- C")
    #expect(DriveDomain.displayName(deviceName: "  ", serial: "a", taken: []) == "Android")
    #expect(DriveDomain.displayName(deviceName: "Pixel 7", serial: "emulator-5554", taken: ["pixel 7"]) == "Pixel 7 (emulator-5554)")
    #expect(DriveDomain.displayName(deviceName: "Pixel 7", serial: "e", taken: ["Pixel 7", "Pixel 7 (e)"]) == "Pixel 7 (e) 2")
}
