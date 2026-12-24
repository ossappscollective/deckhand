import DriveProvider
import FileProvider
import Foundation

/// What the extension is told when a request fails: an error of the File Provider domain where the system has one for it (which it
/// acts on: it re-creates a deletion that was rejected, resolves a name collision), a Cocoa error otherwise.
nonisolated enum DriveXPCErrors {
    private static func provider(_ code: NSFileProviderError.Code, _ message: String?, colliding: String? = nil) -> NSError {
        var info: [String: Any] = [:]
        if let message { info[NSLocalizedDescriptionKey] = message }
        if let colliding { info[DriveXPC.collidingItemKey] = colliding }
        return NSError(domain: NSFileProviderErrorDomain, code: code.rawValue, userInfo: info)
    }

    private static func cocoa(_ code: CocoaError.Code, _ message: String?) -> NSError {
        NSError(domain: NSCocoaErrorDomain, code: code.rawValue, userInfo: message.map { [NSLocalizedDescriptionKey: $0] })
    }

    /// `writing` tells which Cocoa error a refusal by the device becomes (the system words them differently).
    static func make(_ error: Error, writing: Bool = false) -> NSError {
        guard let error = error as? ProviderError else {
            if error is CancellationError { return cocoa(.userCancelled, nil) }
            return failure(error)
        }
        let message = error.errorDescription
        switch error {
        case .noSuchItem: return provider(.noSuchItem, message)
        case .filenameCollision(let existing): return provider(.filenameCollision, message, colliding: existing)
        case .notAFolder, .isAFolder: return cocoa(.fileReadUnknown, message)
        case .directoryNotEmpty: return provider(.directoryNotEmpty, message)
        case .deletionRejected: return provider(.deletionRejected, message)
        case .permissionDenied: return cocoa(writing ? .fileWriteNoPermission : .fileReadNoPermission, message)
        case .readOnly: return cocoa(.fileWriteNoPermission, message)
        case .noSpace: return cocoa(.fileWriteOutOfSpace, message)
        case .syncAnchorExpired: return provider(.syncAnchorExpired, message)
        case .unreachable: return provider(.serverUnreachable, message)
        case .versionConflict: return provider(.localVersionConflictingWithServer, message)
        case .versionNoLongerAvailable: return provider(.versionNoLongerAvailable, message)
        case .invalidName: return cocoa(.fileWriteInvalidFileName, message)
        case .unsupported: return cocoa(.featureUnsupported, message)
        case .cancelled: return cocoa(.userCancelled, message)
        case .failed: return failure(error)
        }
    }

    /// What has no better name: the system retries it (a failure it cannot represent is a reply it cannot make sense of).
    private static func failure(_ error: Error) -> NSError {
        NSError(domain: NSCocoaErrorDomain, code: 4101, userInfo: [NSUnderlyingErrorKey: error as NSError,
                                                                   NSLocalizedDescriptionKey: error.localizedDescription])
    }
}
