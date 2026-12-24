import DriveKit
import Foundation

/// What can go wrong between the Mac and a device, before it is told in the words of `DeviceFileSystemError`.
enum AdbError: Error, Equatable {
    /// The adb server is not there (nothing listens on its port).
    case serverUnreachable(String)
    /// The adb server refused a request (`FAIL` and a reason), or a sync request failed on the device.
    case refused(String)
    /// The device is not connected, is offline, or its transport closed.
    case deviceGone(String)
    /// The connection ended in the middle of a message (the adb server restarted, the cable was pulled).
    case connectionLost(String)
    /// Nothing arrived within the read timeout.
    case timeout
    /// The other end said something the protocol does not allow.
    case protocolViolation(String)
    case pathTooLong(String)
    /// A sync request failed on the device with this error number (`STA2`, `LST2`).
    case deviceError(UInt32)
    /// A command ran and failed on the device.
    case commandFailed(status: Int32, message: String)
}

/// The words of `strerror` as the device's tools print them, and the error each one stands for. The adb sync `FAIL`
/// frames and the stderr of `mv`, `mkdir`, `rm` and the rest all carry these.
enum DeviceErrno {
    static func map(_ message: String, path: String) -> DeviceFileSystemError? {
        let text = message.lowercased()
        if text.contains("no such file or directory") { return .notFound(path) }
        if text.contains("permission denied") || text.contains("operation not permitted")
            || text.contains("read-only file system") { return .permissionDenied(path) }
        if text.contains("file exists") { return .alreadyExists(path) }
        if text.contains("directory not empty") { return .notEmpty(path) }
        if text.contains("no space left on device") || text.contains("quota exceeded") { return .noSpace }
        if text.contains("not a directory") { return .notADirectory(path) }
        if text.contains("is a directory") { return .isADirectory(path) }
        return nil
    }

    /// The error number in `LIS2`/`STA2` answers (Linux numbers: the device's, not the Mac's).
    static func map(errno code: UInt32, path: String) -> DeviceFileSystemError {
        switch code {
        case 2: .notFound(path)
        case 1, 13, 30: .permissionDenied(path)
        case 17: .alreadyExists(path)
        case 39: .notEmpty(path)
        case 28, 122: .noSpace
        case 20: .notADirectory(path)
        case 21: .isADirectory(path)
        default: .failed("\(path): error \(code) on the device")
        }
    }
}
