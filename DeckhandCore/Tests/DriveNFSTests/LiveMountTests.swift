import DriveKit
import Foundation
import Testing
@testable import DriveNFS

// These tests mount the server on this Mac with the real `mount_nfs`, so the kernel's NFS client talks to it. Everything else in this
// target talks to the server with `NFSTestClient`, which is safe. This one is not entirely, and it is off unless you ask twice:
//
//     DECKHAND_LIVE_MOUNT=1 DECKHAND_LIVE_MOUNT_ACK_PANIC_RISK=1 swift test --filter LiveMountTests
//
// Why twice: an earlier version of this file stopped the server while `dd` was still writing to the mount, to see what the client
// does with a dead server, and the kernel panicked (the Mac restarted). The in-kernel NFS client cannot be trusted to survive its
// server going away while it has work in flight. So the rule for a mounted server is: never stop it, never kill it and never let the
// process end before the volume is unmounted. Only a mount with nothing happening on it can be left safely.
//
// So this suite has one scenario, and it keeps to the clean path in this order: mount, `ls`, `cat` and `cmp` of a few small files,
// `cp` of a few small files in, `cmp` of what was copied, flush, unmount, and only then stop the server. No large writes, nothing in
// the background, no forced unmount while a process holds the volume, no server that stops first. If the unmount does not work, the
// server is left running (see `LiveMount.with`) and the folder to unmount by hand is printed.

private let liveMountEnabled = ProcessInfo.processInfo.environment["DECKHAND_LIVE_MOUNT"] == "1"
    && ProcessInfo.processInfo.environment["DECKHAND_LIVE_MOUNT_ACK_PANIC_RISK"] == "1"

private func sh(_ command: String, timeout: Double = 60) async -> (status: Int32, output: String) {
    await NFSMount.run("/bin/sh", ["-c", command], timeout: timeout)
}

private func quoted(_ path: String) -> String {
    "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

/// A server on a fake device, mounted on a folder of its own.
private struct LiveMount {
    let device: FakeDevice
    let server: NFSServer
    let base: URL
    let mountPoint: URL

    var mnt: String { quoted(mountPoint.path) }

    static func with(
        name: String = "Test Phone", seed: (FakeDevice) async -> Void = { _ in }, _ body: (LiveMount) async throws -> Void
    ) async throws {
        let base = URL(fileURLWithPath: "/private/tmp/dh-live-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let mountPoint = base.appendingPathComponent(name)
        let device = FakeDevice()
        await seed(device)
        var options = Harness.defaults
        options.idleFlushDelay = .milliseconds(500)
        let export = NFSExport(fileSystem: device, rootPath: "/", options: options)
        let server = NFSServer(export: export)
        let port = try await server.start()
        let live = LiveMount(device: device, server: server, base: base, mountPoint: mountPoint)
        var failure: Error?
        var mounted = false
        do {
            try NFSMount.prepareMountPoint(mountPoint)
            var mountOptions = NFSMount.Options()
            mountOptions.browsable = false  // Finder and Spotlight have no reason to look at a test volume
            try await NFSMount.mount(port: port, at: mountPoint, options: mountOptions)
            mounted = true
            try await body(live)
        } catch {
            failure = error
        }
        // Whatever happened, the order is: upload what is pending, unmount, and only a volume that is gone lets the server stop.
        try? await server.flushAll()
        var gone = !mounted && !NFSMount.isMounted(mountPoint.path)
        var attempts = 0
        while !gone, attempts < 24 {
            gone = await NFSMount.unmount(at: mountPoint.path)
            attempts += 1
            if !gone { try? await Task.sleep(for: .seconds(5)) }
        }
        guard gone else {
            // Stopping the server under a mount is what crashed the Mac: leave it listening, and say how to finish by hand.
            Issue.record("the volume could not be unmounted, so the server was left running: run `umount -f \(mountPoint.path)`")
            if let failure { throw failure }
            return
        }
        await server.stop()
        try? FileManager.default.removeItem(at: base)
        if let failure { throw failure }
    }
}

@Suite(.serialized, .enabled(if: liveMountEnabled))
struct LiveMountTests {
    @Test(.timeLimit(.minutes(5)))
    func listCopyCompareAndUnmountACleanVolume() async throws {
        let readme = Data("hello from the phone\n".utf8)
        let small = pattern(40_000, seed: 3)
        try await LiveMount.with(seed: { device in
            await device.put("/seed/hello.txt", readme)
            await device.put("/seed/small.bin", small)
            await device.put("/seed/.DS_Store", text: "device junk")
        }) { (live) async throws in
            let mnt = live.mnt
            let me = String(getuid())

            // ls: the volume is there, owned by the user, and the junk of macOS is hidden
            let listing = await sh("/bin/ls -la \(mnt) \(mnt)/seed")
            #expect(listing.status == 0, "\(listing.output)")
            for name in ["seed", "hello.txt", "small.bin"] { #expect(listing.output.contains(name), "\(name)") }
            #expect(!listing.output.contains(".DS_Store"))
            #expect((await sh("stat -f %u \(mnt)/seed/hello.txt")).output.trimmingCharacters(in: .whitespacesAndNewlines) == me)
            #expect((await sh("stat -f %z \(mnt)/seed/small.bin")).output.trimmingCharacters(in: .whitespacesAndNewlines) == "40000")

            // cat and cmp: what the volume shows is what the device holds
            #expect((await sh("cat \(mnt)/seed/hello.txt")).output == "hello from the phone\n")
            let expected = live.base.appendingPathComponent("expected.bin")
            try small.write(to: expected)
            #expect((await sh("cmp \(quoted(expected.path)) \(mnt)/seed/small.bin")).status == 0)

            // cp a few small files in, cmp them back from the volume, and from the device once uploaded
            let source = live.base.appendingPathComponent("src")
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            let files: [(String, Data)] = [
                ("a.txt", Data("alpha".utf8)), ("empty.bin", Data()), ("héllo wörld.txt", Data("accents".utf8)),
                ("block.bin", pattern(60_000, seed: 5)),
            ]
            for (name, data) in files { try data.write(to: source.appendingPathComponent(name)) }
            #expect((await sh("mkdir \(mnt)/in")).status == 0)
            for (name, _) in files {
                let copy = await sh("cp \(quoted(source.appendingPathComponent(name).path)) \(mnt)/in/")
                #expect(copy.status == 0, "\(name): \(copy.output)")
            }
            for (name, _) in files {
                let compare = await sh("cmp \(quoted(source.appendingPathComponent(name).path)) \(mnt)/in/\(quoted(name))")
                #expect(compare.status == 0, "\(name): \(compare.output)")
            }
            try await live.server.flushAll()
            for (name, data) in files { #expect(await live.device.data("/in/\(name)") == data, "\(name)") }
            #expect(await live.device.data("/seed/.DS_Store") == Data("device junk".utf8))  // untouched
        }
    }
}
