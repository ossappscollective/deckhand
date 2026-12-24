// A check of the language the app and the extension speak (`../Shared/DriveProviderXPC.swift`), without the system: both ends run in
// this process, over an anonymous listener. It fails when a class is missing from an interface's allowed classes, when a selector or
// an argument index in `DriveXPC.servingInterface()` is wrong (NSXPCInterface traps on those), or when a value does not survive its
// encoding, a file descriptor or an error. It then runs the extension's own plumbing (`AppLink`, `ProviderErrors`, `ItemAdapter`)
// against that app: what the extension does when the app is there, is not there, goes away in the middle of a call, or speaks another
// version. Run it with `run.sh`. It is excluded from the extension target.

import FileProvider
import Foundation
import UniformTypeIdentifiers

final class Server: NSObject, DriveServing {
    nonisolated(unsafe) static var helloVersion = DriveXPC.protocolVersion
    func hello(reply: @escaping @Sendable (Int) -> Void) { reply(Server.helloVersion) }
    func item(domain: String, identifier: String, reply: @escaping @Sendable (DHItem?, NSError?) -> Void) {
        if identifier == "hang" { return }
        reply(DHItem(identifier: identifier, parentIdentifier: "root", filename: "a b.jpg", kind: 0, size: 1 << 40, modified: 1234.5, permissions: 0o644,
                     contentVersion: Data("c1".utf8), metadataVersion: Data("m1".utf8), symlinkTarget: nil, capabilities: 0b101111, isHidden: true), nil)
    }
    func folderContent(domain: String, identifier: String, page: Data?, pageSize: Int, reply: @escaping @Sendable (DHPage?, NSError?) -> Void) {
        let item = DHItem(identifier: "x", parentIdentifier: identifier, filename: "n", kind: 2, size: 3, modified: 1, permissions: 0, contentVersion: Data(), metadataVersion: Data(), symlinkTarget: "/t", capabilities: 1, isHidden: false)
        reply(DHPage(items: [item, item], nextPage: page.map { $0 + Data("!".utf8) }), nil)
    }
    func watch(domain: String, identifier: String, watcher: String, watching: Bool) {}
    func materializedFolders(domain: String, identifiers: [String]) { Server.materialized = (domain, identifiers) }
    nonisolated(unsafe) static var materialized: (String, [String])?
    func currentAnchor(domain: String, reply: @escaping @Sendable (Data?, NSError?) -> Void) { reply(Data([1, 2, 3]), nil) }
    func changes(domain: String, container: String, anchor: Data?, reply: @escaping @Sendable (DHChanges?, NSError?) -> Void) {
        reply(DHChanges(updated: [], deleted: ["a", "b"], anchor: anchor ?? Data(), moreComing: true), nil)
    }
    func fetchContents(domain: String, identifier: String, version: DHVersion?, strict: Bool, destination: FileHandle, token: String, reply: @escaping @Sendable (DHItem?, NSError?) -> Void) {
        try! destination.write(contentsOf: Data("written by the app".utf8))
        reply(nil, NSError(domain: "NSFileProviderErrorDomain", code: -1005, userInfo: [NSLocalizedDescriptionKey: "gone \(version?.content.count ?? -1) \(strict)", DriveXPC.collidingItemKey: "p:/x"]))
    }
    func fetchPartialContents(domain: String, identifier: String, version: DHVersion?, strict: Bool, location: Int64, length: Int64, alignment: Int64, destination: FileHandle, token: String, reply: @escaping @Sendable (DHFetchedRange?, NSError?) -> Void) {
        let item = DHItem(identifier: identifier, parentIdentifier: "root", filename: "v.mp4", kind: 0, size: 5, modified: 1, permissions: 0, contentVersion: Data(), metadataVersion: Data(), symlinkTarget: nil, capabilities: 1, isHidden: false)
        reply(DHFetchedRange(item: item, location: location, length: length + alignment, isWholeFile: strict), nil)
    }
    func fetchThumbnail(domain: String, identifier: String, maxPixel: Int, reply: @escaping @Sendable (Data?, NSError?) -> Void) { reply(Data(), nil) }
    func createItem(domain: String, template: DHCreate, contents: FileHandle?, token: String, reply: @escaping @Sendable (DHItem?, NSError?) -> Void) {
        let read = contents.flatMap { try? $0.readToEnd() }.flatMap { String(data: $0, encoding: .utf8) }
        let item = DHItem(identifier: "new", parentIdentifier: template.parentIdentifier, filename: template.filename + (template.modified?.stringValue ?? "-") + (read ?? "."), kind: template.kind, size: 0, modified: 0, permissions: 0, contentVersion: Data(), metadataVersion: Data(), symlinkTarget: nil, capabilities: 0, isHidden: template.mayAlreadyExist)
        reply(item, nil)
    }
    func modifyItem(domain: String, change: DHModify, contents: FileHandle?, token: String, reply: @escaping @Sendable (DHModifyResult?, NSError?) -> Void) {
        let item = DHItem(identifier: change.identifier, parentIdentifier: change.newParentIdentifier ?? "-", filename: change.newName ?? "-", kind: 0, size: Int64(change.baseVersion?.content.count ?? -1), modified: change.modified?.doubleValue ?? -1, permissions: 0, contentVersion: Data(), metadataVersion: Data(), symlinkTarget: nil, capabilities: 0, isHidden: change.failOnConflict)
        reply(DHModifyResult(item: item, fetchContent: true), nil)
    }
    func deleteItem(domain: String, identifier: String, baseVersion: DHVersion?, recursive: Bool, reply: @escaping @Sendable (NSError?) -> Void) { reply(recursive ? nil : NSError(domain: NSCocoaErrorDomain, code: 1, userInfo: nil)) }
    func cancel(token: String) {}
}

