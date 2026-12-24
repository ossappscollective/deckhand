import Darwin
import DriveKit
import Foundation
import Synchronization
import Testing
@testable import DriveNFS

// Where the server listens. Production code never passes `testOnlyBindAddress` or `testOnlyBindPort` (the Linux validation harness
// does), so by default the server must stay on the loopback address.

private final class LogLines: Sendable {
    private let lines = Mutex<[String]>([])
    func add(_ line: String) { lines.withLock { $0.append(line) } }
    var all: [String] { lines.withLock { $0 } }
}

/// The first IPv4 address of an interface that is up and is not the loopback one, if the machine has any.
private func nonLoopbackAddress() -> in_addr? {
    var list: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&list) == 0, let first = list else { return nil }
    defer { freeifaddrs(list) }
    var cursor: UnsafeMutablePointer<ifaddrs>? = first
    while let entry = cursor {
        let flags = Int32(entry.pointee.ifa_flags)
        if let address = entry.pointee.ifa_addr, address.pointee.sa_family == sa_family_t(AF_INET), flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0 {
            let value = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            if value.s_addr != 0 { return value }
        }
        cursor = entry.pointee.ifa_next
    }
    return nil
}

private func canConnect(to address: in_addr, port: UInt16) -> Bool {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return false }
    defer { Darwin.close(fd) }
    var target = sockaddr_in()
    target.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    target.sin_family = sa_family_t(AF_INET)
    target.sin_port = port.bigEndian
    target.sin_addr = address
    return withUnsafePointer(to: &target) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 }
    }
}

@Test func theServerListensOnTheLoopbackAddressOnly() async throws {
    let log = LogLines()
    let server = NFSServer(export: NFSExport(fileSystem: FakeDevice(), rootPath: "/", options: Harness.defaults), log: { log.add($0) })
    let port = try await server.start()
    #expect(log.all.contains("NFS server listening on 127.0.0.1:\(port)"))
    #expect(canConnect(to: in_addr(s_addr: UInt32(INADDR_LOOPBACK).bigEndian), port: port))
    if let other = nonLoopbackAddress() {
        #expect(!canConnect(to: other, port: port))
    }
    await server.stop()
}

@Test func aTestOnlyAddressMustBeTheAddressOfOneInterface() async throws {
    for address in ["0.0.0.0", "", "localhost", "256.1.1.1", "::1"] {
        let server = NFSServer(export: NFSExport(fileSystem: FakeDevice(), rootPath: "/", options: Harness.defaults), testOnlyBindAddress: address)
        await #expect(throws: NFSServerError.self) { _ = try await server.start() }
    }
}

@Test func aServerStartsAgainOnThePortOfAStoppedOneAndTheOldHandlesAreStale() async throws {
    let device = FakeDevice()
    await device.put("/f.txt", text: "hello")
    let first = NFSServer(export: NFSExport(fileSystem: device, rootPath: "/", options: Harness.defaults))
    let port = try await first.start()
    let client = try NFSTestClient(port: port)
    let oldRoot = try await client.mount().handle
    let oldFile = try await client.resolve(oldRoot, "f.txt")
    client.close()
    await first.stop()

    // what a restarted Deckhand does for a client that kept its mount: the same address and port, a new export
    let second = NFSServer(export: NFSExport(fileSystem: device, rootPath: "/", options: Harness.defaults), testOnlyBindAddress: "127.0.0.1", testOnlyBindPort: port)
    #expect(try await second.start() == port)
    let again = try NFSTestClient(port: port)
    #expect(try await again.getattr(oldRoot).0 == .stale)
    #expect(try await again.getattr(oldFile).0 == .stale)
    #expect(try await again.read(oldFile, offset: 0, count: 5).status == .stale)
    // a new mount works as usual
    let root = try await again.mount().handle
    #expect(try await again.getattr(root).0 == .ok)
    #expect(try await again.read(try await again.resolve(root, "f.txt"), offset: 0, count: 5).data == Data("hello".utf8))
    again.close()
    await second.stop()
}
