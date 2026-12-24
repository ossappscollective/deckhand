import Foundation
import Testing
@testable import DeckhandCore

// The parsers that read a live stream (a phone's mirror, a simulator's mirror, the control socket, the proxy's connections)
// keep a Data of what has arrived and cut packets off its front. `Data.removeFirst` keeps the storage from the first byte
// that ever went through, so a stream that ran for a while held every byte of it: a phone's mirror grew by 1.3 MB/s.

/// The memory the process owns right now, in bytes (what Activity Monitor calls Memory).
private func footprint() -> Int {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let status = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return status == KERN_SUCCESS ? Int(info.phys_footprint) : 0
}

private let megabyte = 1 << 20
/// What a run may add to the footprint. A leaking buffer adds the whole stream (more than half a gigabyte); other tests that
/// run at the same time (the footprint is the whole process's) add some noise, so a run is judged by its steadiest samples.
private let allowedGrowth = 192 * megabyte
private let streamSize = 320 * megabyte
/// The footprint is the whole process's, so it only means something when these tests run alone (other suites running at the same
/// time hold gigabytes of their own): `DECKHAND_FOOTPRINT_TESTS=1 swift test --filter "Stream buffers"`. The default check of a
/// leak is `bufferStart`, which is exact.
private let footprintChecks = ProcessInfo.processInfo.environment["DECKHAND_FOOTPRINT_TESTS"] == "1"

private func be32(_ value: Int) -> [UInt8] { (0..<4).map { UInt8((value >> (8 * (3 - $0))) & 0xff) } }

/// The growth a run is judged by: the lowest of the samples taken in its last quarter. A leak keeps growing round after round,
/// so even its lowest late sample is far above the limit; a spike of another test running at the same time does not stay.
private func steadiestGrowth(_ samples: [Int]) -> Int {
    samples.suffix(max(1, samples.count / 4)).min() ?? 0
}

/// Hands `stream` over in pieces of `piece` bytes, `repeats` times, and returns how much the footprint grew from the
/// second round on (the first one lets the allocator settle), as `steadiestGrowth` sees it.
private func footprintGrowth(of stream: Data, repeats: Int, piece: Int, push: (Data) throws -> Void) rethrows -> Int {
    var baseline = 0
    var samples: [Int] = []
    for round in 0..<repeats {
        if round == 1 { baseline = footprint() }
        var offset = 0
        while offset < stream.count {
            let end = min(offset + piece, stream.count)
            try push(stream.subdata(in: offset..<end))
            offset = end
        }
        if round >= 1 { samples.append(footprint() - baseline) }
    }
    return steadiestGrowth(samples)
}

// MARK: scrcpy video stream

private func scrcpyHandshake() -> Data {
    var name = Array("phone".utf8)
    name += [UInt8](repeating: 0, count: 64 - name.count)
    return Data(name + Array("h264".utf8) + [0x80, 0, 0, 0] + be32(576) + be32(1280))
}

private func scrcpyPacket(_ payload: [UInt8], flags: UInt8 = 0) -> Data {
    Data([flags, 0, 0, 0, 0, 0, 0, 0] + be32(payload.count) + payload)
}

@Suite("Stream buffers", .serialized)
struct StreamBufferTests {
    // MARK: ScrcpyStreamParser

