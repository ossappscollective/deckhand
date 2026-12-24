import DriveAdb
import DriveKit
import DriveNFS
import Foundation
import os

/// The device's file system, and what must be done when nobody uses it any more.
public struct DriveFileSystemHandle: Sendable {
    public var fileSystem: any DeviceFileSystem
    public var close: @Sendable () async -> Void

    public init(fileSystem: any DeviceFileSystem, close: @escaping @Sendable () async -> Void = {}) {
        self.fileSystem = fileSystem
        self.close = close
    }
}

/// A server that puts a `DeviceFileSystem` on the loopback address.
public protocol DriveServer: Sendable {
    /// Starts listening and returns the port.
    func start() async throws -> UInt16
    /// Uploads what is pending.
    func flush() async throws
    /// Stops listening, uploads what is pending. Only called when nothing is mounted from it.
    func stop() async
    /// Files with data that is not on the device yet.
    var pendingWrites: Int { get }
}

/// Where a drive gets its file system and its server from. Tests supply fakes: none of them opens a socket.
public protocol DriveBackend: Sendable {
    func makeFileSystem(for device: DriveDevice, settings: DriveSettings) -> DriveFileSystemHandle
    /// `displayName` is the device's name: the volume is called by it in Finder (the mount folder has a name of its own).
    func makeServer(fileSystem: any DeviceFileSystem, settings: DriveSettings, displayName: String) -> any DriveServer
}

/// An Android device over adb (`AndroidDeviceFileSystem`, cached by `CachedDeviceFileSystem`), served by `NFSServer`.
public struct NFSDriveBackend: DriveBackend {
    private let adbOptions: @Sendable () -> AdbOptions

    /// `adbOptions` is where the adb server is (and how to start it); the default is the usual one on `127.0.0.1:5037`.
    public init(adbOptions: @escaping @Sendable () -> AdbOptions = { AdbOptions() }) {
        self.adbOptions = adbOptions
    }

    public func makeFileSystem(for device: DriveDevice, settings: DriveSettings) -> DriveFileSystemHandle {
        let android = AndroidDeviceFileSystem(serial: device.serial, root: settings.deviceRoot, options: adbOptions())
        let cached = CachedDeviceFileSystem(android, configuration: settings.cacheConfiguration)
        return DriveFileSystemHandle(fileSystem: cached) {
            await cached.settle()
            await cached.invalidateAll()
            android.close()
        }
    }

    public func makeServer(fileSystem: any DeviceFileSystem, settings: DriveSettings, displayName: String) -> any DriveServer {
        let logger = Logger(subsystem: "com.ossappscollective.Deckhand", category: "drive")
        let export = NFSExport(fileSystem: fileSystem, rootPath: settings.deviceRoot, options: settings.exportOptions)
        return NFSDriveServer(NFSServer(export: export, displayName: displayName, log: { logger.info("\($0, privacy: .public)") }))
    }
}

struct NFSDriveServer: DriveServer {
    private let server: NFSServer

    init(_ server: NFSServer) {
        self.server = server
    }

    func start() async throws -> UInt16 { try await server.start() }
    func flush() async throws { try await server.flushAll() }
    func stop() async { await server.stop() }
    var pendingWrites: Int { server.stats.pendingWrites }
}
