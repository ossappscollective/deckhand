import Foundation

/// How a device's adb connections behave. The defaults suit a phone on a cable and a slow Wi-Fi link alike: a read is
/// given 30 s before the link counts as dead.
public struct AdbOptions: Sendable {
    public var host: String
    public var port: UInt16
    /// How long one read or write may wait for the adb server.
    public var readTimeout: TimeInterval
    public var connectTimeout: TimeInterval
    /// The most connections in use at once (sync sessions and shell commands together); more operations wait their turn.
    public var maxConnections: Int
    /// The most idle sync connections kept for the next operation.
    public var maxIdleConnections: Int
    /// Called (on a worker thread, and waited for) when the adb server does not answer: start it, as `adb start-server` does.
    /// The connection is tried once more afterwards.
    public var startServer: (@Sendable () -> Void)?
    /// The most entries one folder listing may hold; a device that sends more is not believed (its answer would fill the memory).
    public var maxListingEntries: Int

    public init(host: String = "127.0.0.1", port: UInt16 = 5037, readTimeout: TimeInterval = 30, connectTimeout: TimeInterval = 5,
                maxConnections: Int = 8, maxIdleConnections: Int = 4, startServer: (@Sendable () -> Void)? = nil,
                maxListingEntries: Int = 1_000_000) {
        self.host = host
        self.port = port
        self.readTimeout = readTimeout
        self.connectTimeout = connectTimeout
        self.maxConnections = max(1, maxConnections)
        self.maxIdleConnections = max(0, maxIdleConnections)
        self.startServer = startServer
        self.maxListingEntries = max(1, maxListingEntries)
    }
}
