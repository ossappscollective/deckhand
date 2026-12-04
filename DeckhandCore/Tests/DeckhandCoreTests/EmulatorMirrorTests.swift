import CoreMedia
import CoreVideo
import Darwin
import Foundation
import Testing
@testable import DeckhandCore

// MARK: Discovery

private func makeDiscoveryDirectory(_ files: [String: String]) throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appending(path: "deckhand-avd-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    for (name, text) in files { try text.write(to: directory.appending(path: name), atomically: true, encoding: .utf8) }
    return directory
}

private func discovery(serial: Int, grpc: Int?, token: String? = nil) -> String {
    var text = "avd.id=Medium_Phone\nport.serial=\(serial)\nport.adb=\(serial + 1)\ncmdline=\"emulator\" \"-avd\" \"x\"\n"
    if let grpc { text += "grpc.port=\(grpc)\n" }
    if let token { text += "grpc.token=\(token)\n" }
    return text
}

@Test func endpointIsFoundBySerial() throws {
    let directory = try makeDiscoveryDirectory([
        "pid_100.ini": discovery(serial: 5554, grpc: 8554, token: "abc="),
        "pid_200.ini": discovery(serial: 5556, grpc: 8556),
        "notes.txt": "port.serial=5554\ngrpc.port=1",
    ])
    #expect(EmulatorEndpoint.locate(serial: "emulator-5554", directories: [directory], isRunning: { _ in true })
            == EmulatorEndpoint(port: 8554, token: "abc="))
    #expect(EmulatorEndpoint.locate(serial: "emulator-5556", directories: [directory], isRunning: { _ in true })
            == EmulatorEndpoint(port: 8556, token: nil))
    #expect(EmulatorEndpoint.locate(serial: "emulator-5558", directories: [directory], isRunning: { _ in true }) == nil)
}

@Test func endpointIgnoresDeadEmulatorsAndPhysicalDevices() throws {
    let directory = try makeDiscoveryDirectory(["pid_100.ini": discovery(serial: 5554, grpc: 8554)])
    #expect(EmulatorEndpoint.locate(serial: "emulator-5554", directories: [directory], isRunning: { _ in false }) == nil)
    #expect(EmulatorEndpoint.locate(serial: "R58M123ABC", directories: [directory], isRunning: { _ in true }) == nil)
}

@Test func endpointNeedsAGrpcPort() throws {
    let directory = try makeDiscoveryDirectory(["pid_100.ini": discovery(serial: 5554, grpc: nil)])
    #expect(EmulatorEndpoint.locate(serial: "emulator-5554", directories: [directory], isRunning: { _ in true }) == nil)
}

@Test func newestDiscoveryFileWinsWhenAnEmulatorRestarted() throws {
    let directory = try makeDiscoveryDirectory(["pid_100.ini": discovery(serial: 5554, grpc: 8554),
                                                "pid_300_info.ini": discovery(serial: 5554, grpc: 8999)])
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -60)],
                                          ofItemAtPath: directory.appending(path: "pid_100.ini").path)
    #expect(EmulatorEndpoint.locate(serial: "emulator-5554", directories: [directory], isRunning: { _ in true })?.port == 8999)
}

// MARK: Protobuf and gRPC framing

@Test func imageFormatRequestLayout() {
    #expect(EmulatorProtobuf.imageFormat(.rgba8888, width: 1600, height: 1600) == [0x08, 0x01, 0x18, 0xC0, 0x0C, 0x20, 0xC0, 0x0C])
    #expect(EmulatorProtobuf.imageFormat(.rgb888, width: 0, height: 0) == [0x08, 0x02, 0x18, 0x00, 0x20, 0x00])
}

/// An `Image` as the emulator sends it: format (with a rotation message in it), pixels, a sequence number.
private func imageMessage(width: Int, height: Int, pixels: [UInt8], encoding: UInt64 = 1) -> [UInt8] {
    var format: [UInt8] = []
    EmulatorProtobuf.appendVarint(field: 1, encoding, to: &format)
    format += [0x12, 0x02, 0x08, 0x01]   // rotation { rotation: 1 }
    EmulatorProtobuf.appendVarint(field: 3, UInt64(width), to: &format)
    EmulatorProtobuf.appendVarint(field: 4, UInt64(height), to: &format)
    var message: [UInt8] = [0x0A]
    EmulatorProtobuf.appendVarint(UInt64(format.count), to: &message)
    message += format
    message.append(0x22)
    EmulatorProtobuf.appendVarint(UInt64(pixels.count), to: &message)
    message += pixels
    EmulatorProtobuf.appendVarint(field: 5, 7, to: &message)
    return message
}