final class Control: NSObject, DriveExtensionControl {
    nonisolated(unsafe) static var progress: (String, Int64, Int64)?
    func setEndpoint(_ endpoint: NSXPCListenerEndpoint, reply: @escaping @Sendable () -> Void) { reply() }
    func reportProgress(token: String, completed: Int64, total: Int64) { Control.progress = (token, completed, total) }
}

final class Delegate: NSObject, NSXPCListenerDelegate {
    nonisolated(unsafe) static var last: NSXPCConnection?
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection c: NSXPCConnection) -> Bool {
        Delegate.last = c
        c.exportedInterface = DriveXPC.servingInterface(); c.exportedObject = Server()
        c.remoteObjectInterface = DriveXPC.controlInterface()
        c.resume()
        (c.remoteObjectProxy as? DriveExtensionControl)?.reportProgress(token: "t", completed: 5, total: 10)
        return true
    }
}

func check(_ ok: Bool, _ what: String) { print(ok ? "ok   " : "FAIL ", what); if !ok { exit(1) } }

let delegate = Delegate()
let listener = NSXPCListener.anonymous()
listener.delegate = delegate
listener.resume()
let connection = NSXPCConnection(listenerEndpoint: listener.endpoint)
connection.remoteObjectInterface = DriveXPC.servingInterface()
connection.exportedInterface = DriveXPC.controlInterface()
connection.exportedObject = Control()
connection.resume()
let remote = connection.remoteObjectProxyWithErrorHandler { check(false, "connection error \($0)") } as! DriveServing

func wait<T>(_ body: (@escaping @Sendable (T) -> Void) -> Void) -> T {
    let sem = DispatchSemaphore(value: 0)
    nonisolated(unsafe) var out: T!
    body { out = $0; sem.signal() }
    precondition(sem.wait(timeout: .now() + 5) == .success, "timeout")
    return out
}

