import Foundation

/// Which bytes of a file a partial fetch reads for the range the system asked for.
///
/// The system gives the smallest range it needs and the alignment its sparse file wants. Reading a little more than that pays: each
/// read on the device costs a round trip, and a player that reads 64 KiB of a video asks for the next 64 KiB a moment later. A small
/// file is read whole (one transfer is cheaper than several), and a large one never is unless the system asks for all of it.
struct RangePlan: Equatable, Sendable {
    var start: UInt64
    /// The end of the range, which is the end of the file when it is not a multiple of the alignment.
    var end: UInt64
    var isWholeFile: Bool

    var length: UInt64 { end - start }

    static func make(location: UInt64, length: UInt64, alignment: UInt64, fileSize: UInt64, minimumLength: UInt64,
                     wholeFileThreshold: UInt64) -> RangePlan {
        if fileSize == 0 || fileSize <= wholeFileThreshold { return RangePlan(start: 0, end: fileSize, isWholeFile: true) }
        let unit = max(alignment, 1)
        let requestedStart = min(location, fileSize)
        let (summed, overflow) = location.addingReportingOverflow(length)
        let requestedEnd = min(overflow ? UInt64.max : summed, fileSize)
        let start = requestedStart / unit * unit
        var end = alignUp(requestedEnd, to: unit)
        if end - start < minimumLength { end = start + alignUp(minimumLength, to: unit) }
        end = min(end, fileSize)
        if start == 0 && end == fileSize { return RangePlan(start: 0, end: fileSize, isWholeFile: true) }
        return RangePlan(start: start, end: end, isWholeFile: false)
    }

    private static func alignUp(_ value: UInt64, to unit: UInt64) -> UInt64 {
        let (sum, overflow) = value.addingReportingOverflow(unit - 1)
        return overflow ? UInt64.max / unit * unit : sum / unit * unit
    }
}
