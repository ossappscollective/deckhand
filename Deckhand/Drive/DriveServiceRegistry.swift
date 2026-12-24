import DriveProvider
import Foundation

/// The service of each mounted device, by File Provider domain identifier. The extension asks by domain, from any thread.
actor DriveServiceRegistry {
    private var services: [String: DriveProviderService] = [:]

    func register(_ service: DriveProviderService, for domain: String) {
        services[domain] = service
    }

    func remove(_ domain: String) {
        services[domain] = nil
    }

    func service(for domain: String) throws -> DriveProviderService {
        guard let service = services[domain] else { throw ProviderError.unreachable("This device is not connected to Deckhand") }
        return service
    }

    var all: [DriveProviderService] { Array(services.values) }
}