let item: (DHItem?, NSError?) = wait { done in remote.item(domain: "d", identifier: "p:/x", reply: { done(($0, $1)) }) }
check(item.0?.filename == "a b.jpg" && item.0?.size == 1 << 40 && item.0?.isHidden == true && item.0?.capabilities == 0b101111 && item.0?.contentVersion == Data("c1".utf8), "item roundtrip")
let page: (DHPage?, NSError?) = wait { done in remote.folderContent(domain: "d", identifier: "root", page: Data([9]), pageSize: 10, reply: { done(($0, $1)) }) }
check(page.0?.items.count == 2 && page.0?.items[0].symlinkTarget == "/t" && page.0?.nextPage == Data([9, 33]), "page roundtrip")
let nopage: (DHPage?, NSError?) = wait { done in remote.folderContent(domain: "d", identifier: "root", page: nil, pageSize: 10, reply: { done(($0, $1)) }) }
check(nopage.0?.nextPage == nil, "page without next")
let changes: (DHChanges?, NSError?) = wait { done in remote.changes(domain: "d", container: "working-set", anchor: Data([7]), reply: { done(($0, $1)) }) }
check(changes.0?.deleted == ["a", "b"] && changes.0?.anchor == Data([7]) && changes.0?.moreComing == true, "changes roundtrip")
let sink = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("xpc-sink-\(UUID())")
FileManager.default.createFile(atPath: sink.path, contents: nil)
let sinkHandle = try! FileHandle(forWritingTo: sink)
let fetch: (DHItem?, NSError?) = wait { done in remote.fetchContents(domain: "d", identifier: "i", version: DHVersion(content: Data([1, 2]), metadata: Data()), strict: true, destination: sinkHandle, token: "t", reply: { done(($0, $1)) }) }
check(fetch.0 == nil && fetch.1?.code == -1005 && fetch.1?.domain == "NSFileProviderErrorDomain" && fetch.1?.localizedDescription == "gone 2 true", "fetch error and version arguments: \(String(describing: fetch.1))")
check(fetch.1?.userInfo[DriveXPC.collidingItemKey] as? String == "p:/x", "the identifier of a colliding item survives in the error")
check((try? Data(contentsOf: sink)) == Data("written by the app".utf8), "the app wrote through the file descriptor the extension passed")
let partial: (DHFetchedRange?, NSError?) = wait { done in remote.fetchPartialContents(domain: "d", identifier: "i", version: nil, strict: true, location: 10, length: 20, alignment: 4096, destination: sinkHandle, token: "t", reply: { done(($0, $1)) }) }
check(partial.0?.location == 10 && partial.0?.length == 4116 && partial.0?.isWholeFile == true && partial.0?.item.filename == "v.mp4", "partial roundtrip")
let upload = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("xpc-upload-\(UUID())")
try! Data("upload bytes".utf8).write(to: upload)
let uploadHandle = try! FileHandle(forReadingFrom: upload)
let created: (DHItem?, NSError?) = wait { done in remote.createItem(domain: "d", template: DHCreate(parentIdentifier: "root", filename: "f", kind: 1, modified: 12.5, permissions: nil, mayAlreadyExist: true), contents: uploadHandle, token: "t", reply: { done(($0, $1)) }) }
check(created.0?.filename == "f12.5upload bytes" && created.0?.kind == 1 && created.0?.isHidden == true, "create roundtrip \(String(describing: created.0?.filename))")
let modified: (DHModifyResult?, NSError?) = wait { done in remote.modifyItem(domain: "d", change: DHModify(identifier: "i", newName: "n", newParentIdentifier: nil, modified: nil, baseVersion: DHVersion(content: Data([1, 2, 3]), metadata: Data()), failOnConflict: true), contents: nil, token: "t", reply: { done(($0, $1)) }) }
check(modified.0?.item.filename == "n" && modified.0?.item.parentIdentifier == "-" && modified.0?.item.size == 3 && modified.0?.item.modified == -1 && modified.0?.fetchContent == true, "modify roundtrip")
let deleted: NSError? = wait { done in remote.deleteItem(domain: "d", identifier: "i", baseVersion: DHVersion(content: Data(), metadata: Data()), recursive: false, reply: { done($0) }) }
check(deleted?.code == 1, "delete error")
let anchor: (Data?, NSError?) = wait { done in remote.currentAnchor(domain: "d", reply: { done(($0, $1)) }) }
check(anchor.0 == Data([1, 2, 3]), "anchor")
remote.materializedFolders(domain: "d", identifiers: ["root", "p:/storage/emulated/0/DCIM"])
try? await Task.sleep(for: .seconds(0.3))
check(Server.materialized?.0 == "d" && Server.materialized?.1 == ["root", "p:/storage/emulated/0/DCIM"], "the materialized set arrives as an array of strings")
let version: Int = wait { done in remote.hello(reply: { done($0) }) }
check(version == 1, "hello")
try? await Task.sleep(for: .seconds(0.3))
check(Control.progress?.0 == "t" && Control.progress?.1 == 5 && Control.progress?.2 == 10, "progress callback to the extension side")
let requirement = DriveXPC.peerRequirement(for: "com.example.x")
print("requirement:", requirement)

// MARK: The extension's side

let link = AppLink.shared
func reachable(_ error: Error?) -> Bool { (error as NSError?).map { $0.domain == NSFileProviderErrorDomain && $0.code == NSFileProviderError.serverUnreachable.rawValue } ?? false }

