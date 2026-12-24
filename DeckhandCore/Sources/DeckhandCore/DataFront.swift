import Foundation

extension Data {
    /// Removes the first `count` bytes into a fresh storage. `removeFirst` is not used on a stream buffer: on a `Data` it
    /// only moves the start of a slice, appending to that slice keeps the whole storage from the first byte ever read, and
    /// a buffer that is filled and drained for hours then holds every byte that went through it.
    mutating func dropFront(_ count: Int) {
        guard count > 0 else { return }
        self = Data(dropFirst(count))
    }

    /// The big-endian unsigned integer of `width` bytes that starts `offset` bytes after the first one.
    func bigEndian(at offset: Int, width: Int) -> UInt64 {
        var value: UInt64 = 0
        var index = startIndex + offset
        for _ in 0..<width {
            value = value << 8 | UInt64(self[index])
            index += 1
        }
        return value
    }
}