    @Test func scrcpyParserKeepsNoMemoryOfWhatWentThrough() throws {
        var parser = ScrcpyStreamParser()
        _ = try parser.push(scrcpyHandshake())
        let payload = [UInt8](repeating: 0x41, count: 50_000)
        var round = Data()
        for _ in 0..<40 { round += scrcpyPacket(payload) }   // 2 MB of packets that straddle the 16 KB reads
        var packets = 0
        let growth = try footprintGrowth(of: round, repeats: streamSize / round.count + 1, piece: 16 * 1024) {
            packets += try parser.push($0).count
        }
        print("FOOTPRINT scrcpy stream parser: grew \(growth / megabyte) MB over \(streamSize / megabyte) MB")
        #expect(packets >= 40 * (streamSize / round.count))
        if footprintChecks { #expect(growth < allowedGrowth) }
        #expect(parser.pendingCount < 64 * 1024)
        #expect(parser.bufferStart < 64 * 1024)
    }

    @Test func scrcpyParserHandlesEverySplitOfTheStream() throws {
        let first: [UInt8] = [0, 0, 0, 1, 0x67, 1, 2]
        let second: [UInt8] = [0, 0, 0, 1, 0x65, 9, 9, 9]
        let session = Data([0x80, 0, 0, 0] + be32(2400) + be32(1080))
        let stream = scrcpyHandshake() + scrcpyPacket(first, flags: 0x40) + session + scrcpyPacket([]) + scrcpyPacket(second)
        for cut in 0...stream.count {
            var parser = ScrcpyStreamParser()
            var packets = try parser.push(stream.prefix(cut))
            packets += try parser.push(stream.dropFirst(cut))
            #expect(packets == [Data(first), Data(), Data(second)], "split at \(cut)")
            #expect(parser.deviceName == "phone")
            #expect(parser.width == 2400 && parser.height == 1080)
            #expect(parser.pendingCount == 0)
        }
    }

    @Test func scrcpyParserTakesThreeByteReads() throws {
        let payloads: [[UInt8]] = (0..<20).map { [UInt8](repeating: UInt8($0), count: $0 * 7) }
        var stream = scrcpyHandshake()
        for payload in payloads { stream += scrcpyPacket(payload) }
        var parser = ScrcpyStreamParser()
        var packets: [Data] = []
        var offset = 0
        while offset < stream.count {
            packets += try parser.push(stream.subdata(in: offset..<min(offset + 3, stream.count)))
            offset += 3
        }
        #expect(packets == payloads.map { Data($0) })
    }

    @Test func scrcpyParserReturnsManyPacketsOfOneReadInOrder() throws {
        var stream = scrcpyHandshake()
        for index in 0..<2000 { stream += scrcpyPacket([UInt8(index & 0xff), UInt8(index >> 8)]) }
        var parser = ScrcpyStreamParser()
        let packets = try parser.push(stream)
        #expect(packets.count == 2000)
        #expect(packets[1999] == Data([UInt8(1999 & 0xff), UInt8(1999 >> 8)]))
        #expect(parser.pendingCount == 0)
    }

    @Test func scrcpyParserKeepsWhatItReadBeforeAnError() throws {
        var parser = ScrcpyStreamParser()
        let stream = scrcpyHandshake() + scrcpyPacket([1]) + Data([0, 0, 0, 0, 0, 0, 0, 0] + be32(0x7fff_ffff))
        #expect(throws: ScrcpyStreamParser.ParseError.oversizedPacket(0x7fff_ffff)) { _ = try parser.push(stream) }
    }

    // MARK: ScrcpyDeviceMessageParser

    private func clipboard(_ text: String) -> [UInt8] { [0] + be32(text.utf8.count) + Array(text.utf8) }

    @Test func deviceMessageParserKeepsNoMemoryOfWhatWentThrough() {
        var parser = ScrcpyDeviceMessageParser()
        let text = String(repeating: "é", count: 8_000)   // 16 KB, in two-byte characters
        var round = Data()
        for index in 0..<64 {
            round += clipboard(text)
            round += [1] + [UInt8](repeating: 0, count: 7) + [UInt8(index)]
            round += [2, 0, 1, 0, 3, 7, 7, 7]
        }
        var messages = 0
        let growth = footprintGrowth(of: round, repeats: streamSize / round.count + 1, piece: 4096) {
            messages += parser.push($0).count
        }
        print("FOOTPRINT scrcpy device messages: grew \(growth / megabyte) MB over \(streamSize / megabyte) MB")
        #expect(messages >= 3 * 64 * (streamSize / round.count))
        if footprintChecks { #expect(growth < allowedGrowth) }
        #expect(parser.pendingCount < 32 * 1024)
        #expect(parser.bufferStart < 64 * 1024)
    }

    @Test func deviceMessageParserHandlesEverySplit() {
        let text = "héllo wörld"
        let stream = Data(clipboard(text) + [1, 0, 0, 0, 0, 0, 0, 1, 2] + [2, 0, 1, 0, 2, 9, 9] + clipboard("") + clipboard("z"))
        let expected: [ScrcpyDeviceMessage] = [.clipboard(text), .clipboardAck(258), .other, .clipboard(""), .clipboard("z")]
        for cut in 0...stream.count {
            var parser = ScrcpyDeviceMessageParser()
            let messages = parser.push(stream.prefix(cut)) + parser.push(stream.dropFirst(cut))
            #expect(messages == expected, "split at \(cut)")
            #expect(parser.pendingCount == 0)
        }
    }

    @Test func deviceMessageParserDropsAnAbsurdClipboardAndWhatFollowsIt() {
        var parser = ScrcpyDeviceMessageParser()
        #expect(parser.push(Data(clipboard("a") + [0, 0xff, 0xff, 0xff, 0xff, 1, 2, 3])) == [.clipboard("a")])
        #expect(parser.pendingCount == 0)
        #expect(parser.push(Data(clipboard("b"))) == [.clipboard("b")])
    }

    @Test func deviceMessageParserWaitsForTheRestOfAMessage() {
        var parser = ScrcpyDeviceMessageParser()
        #expect(parser.push(Data([0, 0, 0])).isEmpty)
        #expect(parser.pendingCount == 3)
        #expect(parser.push(Data([0, 4, 0x61, 0x62])).isEmpty)
        #expect(parser.push(Data([0x63, 0x64, 1])) == [.clipboard("abcd")])
        #expect(parser.pendingCount == 1)
    }

    // MARK: AVCCStreamParser

    private func avccChunk(tag: UInt8, _ payload: [UInt8]) -> Data {
        Data(be32(payload.count + 1) + [tag] + payload)
    }

    @Test func avccParserKeepsNoMemoryOfWhatWentThrough() throws {
        var parser = AVCCStreamParser()
        let payload = [UInt8](repeating: 0x33, count: 40_000)
        var round = Data()
        for _ in 0..<50 { round += avccChunk(tag: 3, payload) }
        var chunks = 0
        let growth = try footprintGrowth(of: round, repeats: streamSize / round.count + 1, piece: 16 * 1024) {
            chunks += try parser.push($0).count
        }
        print("FOOTPRINT avcc stream parser: grew \(growth / megabyte) MB over \(streamSize / megabyte) MB")
        #expect(chunks >= 50 * (streamSize / round.count))
        if footprintChecks { #expect(growth < allowedGrowth) }
        #expect(parser.pendingCount < 64 * 1024)
        #expect(parser.bufferStart < 64 * 1024)
    }

    @Test func avccParserHandlesEverySplit() throws {
        let stream = avccChunk(tag: 4, [1, 2, 3]) + avccChunk(tag: 1, [UInt8](repeating: 5, count: 30)) + avccChunk(tag: 3, [9])
        for cut in 0...stream.count {
            var parser = AVCCStreamParser()
            let chunks = try parser.push(stream.prefix(cut)) + parser.push(stream.dropFirst(cut))
            #expect(chunks.map(\.tag) == [4, 1, 3], "split at \(cut)")
            #expect(chunks[0].payload == Data([1, 2, 3]))
            #expect(chunks[2].payload == Data([9]))
            #expect(parser.pendingCount == 0)
        }
    }

    // MARK: what the parsers hand out, and the helper

    @Test func dropFrontMovesTheBytesToAStorageOfTheirOwn() {
        var data = Data([1, 2, 3, 4, 5, 6])
        data.dropFront(2)
        #expect(data == Data([3, 4, 5, 6]))
        #expect(data.startIndex == 0)   // `removeFirst` leaves a slice that starts at 2 and keeps the first two bytes' storage
        data.dropFront(0)
        #expect(data == Data([3, 4, 5, 6]))
        data.dropFront(4)
        #expect(data.isEmpty)
    }

    @Test func scrcpyPayloadsAreCopiesNotSlicesOfTheBuffer() throws {
        // a payload that stayed a slice of the parser's buffer would keep everything that arrived with it alive for as long
        // as the picture it became is shown
        var parser = ScrcpyStreamParser()
        let packets = try parser.push(scrcpyHandshake() + scrcpyPacket([1, 2, 3]) + scrcpyPacket([4, 5]) + scrcpyPacket([6]))
        #expect(packets == [Data([1, 2, 3]), Data([4, 5]), Data([6])])
        #expect(packets.allSatisfy { $0.startIndex == 0 })
    }

    @Test func avccPayloadsAreCopiesNotSlicesOfTheBuffer() throws {
        var parser = AVCCStreamParser()
        let chunks = try parser.push(avccChunk(tag: 4, [1, 2, 3]) + avccChunk(tag: 3, [4, 5]) + avccChunk(tag: 3, [6]))
        #expect(chunks.map(\.payload) == [Data([1, 2, 3]), Data([4, 5]), Data([6])])
        #expect(chunks.allSatisfy { $0.payload.startIndex == 0 })
    }

    // MARK: ByteReader (the proxy's connections)

    private final class Pieces: ByteChannel, @unchecked Sendable {
        private let lock = NSLock()
        private var data: Data
        private let piece: Int
        init(_ data: Data, piece: Int) { self.data = data; self.piece = piece }
        func read(max: Int) throws -> Data {
            lock.withLock {
                let count = min(max, piece, data.count)
                defer { data = data.dropFirst(count).withUnsafeBytes { Data($0) } }
                return data.prefix(count)
            }
        }
        func write(_ data: Data) throws {}
        func close() {}
        var isUsable: Bool { true }
    }

    @Test func byteReaderReadsHeadersAndBodiesAcrossEveryBoundary() throws {
        let body = Data((0..<300).map { UInt8($0 & 0xff) })
        let stream = Data("GET / HTTP/1.1\r\nHost: x\r\n\r\n".utf8) + body + Data("second\r\n".utf8)
        for piece in [1, 2, 3, 7, 16, 100, 1000] {
            let reader = ByteReader(Pieces(stream, piece: piece))
            #expect(try reader.read(through: HTTPProtocol.crlfcrlf) == Data("GET / HTTP/1.1\r\nHost: x\r\n\r\n".utf8))
            #expect(try reader.read(exactly: 300) == body, "piece \(piece)")
            #expect(try reader.readLine() == Data("second\r\n".utf8))
            #expect(try reader.readLine() == nil)
            #expect(reader.buffered == 0)
        }
    }

    @Test func byteReaderKeepsNoMemoryOfWhatWentThrough() throws {
        // a message head arrives with the start of its body, the body is read out of the buffer, and again, for 320 MB
        let head = Data("POST / HTTP/1.1\r\nContent-Length: 200000\r\n\r\n".utf8)
        let body = Data(repeating: 0x42, count: 200_000)
        var round = Data()
        for _ in 0..<20 { round += head + body }
        var total = 0
        var baseline = 0
        var samples: [Int] = []
        var rounds = 0
        while rounds < streamSize / round.count + 1 {
            let channel = Pieces(round, piece: 16 * 1024)
            let reader = ByteReader(channel)
            if rounds == 1 { baseline = footprint() }
            for _ in 0..<20 {
                #expect(try reader.read(through: HTTPProtocol.crlfcrlf) == head)
                var remaining = body.count
                while remaining > 0 {
                    let chunk = try reader.readSome(max: min(remaining, 64 * 1024))
                    remaining -= chunk.count
                    total += chunk.count
                }
            }
            if rounds >= 1 { samples.append(footprint() - baseline) }
            rounds += 1
        }
        #expect(total == body.count * 20 * rounds)
        let growth = steadiestGrowth(samples)
        print("FOOTPRINT proxy byte reader: grew \(growth / megabyte) MB over \(rounds * round.count / megabyte) MB")
        if footprintChecks { #expect(growth < allowedGrowth) }
    }
}
