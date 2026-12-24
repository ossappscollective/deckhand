import FileProvider
import Foundation
import os

/// The service that lets Deckhand reach the extension: an anonymous listener whose endpoint the system hands to Deckhand when it asks
/// for the service by name (`NSFileProviderManager.getService`). Deckhand then calls `setEndpoint` with its own listener's endpoint.
final class ControlService: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
    // The listener is created once and never changes.
    static let shared = ControlService()

    private let listener = NSXPCListener.anonymous()
    private let log = Logger(subsystem: DriveXPC.extensionBundleIdentifier, category: "control")

    override private init() {
        super.init()
        listener.delegate = self
        listener.resume()
    }

    let source: any NSFileProviderServiceSource = ControlServiceSource()

    var endpoint: NSXPCListenerEndpoint { listener.endpoint }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.setCodeSigningRequirement(DriveXPC.peerRequirement(for: DriveXPC.appBundleIdentifier))
        connection.exportedInterface = DriveXPC.controlInterface()
        connection.exportedObject = ExtensionControlHandler()
        connection.resume()
        log.info("Deckhand connected to the control service")
        return true
    }
}

final class ControlServiceSource: NSObject, NSFileProviderServiceSource {
    var serviceName: NSFileProviderServiceName { NSFileProviderServiceName(DriveXPC.controlServiceName) }

    func makeListenerEndpoint() throws -> NSXPCListenerEndpoint {
        ControlService.shared.endpoint
    }

    var isRestricted: Bool { true }
}

/// What Deckhand calls on the extension, over either connection.
final class ExtensionControlHandler: NSObject, DriveExtensionControl {
    func setEndpoint(_ endpoint: NSXPCListenerEndpoint, reply: @escaping @Sendable () -> Void) {
        AppLink.shared.endpointArrived(endpoint)
        reply()
    }

    func reportProgress(token: String, completed: Int64, total: Int64) {
        AppLink.shared.reportProgress(token: token, completed: completed, total: total)
    }
}