// no app yet: the request waits a moment for one, then fails as unreachable, which is what the system shows as "not available"
let started = Date()
do {
    let _: DHItem = try await link.request { $0.item(domain: "d", identifier: "p:/x", reply: $1) }
    check(false, "a request without an app fails")
} catch {
    check(reachable(error) && Date().timeIntervalSince(started) >= 1.5, "no app: serverUnreachable after a wait (\(error))")
}
check(reachable(ProviderErrors.map(NSError(domain: NSCocoaErrorDomain, code: 4097))), "a connection that was interrupted is unreachable")
check(reachable(ProviderErrors.map(NSError(domain: NSCocoaErrorDomain, code: 4099))), "a connection that is invalid is unreachable")
check(ProviderErrors.map(CancellationError()).code == NSUserCancelledError, "a cancelled task is a user cancellation")
let foreign = ProviderErrors.map(NSError(domain: "SomethingElse", code: 9))
check(foreign.domain == NSCocoaErrorDomain && foreign.code == 4101 && (foreign.userInfo[NSUnderlyingErrorKey] as? NSError)?.code == 9, "an error with no place in the system's domains is wrapped, as the header says")
check(ProviderErrors.map(NSError(domain: NSFileProviderErrorDomain, code: -1005)).code == -1005, "an error of the File Provider domain is kept")

// the app is there
link.endpointArrived(listener.endpoint)
let fetched: DHItem = try await link.request { $0.item(domain: "d", identifier: "p:/x", reply: $1) }
check(fetched.filename == "a b.jpg", "a request reaches the app")
let adapter = ItemAdapter(fetched)
check(adapter.itemIdentifier.rawValue == "p:/x" && adapter.parentItemIdentifier == .rootContainer, "the root is the system's root container")
check(adapter.fileSystemFlags.contains(.hidden) && adapter.capabilities.contains(.allowsReading) && adapter.documentSize == NSNumber(value: Int64(1) << 40),
      "an item keeps its flags, capabilities and size")
check(ItemIdentifiers.app(.rootContainer) == "root" && ItemIdentifiers.app(.workingSet) == "working-set" && ItemIdentifiers.system("trash") == .trashContainer,
      "the system's containers map to the app's and back")
let folderAdapter = ItemAdapter(DHItem(identifier: "p:/d", parentIdentifier: "p:/x", filename: "d", kind: 1, size: 0, modified: 1, permissions: 0o755,
                                       contentVersion: Data("d".utf8), metadataVersion: Data("m".utf8), symlinkTarget: nil, capabilities: 1, isHidden: false))
check(folderAdapter.contentType == .folder && folderAdapter.documentSize == nil && folderAdapter.fileSystemFlags.contains(.userExecutable), "a folder")

// what the system reads in an error beyond its code
let missing = await ProviderErrors.refine(NSError(domain: NSFileProviderErrorDomain, code: -1005), identifier: NSFileProviderItemIdentifier("p:/gone"), domain: "d", link: link)
check(missing.code == -1005 && (missing.userInfo[NSFileProviderErrorNonExistentItemIdentifierKey] as? String) == "p:/gone", "a missing item is named in its error: \(missing.userInfo)")
let collision = await ProviderErrors.refine(NSError(domain: NSFileProviderErrorDomain, code: -1001, userInfo: [DriveXPC.collidingItemKey: "p:/other"]),
                                            identifier: nil, domain: "d", link: link)
check(collision.code == -1001 && (collision.userInfo[NSFileProviderErrorItemKey] as? NSFileProviderItem)?.itemIdentifier.rawValue == "p:/other",
      "a collision carries the item in the way: \(collision.userInfo)")
let rejected = await ProviderErrors.refine(NSError(domain: NSFileProviderErrorDomain, code: -1006), identifier: NSFileProviderItemIdentifier("p:/kept"), domain: "d", link: link)
check(rejected.code == -1006 && rejected.userInfo[NSFileProviderErrorItemKey] != nil, "a rejected deletion carries the item as the app has it now: \(rejected.userInfo)")
let plain = await ProviderErrors.refine(NSError(domain: NSCocoaErrorDomain, code: 260), identifier: nil, domain: "d", link: link)
check(plain.code == 260, "other errors stay as they are")

// the materialized set is kept for an app that comes later
link.setMaterialized(domain: "d", identifiers: ["root", "p:/Music"])
try? await Task.sleep(for: .seconds(0.3))
check(Server.materialized?.1 == ["root", "p:/Music"], "the set reaches the app that is there")
Server.materialized = nil
link.endpointArrived(listener.endpoint)
try? await Task.sleep(for: .seconds(0.5))
check(Server.materialized?.0 == "d" && Server.materialized?.1 == ["root", "p:/Music"], "and is said again to an app that connects afterwards")