@Test func imageMessageIsParsedInPlace() {
    let pixels = [UInt8](repeating: 9, count: 300)
    let message = imageMessage(width: 10, height: 30, pixels: pixels)
    let image = message.withUnsafeBytes { EmulatorProtobuf.parseImage($0) }
    #expect(image?.width == 10)
    #expect(image?.height == 30)
    #expect(image?.encoding == 1)
    #expect(image.map { Array(message[$0.pixels]) } == pixels)
}

@Test func truncatedImageMessageIsRejected() {
    let message = imageMessage(width: 2, height: 2, pixels: [UInt8](repeating: 1, count: 16))
    #expect(message.dropLast(10).withUnsafeBytes { EmulatorProtobuf.parseImage($0) } == nil)
}

private func grpcMessage(_ payload: [UInt8], flag: UInt8 = 0) -> [UInt8] {
    [flag] + (0..<4).map { UInt8((payload.count >> (8 * (3 - $0))) & 0xff) } + payload
}

@Test func assemblerJoinsMessagesAcrossArbitraryChunks() throws {
    let first = [UInt8](0..<200), second: [UInt8] = [5, 6, 7]
    let stream = grpcMessage(first) + grpcMessage(second) + grpcMessage([])
    var assembler = GrpcMessageAssembler()
    var messages: [[UInt8]] = []
    for size in [1, 7, 64] {
        assembler = GrpcMessageAssembler()
        messages = []
        var index = 0
        while index < stream.count {
            let chunk = Array(stream[index..<min(index + size, stream.count)])
            try chunk.withUnsafeBytes { try assembler.push($0) { messages.append([UInt8]($0)); return true } }
            index += size
        }
        #expect(messages == [first, second, []])
    }
}

@Test func assemblerRefusesCompressedAndAbsurdMessages() {
    var compressed = GrpcMessageAssembler()
    #expect(throws: GrpcMessageAssembler.AssemblyError.compressed) {
        try grpcMessage([1], flag: 1).withUnsafeBytes { try compressed.push($0) { _ in true } }
    }
    var huge = GrpcMessageAssembler()
    #expect(throws: GrpcMessageAssembler.AssemblyError.oversized(0x7fff_ffff)) {
        try [UInt8]([0, 0x7f, 0xff, 0xff, 0xff]).withUnsafeBytes { try huge.push($0) { _ in true } }
    }
}

// MARK: The call, against a server that speaks HTTP/2 like the emulator's

/// Accepts one connection, reads the client's request, and answers with `respond`.
private final class FakeEmulatorServer: @unchecked Sendable {
    let port: UInt16
    private let listener: Int32
    private(set) var request = Data()
    private let lock = NSLock()

    init(respond: @escaping @Sendable (Int32) -> Void) throws {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr = in_addr(s_addr: UInt32(0x7f000001).bigEndian)
        _ = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        listen(descriptor, 1)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) }
        }
        port = UInt16(bigEndian: address.sin_port)
        listener = descriptor
        Thread.detachNewThread { [self] in
            let client = accept(descriptor, nil, nil)
            guard client >= 0 else { return }
            // the request is complete once the DATA frame with END_STREAM arrives: read until the preface, the
            // settings, the window update, the headers and the message are in
            var buffer = [UInt8](repeating: 0, count: 65_536)
            var received = Data()
            while !Self.endsStream(received) {
                let count = read(client, &buffer, buffer.count)
                if count <= 0 { break }
                received.append(contentsOf: buffer.prefix(count))
            }
            lock.withLock { request = received }
            respond(client)
            // closing with the client's acknowledgements still unread would reset the connection and could wipe the
            // answer before the client reads it: finish the sending side, then wait for the client to hang up
            shutdown(client, SHUT_WR)
            var timeout = timeval(tv_sec: 2, tv_usec: 0)
            setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            while read(client, &buffer, buffer.count) > 0 {}
            close(client)
        }
    }

    deinit { close(listener) }

    /// Whether `bytes` hold the preface and every frame up to a DATA frame that ends the stream.
    static func endsStream(_ bytes: Data) -> Bool {
        let bytes = [UInt8](bytes)
        var cursor = 24
        guard bytes.count >= cursor else { return false }
        while bytes.count >= cursor + 9 {
            let length = Int(bytes[cursor]) << 16 | Int(bytes[cursor + 1]) << 8 | Int(bytes[cursor + 2])
            guard bytes.count >= cursor + 9 + length else { return false }
            if bytes[cursor + 3] == 0, bytes[cursor + 4] & 1 != 0 { return true }
            cursor += 9 + length
        }
        return false
    }

    static func send(_ client: Int32, _ data: Data) {
        data.withUnsafeBytes { raw in
            var sent = 0
            while sent < raw.count {
                let count = write(client, raw.baseAddress! + sent, raw.count - sent)
                if count <= 0 { return }
                sent += count
            }
        }
    }
}

