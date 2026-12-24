import FileProvider
import Foundation

enum DriveProviderHostError: LocalizedError {
    case notMounted(String)
    /// The system does not know the extension: Deckhand has not been started from where it is installed, or the extension is not
    /// allowed (not switched on in System Settings yet).
    case extensionUnavailable(Error)
    /// The domain could not be added for another reason (a name the system rejects, its own error, a full disk): the system's words
    /// are the explanation, and System Settings would not help.
    case failed(Error)

    var errorDescription: String? {
        switch self {
        case .notMounted(let serial): "\(serial) is not shown in Finder"
        case .extensionUnavailable(let error):
            "The Finder extension of Deckhand is not available (\(error.localizedDescription)). Open Deckhand from the Applications folder and allow its extension in System Settings > General > Login Items & Extensions."
        case .failed(let error): error.localizedDescription
        }
    }

    /// What a failure of `NSFileProviderManager.add` means: only an extension the system cannot find (or launch) is the one-time
    /// approval; anything else keeps its own message.
    static func classify(addingFailure error: Error) -> DriveProviderHostError {
        let error = error as NSError
        guard error.domain == NSFileProviderErrorDomain,
              let code = NSFileProviderError.Code(rawValue: error.code),
              code == .providerNotFound || code == .applicationExtensionNotFound
        else { return .failed(error) }
        return .extensionUnavailable(error)
    }
}