// the app goes away in the middle of a call
let hanging = Task { () -> Error? in
    do { let _: DHItem = try await link.request { $0.item(domain: "d", identifier: "hang", reply: $1) }; return nil } catch { return error }
}
try? await Task.sleep(for: .seconds(0.5))
Delegate.last?.invalidate()
let lost = await hanging.value
check(reachable(lost), "the app quitting during a call: serverUnreachable (\(String(describing: lost)))")

// an app of another protocol version is not used
let oldDelegate = Delegate()
let oldListener = NSXPCListener.anonymous()
oldListener.delegate = oldDelegate
oldListener.resume()
Server.helloVersion = 99
link.endpointArrived(oldListener.endpoint)
try? await Task.sleep(for: .seconds(0.8))
do {
    let _: DHItem = try await link.request { $0.item(domain: "d", identifier: "p:/x", reply: $1) }
    check(false, "an app of another version is refused")
} catch {
    check(reachable(error), "an app of another protocol version is unreachable (\(error))")
}
Server.helloVersion = DriveXPC.protocolVersion
link.endpointArrived(listener.endpoint)
let again: DHItem = try await link.request { $0.item(domain: "d", identifier: "p:/x", reply: $1) }
check(again.filename == "a b.jpg", "and the right one is used again when it comes")
// what the system asks to create: packages are folders, an alias file is refused
check(CreatedKind.of(.folder) == 1 && CreatedKind.of(.package) == 1, "a folder and a package are created as folders")
check(["com.apple.rtfd", "com.apple.xcode.project", "com.apple.application-bundle", "com.apple.keynote.key", "com.apple.framework"]
    .allSatisfy { CreatedKind.of(UTType($0)) == 1 }, "so are .rtfd, .xcodeproj, .app, .key and .framework")
check(CreatedKind.of(.plainText) == 0 && CreatedKind.of(.pdf) == 0 && CreatedKind.of(nil) == 0, "a document, or no type, is a file")
check(CreatedKind.of(.symbolicLink) == 2, "a symbolic link is a link")
check(CreatedKind.of(.aliasFile) == nil, "an alias file is refused, not made an empty file")
// why adding a Finder location failed: only a missing extension is the approval to ask for
func classified(_ error: Error) -> String {
    switch DriveProviderHostError.classify(addingFailure: error) {
    case .extensionUnavailable: "approval"
    case .failed(let underlying): "failed:\(underlying.localizedDescription)"
    case .notMounted: "not mounted"
    }
}
check(classified(NSFileProviderError(.providerNotFound)) == "approval", "a provider that is not found asks for the approval")
check(classified(NSFileProviderError(.applicationExtensionNotFound)) == "approval", "so does an extension that is not found")
let disk = NSError(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError, userInfo: [NSLocalizedDescriptionKey: "The disk is full"])
check(classified(disk) == "failed:The disk is full", "another failure keeps its own message")
check(classified(NSFileProviderError(.serverUnreachable)).hasPrefix("failed:"), "and so does another File Provider error")
check(DriveProviderHostError.classify(addingFailure: disk).errorDescription == "The disk is full", "which is what the interface shows")
// the extension's ask for the endpoint can be posted by any process: it is not served over and over
var throttle = EndpointHandoutThrottle()
let t0 = Date()
check(throttle.begin("a", now: t0, requested: true), "the first ask for an endpoint is served")
check(!throttle.begin("a", now: t0, requested: true) && !throttle.begin("a", now: t0, requested: false), "none is served while that one runs")
check(throttle.begin("b", now: t0, requested: true), "another device is not held up")
throttle.end("a", succeeded: true, now: t0)
check(!throttle.begin("a", now: t0.addingTimeInterval(1), requested: true), "an ask just after a hand-out that worked is dropped")
check(throttle.begin("a", now: t0.addingTimeInterval(1), requested: false), "but the host's own reconnection is not")
throttle.end("a", succeeded: false, now: t0.addingTimeInterval(1))
check(throttle.begin("a", now: t0.addingTimeInterval(4), requested: true), "an ask a few seconds later is served")
throttle.end("a", succeeded: false, now: t0.addingTimeInterval(4))
check(throttle.begin("a", now: t0.addingTimeInterval(4), requested: true), "a hand-out that failed does not hold the next one back")
throttle.forget("a")
check(throttle.begin("a", now: t0.addingTimeInterval(4), requested: true), "a device that was removed starts afresh")
print("ALL OK")