@Test func callDeliversTheMessagesOfAStreamingAnswer() throws {
    let first = [UInt8](repeating: 0xAB, count: 50_000), second: [UInt8] = [1, 2, 3]
    let body = grpcMessage(first) + grpcMessage(second)
    let server = try FakeEmulatorServer { client in
        FakeEmulatorServer.send(client, GrpcCall.frame(type: 4, flags: 0, stream: 0, payload: []))   // settings
        FakeEmulatorServer.send(client, GrpcCall.frame(type: 1, flags: 0x04, stream: 1, payload: [0x88]))   // :status 200
        // the first message is split over two DATA frames, the second comes with the last one
        FakeEmulatorServer.send(client, GrpcCall.frame(type: 0, flags: 0, stream: 1, payload: Array(body[0..<20_000])))
        FakeEmulatorServer.send(client, GrpcCall.frame(type: 0, flags: 0, stream: 1, payload: Array(body[20_000...])))
        FakeEmulatorServer.send(client, GrpcCall.frame(type: 1, flags: 0x05, stream: 1, payload: [0x00]))   // trailers
    }
    var messages: [[UInt8]] = []
    try GrpcCall(endpoint: EmulatorEndpoint(port: server.port, token: "secret"))
        .run(method: "streamScreenshot", request: [1, 2, 3]) { messages.append([UInt8]($0)); return true }
    #expect(messages == [first, second])

    // what the emulator received: the preface, and a request that names the method and carries the token
    let request = server.request
    #expect(request.starts(with: Data("PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n".utf8)))
    let text = String(decoding: request, as: UTF8.self)
    #expect(text.contains("/android.emulation.control.EmulatorController/streamScreenshot"))
    #expect(text.contains("Bearer secret"))
    #expect(text.contains("application/grpc"))
    #expect([UInt8](request).suffix(8) == [0, 0, 0, 0, 3, 1, 2, 3])
}

@Test func callFailsWhenTheServerHangsUpWithoutAnswering() throws {
    let server = try FakeEmulatorServer { _ in }
    #expect(throws: GrpcCall.CallError.self) {
        try GrpcCall(endpoint: EmulatorEndpoint(port: server.port, token: nil))
            .run(method: "getScreenshot", request: []) { _ in true }
    }
}

@Test func callToAPortWithNoServerFails() {
    let port = TCPConnection.freePort() ?? 1
    #expect(throws: GrpcCall.CallError.cannotConnect) {
        try GrpcCall(endpoint: EmulatorEndpoint(port: port, token: nil)).run(method: "x", request: []) { _ in true }
    }
}

// MARK: Pixels

@Test func converterSwapsRedAndBlueForTheDisplay() throws {
    let rgba: [UInt8] = [255, 0, 0, 255,   0, 255, 0, 255,   0, 0, 255, 255,   10, 20, 30, 255]   // red, green, blue, other
    let converter = RGBAFrameConverter()
    let frame = try #require(rgba.withUnsafeBytes { converter.frame(width: 2, height: 2, rgba: $0) })
    #expect(frame.width == 2 && frame.height == 2)
    let buffer = try #require(CMSampleBufferGetImageBuffer(frame.sampleBuffer))
    #expect(CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA)
    CVPixelBufferLockBaseAddress(buffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
    let base = try #require(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
    let stride = CVPixelBufferGetBytesPerRow(buffer)
    #expect(Array(UnsafeBufferPointer(start: base, count: 8)) == [0, 0, 255, 255,   0, 255, 0, 255])
    #expect(Array(UnsafeBufferPointer(start: base + stride, count: 8)) == [255, 0, 0, 255,   30, 20, 10, 255])
}

@Test func converterRejectsAPictureOfTheWrongSize() {
    let converter = RGBAFrameConverter()
    #expect([UInt8](repeating: 0, count: 15).withUnsafeBytes { converter.frame(width: 2, height: 2, rgba: $0) } == nil)
    #expect([UInt8]().withUnsafeBytes { converter.frame(width: 0, height: 0, rgba: $0) } == nil)
}

@Test func converterFollowsTheScreenWhenItTurns() throws {
    let converter = RGBAFrameConverter()
    let portrait = try #require([UInt8](repeating: 0, count: 2 * 4 * 4).withUnsafeBytes { converter.frame(width: 2, height: 4, rgba: $0) })
    let landscape = try #require([UInt8](repeating: 0, count: 4 * 2 * 4).withUnsafeBytes { converter.frame(width: 4, height: 2, rgba: $0) })
    #expect((portrait.width, portrait.height) == (2, 4))
    #expect((landscape.width, landscape.height) == (4, 2))
}
