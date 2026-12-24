import Foundation

enum XDRError: Error, Equatable {
    /// The message ends before the value does.
    case truncated
    /// A length is above what the caller allows.
    case tooLong
    /// A value the type cannot have (a boolean that is neither 0 nor 1, a string that is not UTF-8).
    case invalid
}

/// Writes XDR (RFC 4506): everything is big endian and padded to four bytes.
struct XDRWriter {
    private(set) var bytes: [UInt8] = []

    init(capacity: Int = 128) {
        bytes.reserveCapacity(capacity)
    }

    mutating func uint32(_ value: UInt32) {
        withUnsafeBytes(of: value.bigEndian) { bytes.append(contentsOf: $0) }
    }

    mutating func int32(_ value: Int32) {
        uint32(UInt32(bitPattern: value))
    }

    mutating func uint64(_ value: UInt64) {
        withUnsafeBytes(of: value.bigEndian) { bytes.append(contentsOf: $0) }
    }

    mutating func bool(_ value: Bool) {
        uint32(value ? 1 : 0)
    }

    /// Bytes of a known length (no length word), padded.
    mutating func fixedOpaque(_ value: [UInt8]) {
        bytes.append(contentsOf: value)
        bytes.append(contentsOf: repeatElement(0, count: (4 - value.count & 3) & 3))
    }

    /// A length word, then the bytes, padded.
    mutating func opaque(_ value: [UInt8]) {
        uint32(UInt32(truncatingIfNeeded: value.count))
        fixedOpaque(value)
    }

    mutating func opaque(_ value: Data) {
        uint32(UInt32(truncatingIfNeeded: value.count))
        bytes.append(contentsOf: value)
        bytes.append(contentsOf: repeatElement(0, count: (4 - value.count & 3) & 3))
    }

    mutating func string(_ value: String) {
        opaque(Array(value.utf8))
    }

    mutating func append(_ other: XDRWriter) {
        bytes.append(contentsOf: other.bytes)
    }
}

/// Reads XDR. Every read checks what is left, so a short or hostile message throws instead of trapping.
struct XDRReader {
    let bytes: [UInt8]
    private(set) var offset: Int

    init(_ bytes: [UInt8], offset: Int = 0) {
        self.bytes = bytes
        self.offset = offset
    }

    var remaining: Int { bytes.count - offset }

    mutating func uint32() throws -> UInt32 {
        guard remaining >= 4 else { throw XDRError.truncated }
        let value = UInt32(bytes[offset]) << 24 | UInt32(bytes[offset + 1]) << 16 | UInt32(bytes[offset + 2]) << 8 | UInt32(bytes[offset + 3])
        offset += 4
        return value
    }

    mutating func int32() throws -> Int32 {
        Int32(bitPattern: try uint32())
    }

    mutating func uint64() throws -> UInt64 {
        let high = try uint32()
        let low = try uint32()
        return UInt64(high) << 32 | UInt64(low)
    }

    /// Only 0 and 1 are booleans in XDR.
    mutating func bool() throws -> Bool {
        switch try uint32() {
        case 0: return false
        case 1: return true
        default: throw XDRError.invalid
        }
    }

    mutating func fixedOpaque(_ count: Int) throws -> [UInt8] {
        guard count >= 0 else { throw XDRError.invalid }
        let padded = count + ((4 - count & 3) & 3)
        guard remaining >= padded else { throw XDRError.truncated }
        let value = Array(bytes[offset..<offset + count])
        offset += padded
        return value
    }

    mutating func opaque(maxLength: Int) throws -> [UInt8] {
        let length = Int(try uint32())
        guard length <= maxLength else { throw XDRError.tooLong }
        return try fixedOpaque(length)
    }

    /// A UTF-8 string of at most `maxLength` bytes.
    mutating func string(maxLength: Int) throws -> String {
        let raw = try opaque(maxLength: maxLength)
        guard let value = String(utf8Bytes: raw) else { throw XDRError.invalid }
        return value
    }

    mutating func skip(_ count: Int) throws {
        guard count >= 0, remaining >= count else { throw XDRError.truncated }
        offset += count
    }
}

extension String {
    /// `nil` when the bytes are not valid UTF-8.
    init?(utf8Bytes bytes: [UInt8]) {
        guard let value = String(validating: bytes, as: UTF8.self) else { return nil }
        self = value
    }
}
