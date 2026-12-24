import Foundation
import Synchronization

/// A device that can be put on the Mac as a drive.
public struct DriveDevice: Identifiable, Equatable, Sendable {
    public var serial: String
    public var name: String
    public var id: String { serial }

    public init(serial: String, name: String) {
        self.serial = serial
        self.name = name
    }

    public init(_ device: Device) {
        self.init(serial: device.serial ?? device.id, name: device.name)
    }

    /// Whether the device can be reached through adb now: an Android device or emulator that is up.
    public static func isAvailable(_ device: Device) -> Bool {
        device.platform == .android && device.state == .running
    }
}

public enum DriveState: Equatable, Sendable {
    case off
    case starting
    case mounted(URL)
    case stopping
    case failed(String)

    public var isMounted: Bool {
        if case .mounted = self { return true }
        return false
    }

    /// Something is running or mounted, so the mount point and the server are in use.
    public var isActive: Bool {
        switch self {
        case .off, .failed: false
        case .starting, .mounted, .stopping: true
        }
    }
}

/// What a `DriveMount` reports: where it is, and a line to show next to it (why it stopped, or why it could not).
public struct DriveMountStatus: Equatable, Sendable {
    public var state: DriveState = .off
    public var notice: String?

    public init(state: DriveState = .off, notice: String? = nil) {
        self.state = state
        self.notice = notice
    }
}

/// What the interface shows for a device.
public struct DriveStatus: Equatable, Sendable {
    public var drive: DriveState = .off
    /// The device is a location in Finder's sidebar (File Provider).
    public var finderLocation = false
    /// Files with data that has not reached the device yet.
    public var pendingWrites = 0
    /// Where the drive is (or is about to be) mounted.
    public var mountPoint: URL?
    /// What the drive says next to itself (`DriveMountStatus.notice`: in use, why it stopped), or why it failed. The drive owns it: it
    /// changes with the drive's state and nothing else.
    public var driveNotice: String?
    /// The device is not answering although its drive or Finder location stays up (`DriveMountService.waitingNotice`). Set and
    /// cleared when the device lists come in, whatever the drive says.
    public var deviceNotice: String?
    /// Why the Finder location could not be shown. Set when turning it on fails, and cleared by turning it on (again) or off.
    public var finderError: String?

    public init(drive: DriveState = .off, finderLocation: Bool = false, pendingWrites: Int = 0, mountPoint: URL? = nil,
                driveNotice: String? = nil, deviceNotice: String? = nil, finderError: String? = nil) {
        self.drive = drive
        self.finderLocation = finderLocation
        self.pendingWrites = pendingWrites
        self.mountPoint = mountPoint
        self.driveNotice = driveNotice
        self.deviceNotice = deviceNotice
        self.finderError = finderError
    }
}

public enum DriveMountError: LocalizedError, Equatable, Sendable {
    case timedOut(String)
    case mountFailed(String)
    case notVerified(String)
    case mountPointUnavailable(String)
    case invalidBaseFolder(String)
    case registryUnavailable(String)
    case serverFailed(String)
    case unavailable(String)

    public var errorDescription: String? {
        switch self {
        case .timedOut(let what): "\(what) did not answer in time"
        case .mountFailed(let reason): reason
        case .notVerified(let reason): "The drive did not come up: \(reason)"
        case .mountPointUnavailable(let path): "\(path) is not an empty folder"
        case .invalidBaseFolder(let path): "Drives cannot be mounted in \(path)"
        case .registryUnavailable(let reason): "Deckhand cannot record the drive, so it will not mount it (\(reason))"
        case .serverFailed(let reason): "The file server did not start: \(reason)"
        case .unavailable(let reason): reason
        }
    }
}

/// Time, as the drive code sees it, so that tests decide when a timeout is up.
public protocol DriveClock: Sendable {
    func sleep(for duration: Duration) async throws
}

public struct SystemDriveClock: DriveClock {
    public init() {}

    public func sleep(for duration: Duration) async throws {
        try await Task.sleep(for: duration)
    }
}

/// Hands one outcome to one waiter, whichever of the operation and the timer finishes first.
private final class Rendezvous<Value: Sendable>: Sendable {
    private struct State {
        var continuation: CheckedContinuation<Value, any Error>?
        var outcome: Result<Value, any Error>?
    }

    private let state = Mutex(State())

    func wait() async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            let ready = state.withLock { state -> Result<Value, any Error>? in
                if let outcome = state.outcome { return outcome }
                state.continuation = continuation
                return nil
            }
            if let ready { continuation.resume(with: ready) }
        }
    }

    func finish(_ outcome: Result<Value, any Error>) {
        let waiting = state.withLock { state -> CheckedContinuation<Value, any Error>? in
            guard state.outcome == nil else { return nil }
            state.outcome = outcome
            defer { state.continuation = nil }
            return state.continuation
        }
        waiting?.resume(with: outcome)
    }
}

enum DriveTimeout {
    /// Runs `operation` and gives up after `limit` with `DriveMountError.timedOut(what)`. The operation is cancelled but not waited
    /// for: a `mount_nfs` stuck in the kernel must not hold the caller as well. When the caller is cancelled the operation is
    /// cancelled and the timer keeps running, so a caller never waits longer than `limit` for an operation that ignores that.
    static func run<Value: Sendable>(_ limit: Duration, clock: any DriveClock, _ what: String,
                                     _ operation: @escaping @Sendable () async throws -> Value) async throws -> Value {
        let rendezvous = Rendezvous<Value>()
        let work = Task {
            do {
                rendezvous.finish(.success(try await operation()))
            } catch {
                rendezvous.finish(.failure(error))
            }
        }
        let timer = Task {
            do {
                try await clock.sleep(for: limit)
                rendezvous.finish(.failure(DriveMountError.timedOut(what)))
            } catch {}
        }
        return try await withTaskCancellationHandler {
            defer {
                timer.cancel()
                work.cancel()
            }
            return try await rendezvous.wait()
        } onCancel: {
            work.cancel()
        }
    }
}
