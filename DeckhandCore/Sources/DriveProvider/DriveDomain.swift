import Foundation

/// How a device is named as a File Provider domain: an identifier that is stable for the device, and a display name (the name of the
/// folder in `~/Library/CloudStorage` and of the Finder sidebar entry) that is not shared with another domain.
public enum DriveDomain {
    public static let identifierPrefix = "android-"

    /// Derived from the serial, so the same device always gets the same domain. A serial with characters that do not belong in an
    /// identifier (`192.168.1.5:5555`) is cleaned up and given a short hash, so that two serials never collide.
    public static func identifier(forSerial serial: String) -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        var cleaned = String(serial.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" })
        if cleaned != serial || cleaned.count > 64 || cleaned.isEmpty {
            cleaned = String(cleaned.prefix(48)) + "-" + shortHash(serial)
        }
        return identifierPrefix + cleaned
    }

    public static func isDeckhandDomain(_ identifier: String) -> Bool {
        identifier.hasPrefix(identifierPrefix)
    }

    /// The name of the device for a folder name: no `/` or `:` (Finder shows `:` as `/`), and one that is not in `taken` (compared
    /// without regard to case). A second device with the same name gets its serial added.
    public static func displayName(deviceName: String, serial: String, taken: Set<String>) -> String {
        let cleaned = deviceName.map { $0 == "/" || $0 == ":" ? "-" : $0 }.map(String.init).joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let base = cleaned.isEmpty ? "Android" : cleaned
        let lowered = Set(taken.map { $0.lowercased() })
        if !lowered.contains(base.lowercased()) { return base }
        let withSerial = "\(base) (\(serial.map { $0 == "/" || $0 == ":" ? "-" : $0 }.map(String.init).joined()))"
        if !lowered.contains(withSerial.lowercased()) { return withSerial }
        var number = 2
        while lowered.contains("\(withSerial) \(number)".lowercased()) { number += 1 }
        return "\(withSerial) \(number)"
    }

    /// 32-bit FNV-1a as 8 hex digits (`Hasher` is seeded per run, an identifier must not be).
    static func shortHash(_ text: String) -> String {
        var hash: UInt32 = 2_166_136_261
        for byte in text.utf8 {
            hash ^= UInt32(byte)
            hash = hash &* 16_777_619
        }
        return String(hash, radix: 16).leftPadded(to: 8)
    }
}

private extension String {
    func leftPadded(to length: Int) -> String {
        count >= length ? self : String(repeating: "0", count: length - count) + self
    }
}
