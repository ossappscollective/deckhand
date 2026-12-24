import FileProvider
import Foundation
import UniformTypeIdentifiers
import os

/// The Finder location of one Android device. The extension holds nothing of its own: the system's questions go to Deckhand
/// (`AppLink`), which reads the device, and the answers come back as items. The system replicates the tree on disk, as dataless files
/// that are filled in when something reads them.
final class FileProviderExtension: NSObject, NSFileProviderReplicatedExtension, NSFileProviderThumbnailing, NSFileProviderPartialContentFetching,
    NSFileProviderServicing
{
    private let domain: NSFileProviderDomain
    private let domainID: String
    private let manager: NSFileProviderManager?
    private let link = AppLink.shared
    private let materialized: MaterializedSet?
    private let log = Logger(subsystem: DriveXPC.extensionBundleIdentifier, category: "extension")

    required init(domain: NSFileProviderDomain) {
        self.domain = domain
        domainID = domain.identifier.rawValue
        manager = NSFileProviderManager(for: domain)
        materialized = manager.map { MaterializedSet(domain: domain.identifier.rawValue, manager: $0, link: AppLink.shared) }
        super.init()
        link.register(domain)
        _ = ControlService.shared
        materialized?.changed()
        log.info("extension started for \(self.domainID)")
    }

    func invalidate() {
        link.unregister(domain)
    }

    // MARK: Running a request

    /// Runs `work` as a task that the returned progress can cancel, and reports a failure through `fail`.
    /// `about` is the item the request is about; an error that says so (it does not exist, its deletion is rejected) carries it.
    private func run(progress: Progress = Progress(totalUnitCount: 1), token: String? = nil, about: NSFileProviderItemIdentifier? = nil,
                     _ work: @escaping @Sendable () async throws -> Void, fail: @escaping @Sendable (Error) -> Void) -> Progress {
        let (link, domain) = (link, domainID)
        let task = Task {
            defer { if let token { link.untrack(token: token) } }
            do { try await work() } catch {
                fail(await ProviderErrors.refine(ProviderErrors.map(error), identifier: about, domain: domain, link: link))
            }
        }
        if let token { link.track(progress, token: token) }
        progress.cancellationHandler = {
            task.cancel()
            if let token { link.cancel(token: token) }
        }
        return progress
    }

    /// A new empty file in the place the system takes fetched content from, and a handle to write it through: the app writes the
    /// content into the handle (a descriptor passed over XPC), so it never needs a path into this sandbox.
    private func makeDestination() throws -> (url: URL, handle: FileHandle) {
        guard let manager else { throw ProviderErrors.unreachable }
        let url = try manager.temporaryDirectoryURL().appendingPathComponent(UUID().uuidString)
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        return (url, try FileHandle(forWritingTo: url))
    }

    private func version(_ version: NSFileProviderItemVersion?) -> DHVersion? {
        guard let version, version.contentVersion != NSFileProviderItemVersion.beforeFirstSyncComponent else { return nil }
        return DHVersion(content: version.contentVersion, metadata: version.metadataVersion)
    }

    /// The system holds another set of folders on disk. They are looked at for changes (see `MaterializedSet`).
    func materializedItemsDidChange(completionHandler: @escaping () -> Void) {
        materialized?.changed()
        completionHandler()
    }

    // MARK: Items

    func item(for identifier: NSFileProviderItemIdentifier, request: NSFileProviderRequest,
              completionHandler: @escaping (NSFileProviderItem?, Error?) -> Void) -> Progress {
        let (domain, id) = (domainID, ItemIdentifiers.app(identifier))
        let link = link
        return run(about: identifier, {
            let item: DHItem = try await link.request { $0.item(domain: domain, identifier: id, reply: $1) }
            completionHandler(ItemAdapter(item), nil)
        }, fail: { completionHandler(nil, $0) })
    }

    func enumerator(for containerItemIdentifier: NSFileProviderItemIdentifier, request: NSFileProviderRequest) throws -> NSFileProviderEnumerator {
        if containerItemIdentifier == .trashContainer { throw CocoaError(.featureUnsupported) }
        return FolderEnumerator(domain: domainID, container: ItemIdentifiers.app(containerItemIdentifier))
    }

    // MARK: Content

    func fetchContents(for itemIdentifier: NSFileProviderItemIdentifier, version requestedVersion: NSFileProviderItemVersion?,
                       request: NSFileProviderRequest, completionHandler: @escaping (URL?, NSFileProviderItem?, Error?) -> Void) -> Progress {
        let (domain, id, token) = (domainID, ItemIdentifiers.app(itemIdentifier), UUID().uuidString)
        let wanted = version(requestedVersion)
        let link = link
        let destination: (url: URL, handle: FileHandle)
        do { destination = try makeDestination() } catch {
            completionHandler(nil, nil, ProviderErrors.map(error))
            return Progress(totalUnitCount: 1)
        }
        return run(progress: Progress(totalUnitCount: 100), token: token, about: itemIdentifier, {
            defer { try? destination.handle.close() }
            let item: DHItem = try await link.request {
                $0.fetchContents(domain: domain, identifier: id, version: wanted, strict: false, destination: destination.handle, token: token, reply: $1)
            }
            completionHandler(destination.url, ItemAdapter(item), nil)
        }, fail: { error in
            try? destination.handle.close()
            try? FileManager.default.removeItem(at: destination.url)
            completionHandler(nil, nil, error)
        })
    }

    func fetchPartialContents(for itemIdentifier: NSFileProviderItemIdentifier, version requestedVersion: NSFileProviderItemVersion,
                              request: NSFileProviderRequest, minimalRange requestedRange: NSRange, aligningTo alignment: Int,
                              options: NSFileProviderFetchContentsOptions = [],
                              completionHandler: @escaping (URL?, NSFileProviderItem?, NSRange, NSFileProviderMaterializationFlags, Error?) -> Void)
        -> Progress
    {
        let (domain, id, token) = (domainID, ItemIdentifiers.app(itemIdentifier), UUID().uuidString)
        let wanted = version(requestedVersion)
        let strict = options.contains(.strictVersioning)
        let (location, length) = (Int64(requestedRange.location), Int64(requestedRange.length))
        let link = link
        let destination: (url: URL, handle: FileHandle)
        do { destination = try makeDestination() } catch {
            completionHandler(nil, nil, NSRange(location: 0, length: 0), [], ProviderErrors.map(error))
            return Progress(totalUnitCount: 1)
        }
        return run(progress: Progress(totalUnitCount: 100), token: token, about: itemIdentifier, {
            defer { try? destination.handle.close() }
            let fetched: DHFetchedRange = try await link.request {
                $0.fetchPartialContents(
                    domain: domain, identifier: id, version: wanted, strict: strict, location: location, length: length,
                    alignment: Int64(alignment), destination: destination.handle, token: token, reply: $1)
            }
            completionHandler(destination.url, ItemAdapter(fetched.item), NSRange(location: Int(fetched.location), length: Int(fetched.length)), [], nil)
        }, fail: { error in
            try? destination.handle.close()
            try? FileManager.default.removeItem(at: destination.url)
            completionHandler(nil, nil, NSRange(location: 0, length: 0), [], error)
        })
    }

    // MARK: Changes from the Mac

    func createItem(basedOn itemTemplate: NSFileProviderItem, fields: NSFileProviderItemFields, contents url: URL?,
                    options: NSFileProviderCreateItemOptions = [], request: NSFileProviderRequest,
                    completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void) -> Progress {
        let (domain, token) = (domainID, UUID().uuidString)
        guard itemTemplate.parentItemIdentifier != .trashContainer else {
            completionHandler(nil, [], false, CocoaError(.featureUnsupported))
            return Progress(totalUnitCount: 1)
        }
        guard let kind = CreatedKind.of(itemTemplate.contentType) else {
            completionHandler(nil, [], false, CocoaError(.featureUnsupported))
            return Progress(totalUnitCount: 1)
        }
        let template = DHCreate(
            parentIdentifier: ItemIdentifiers.app(itemTemplate.parentItemIdentifier), filename: itemTemplate.filename,
            kind: kind, modified: (itemTemplate.contentModificationDate ?? nil)?.timeIntervalSince1970, permissions: nil,
            mayAlreadyExist: options.contains(.mayAlreadyExist))
        let link = link
        return run(progress: Progress(totalUnitCount: 100), token: token, about: itemTemplate.parentItemIdentifier, {
            let handle = try url.map { try FileHandle(forReadingFrom: $0) }
            defer { try? handle?.close() }
            let item: DHItem = try await link.request {
                $0.createItem(domain: domain, template: template, contents: handle, token: token, reply: $1)
            }
            completionHandler(ItemAdapter(item), [], false, nil)
        }, fail: { completionHandler(nil, [], false, $0) })
    }

    func modifyItem(_ item: NSFileProviderItem, baseVersion: NSFileProviderItemVersion, changedFields: NSFileProviderItemFields,
                    contents newContents: URL?, options: NSFileProviderModifyItemOptions = [], request: NSFileProviderRequest,
                    completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void) -> Progress {
        let (domain, token) = (domainID, UUID().uuidString)
        if changedFields.contains(.parentItemIdentifier), item.parentItemIdentifier == .trashContainer {
            completionHandler(nil, [], false, CocoaError(.featureUnsupported))
            return Progress(totalUnitCount: 1)
        }
        let change = DHModify(
            identifier: ItemIdentifiers.app(item.itemIdentifier),
            newName: changedFields.contains(.filename) ? item.filename : nil,
            newParentIdentifier: changedFields.contains(.parentItemIdentifier) ? ItemIdentifiers.app(item.parentItemIdentifier) : nil,
            modified: changedFields.contains(.contentModificationDate) ? (item.contentModificationDate ?? nil)?.timeIntervalSince1970 : nil,
            baseVersion: version(baseVersion), failOnConflict: options.contains(.failOnConflict))
        let contents = changedFields.contains(.contents) ? newContents : nil
        let link = link
        return run(progress: Progress(totalUnitCount: 100), token: token, about: item.itemIdentifier, {
            let handle = try contents.map { try FileHandle(forReadingFrom: $0) }
            defer { try? handle?.close() }
            let result: DHModifyResult = try await link.request {
                $0.modifyItem(domain: domain, change: change, contents: handle, token: token, reply: $1)
            }
            completionHandler(ItemAdapter(result.item), [], result.fetchContent, nil)
        }, fail: { completionHandler(nil, [], false, $0) })
    }

    func deleteItem(identifier: NSFileProviderItemIdentifier, baseVersion: NSFileProviderItemVersion, options: NSFileProviderDeleteItemOptions = [],
                    request: NSFileProviderRequest, completionHandler: @escaping (Error?) -> Void) -> Progress {
        let (domain, id) = (domainID, ItemIdentifiers.app(identifier))
        let base = version(baseVersion)
        let recursive = options.contains(.recursive)
        let link = link
        return run(about: identifier, {
            try await link.requestVoid { $0.deleteItem(domain: domain, identifier: id, baseVersion: base, recursive: recursive, reply: $1) }
            completionHandler(nil)
        }, fail: { completionHandler($0) })
    }

    // MARK: Thumbnails

    func fetchThumbnails(for itemIdentifiers: [NSFileProviderItemIdentifier], requestedSize size: CGSize,
                         perThumbnailCompletionHandler: @escaping (NSFileProviderItemIdentifier, Data?, Error?) -> Void,
                         completionHandler: @escaping (Error?) -> Void) -> Progress {
        let (domain, link) = (domainID, link)
        let pixels = max(Int(max(size.width, size.height)), 32)
        let progress = Progress(totalUnitCount: Int64(itemIdentifiers.count))
        let task = Task {
            await withTaskGroup(of: Void.self) { group in
                var pending = itemIdentifiers[...]
                var running = 0
                while let identifier = pending.popFirst() {
                    if running >= 4 { await group.next(); running -= 1 }
                    running += 1
                    group.addTask {
                        let id = ItemIdentifiers.app(identifier)
                        do {
                            let data: Data = try await link.request { $0.fetchThumbnail(domain: domain, identifier: id, maxPixel: pixels, reply: $1) }
                            perThumbnailCompletionHandler(identifier, data.isEmpty ? nil : data, nil)
                        } catch {
                            // No thumbnail for this item (a video, a file too big to look into): the system shows the icon.
                            perThumbnailCompletionHandler(identifier, nil, nil)
                        }
                        progress.completedUnitCount += 1
                    }
                }
            }
            completionHandler(Task.isCancelled ? CocoaError(.userCancelled) : nil)
        }
        progress.cancellationHandler = { task.cancel() }
        return progress
    }

    // MARK: Services

    func supportedServiceSources(for itemIdentifier: NSFileProviderItemIdentifier,
                                 completionHandler: @escaping ([NSFileProviderServiceSource]?, Error?) -> Void) -> Progress {
        completionHandler([ControlService.shared.source], nil)
        return Progress(totalUnitCount: 1)
    }
}
