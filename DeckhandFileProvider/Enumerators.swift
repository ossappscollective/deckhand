import FileProvider
import Foundation

/// What the system lists: a folder, page by page (`enumerateItems`), and what changed in it (`enumerateChanges`). The working set is
/// the same, without the listing: the system reads the changes of everything it knows from it.
final class FolderEnumerator: NSObject, NSFileProviderEnumerator {
    private let domain: String
    /// The app's identifier of the container (`root`, `working-set` or an item).
    private let container: String
    private let link = AppLink.shared
    private let watcher = UUID().uuidString

    init(domain: String, container: String) {
        self.domain = domain
        self.container = container
        super.init()
    }

    /// An open folder is looked at for changes (the working set is not a folder). Saying so with each request lets the app know again
    /// after it was restarted.
    private func watch(_ watching: Bool) {
        if container != ItemIdentifiers.workingSet { link.watch(domain: domain, identifier: container, watcher: watcher, watching: watching) }
    }

    func invalidate() {
        watch(false)
    }

    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        guard container != ItemIdentifiers.workingSet else {
            observer.finishEnumerating(upTo: nil)
            return
        }
        let first = page.rawValue == NSFileProviderPage.initialPageSortedByName as Data || page.rawValue == NSFileProviderPage.initialPageSortedByDate as Data
        let pageData: Data? = first ? nil : page.rawValue
        let size = max(observer.suggestedPageSize ?? 0, 200)
        let (domain, container) = (domain, container)
        Task {
            do {
                let result: DHPage = try await link.request { $0.folderContent(domain: domain, identifier: container, page: pageData, pageSize: size, reply: $1) }
                self.watch(true)
                observer.didEnumerate(result.items.map(ItemAdapter.init))
                observer.finishEnumerating(upTo: result.nextPage.map { NSFileProviderPage(rawValue: $0) })
            } catch {
                observer.finishEnumeratingWithError(ProviderErrors.map(error))
            }
        }
    }

    func enumerateChanges(for observer: NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor) {
        let (domain, container) = (domain, container)
        let data = anchor.rawValue
        Task {
            watch(true)
            do {
                let result: DHChanges = try await link.request { $0.changes(domain: domain, container: container, anchor: data, reply: $1) }
                if !result.updated.isEmpty { observer.didUpdate(result.updated.map(ItemAdapter.init)) }
                if !result.deleted.isEmpty { observer.didDeleteItems(withIdentifiers: result.deleted.map(ItemIdentifiers.system)) }
                observer.finishEnumeratingChanges(upTo: NSFileProviderSyncAnchor(rawValue: result.anchor), moreComing: result.moreComing)
            } catch {
                observer.finishEnumeratingWithError(ProviderErrors.map(error))
            }
        }
    }

    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        let domain = domain
        Task {
            let data: Data? = try? await link.request { $0.currentAnchor(domain: domain, reply: $1) }
            completionHandler(data.map { NSFileProviderSyncAnchor(rawValue: $0) })
        }
    }
}
