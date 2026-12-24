import FileProvider

/// What an error that reaches the system must look like: an error of the File Provider or the Cocoa domain.
enum ProviderErrors {
    private static let connectionInterrupted = 4097
    private static let connectionInvalid = 4099
    private static let replyInvalid = 4101

    /// Deckhand is not running, or not answering: the system shows the location as unavailable and tries again when it is told
    /// (`signalErrorResolved`) that the cause is gone.
    static var unreachable: NSError { NSFileProviderError(.serverUnreachable) as NSError }

    /// What the system wants to read in an error, beyond its code: the item that a collision is with, the one whose deletion was
    /// rejected, the one that does not exist. The app names them by identifier, so the item is asked for.
    static func refine(_ error: NSError, identifier: NSFileProviderItemIdentifier?, domain: String, link: AppLink) async -> NSError {
        guard error.domain == NSFileProviderErrorDomain, let code = NSFileProviderError.Code(rawValue: error.code) else { return error }
        func item(_ id: String) async -> ItemAdapter? {
            guard let item: DHItem = try? await link.request({ $0.item(domain: domain, identifier: id, reply: $1) }) else { return nil }
            return ItemAdapter(item)
        }
        switch code {
        case .noSuchItem:
            guard let identifier else { return error }
            return NSError.fileProviderErrorForNonExistentItem(withIdentifier: identifier)
        case .filenameCollision:
            guard let id = error.userInfo[DriveXPC.collidingItemKey] as? String, let existing = await item(id) else { return error }
            return NSError.fileProviderErrorForCollision(with: existing)
        case .deletionRejected:
            guard let identifier, let current = await item(ItemIdentifiers.app(identifier)) else { return error }
            return NSError.fileProviderErrorForRejectedDeletion(of: current)
        default:
            return error
        }
    }

    static func map(_ error: Error) -> NSError {
        if error is CancellationError { return CocoaError(.userCancelled) as NSError }
        let error = error as NSError
        switch error.domain {
        case NSFileProviderErrorDomain:
            return error
        case NSCocoaErrorDomain:
            // The connection to the app went away (it quit, or crashed): the same as not being there.
            if error.code == connectionInterrupted || error.code == connectionInvalid { return unreachable }
            return error
        default:
            return NSError(domain: NSCocoaErrorDomain, code: replyInvalid, userInfo: [NSUnderlyingErrorKey: error])
        }
    }
}
