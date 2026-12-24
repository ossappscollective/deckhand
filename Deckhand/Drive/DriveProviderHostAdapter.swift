import DeckhandCore
import DriveKit
import Foundation

/// Why a device cannot be shown in Finder yet, in the words the interface shows. `DriveProviderHost` fails with the system's error;
/// the views recognise this text to explain the one-time step in System Settings.
enum FinderLocationError: LocalizedError {
    case needsApproval

    static let approvalMessage = "Deckhand's Finder extension is not switched on yet."

    var errorDescription: String? { Self.approvalMessage }
}

/// Gives the drive service its Finder side: `DriveProviderHost` (which is main-actor bound) behind `FileProviderDomainManaging`.
struct DriveProviderHostAdapter: FileProviderDomainManaging {
    private let host: DriveProviderHost

    @MainActor
    init(host: DriveProviderHost) {
        self.host = host
    }

    func addDevice(serial: String, name: String, fileSystem: any DeviceFileSystem, rootPath: String, readOnly: Bool) async throws {
        do {
            try await host.addDevice(serial: serial, name: name, fileSystem: fileSystem, rootPath: rootPath, readOnly: readOnly)
        } catch DriveProviderHostError.extensionUnavailable {
            throw FinderLocationError.needsApproval
        }
    }

    func removeDevice(serial: String) async {
        await host.removeDevice(serial: serial)
    }

    func userVisibleURL(forSerial serial: String) async -> URL? {
        try? await host.userVisibleURL(serial: serial)
    }
}
