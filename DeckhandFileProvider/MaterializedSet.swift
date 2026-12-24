import FileProvider
import Foundation
import UniformTypeIdentifiers
import os

/// The folders the system holds on disk. It does not list such a folder again when it is opened, so a change on the device has to be
/// told to it (through the working set); the app does that for the folders named here. The system says that the set changed
/// (`materializedItemsDidChange`), and this reads it, a moment later because it changes with every folder that is opened.
final class MaterializedSet: @unchecked Sendable {
    // The lock guards `dirty` and `running`.
    private let lock = NSLock()
    private var dirty = false
    private var running = false
    private let domain: String
    private let manager: NSFileProviderManager
    private let link: AppLink
    private let log = Logger(subsystem: DriveXPC.extensionBundleIdentifier, category: "materialized")

    /// How long the set has to stay as it is before it is read.
    var settle: Duration = .seconds(1)

    init(domain: String, manager: NSFileProviderManager, link: AppLink) {
        self.domain = domain
        self.manager = manager
        self.link = link
    }

    func changed() {
        guard markDirty() else { return }
        Task { await self.run() }
    }

    /// Notes that the set changed; whether a run has to be started for it.
    private func markDirty() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        dirty = true
        let start = !running
        running = true
        return start
    }

    private func beginRead() {
        lock.lock()
        dirty = false
        lock.unlock()
    }

    /// Whether the set changed while it was read (the run then goes on).
    private func finishRead() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if !dirty { running = false }
        return dirty
    }

    private func run() async {
        repeat {
            try? await Task.sleep(for: settle)
            beginRead()
            do {
                let folders = try await readFolders()
                link.setMaterialized(domain: domain, identifiers: folders)
            } catch {
                log.error("cannot read the materialized set: \(error.localizedDescription)")
            }
        } while finishRead()
    }

    /// The identifiers (the app's) of the folders in the set.
    private func readFolders() async throws -> [String] {
        var folders: [String] = []
        var page = NSFileProviderPage(rawValue: Data())
        while true {
            let result: PageObserver.Result = await withCheckedContinuation { continuation in
                manager.enumeratorForMaterializedItems().enumerateItems(for: PageObserver(continuation), startingAt: page)
            }
            switch result {
            case .failure(let error): throw error
            case .page(let identifiers, let next):
                folders += identifiers
                guard let next else { return folders }
                page = next
            }
        }
    }
}

/// Collects one page of an enumeration: the folders in it, and where the next page starts.
private final class PageObserver: NSObject, NSFileProviderEnumerationObserver, @unchecked Sendable {
    enum Result: Sendable {
        case page(folders: [String], next: NSFileProviderPage?)
        case failure(Error)
    }

    // The enumerator calls from its own queue; `folders` is only read when it has finished.
    private var folders: [String] = []
    private var continuation: CheckedContinuation<Result, Never>?

    init(_ continuation: CheckedContinuation<Result, Never>) {
        self.continuation = continuation
    }

    var suggestedPageSize: Int { 2_000 }

    func didEnumerate(_ updatedItems: [any NSFileProviderItemProtocol]) {
        for item in updatedItems where item.contentType?.conforms(to: .folder) == true {
            folders.append(ItemIdentifiers.app(item.itemIdentifier))
        }
    }

    func finishEnumerating(upTo nextPage: NSFileProviderPage?) {
        continuation?.resume(returning: .page(folders: folders, next: nextPage))
        continuation = nil
    }

    func finishEnumeratingWithError(_ error: any Error) {
        continuation?.resume(returning: .failure(error))
        continuation = nil
    }
}
