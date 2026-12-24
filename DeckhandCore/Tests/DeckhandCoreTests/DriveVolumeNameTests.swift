import DriveNFS
import Foundation
import Testing
@testable import DeckhandCore

private let token = "0123456789abcdef0123456789abcdef"

/// Finder shows a network volume under the last component of the path it was mounted from, so the server is given the device's name
/// (the mount folder keeps a name of its own), and the mounts of the drives are told from the user's by their source.
@Suite(.timeLimit(.minutes(2)))
struct DriveVolumeNameTests {
    @Test func theServerIsGivenTheNameOfTheDeviceAndTheFolderKeepsItsOwn() async {
        let rig = DriveRig()
        let device = DriveDevice(serial: "emulator-5554", name: "Pixel/8: it's \"mine\"")
        let status = await rig.service.mount(device)
        #expect(rig.backend.displayNames == ["Pixel/8: it's \"mine\""])
        #expect(status.mountPoint?.path == "/Volumes/Pixel-8- it's \"mine\"")
        #expect(status.drive.isMounted)
        await rig.service.unmount(serial: device.serial)
    }

    @Test func eachDeviceGivesItsOwnNameEvenWhenTwoAreCalledTheSame() async {
        let rig = DriveRig()
        async let first = rig.service.mount(DriveDevice(serial: "a", name: "Pixel 8"))
        async let second = rig.service.mount(DriveDevice(serial: "b", name: "Pixel 8"))
        _ = await (first, second)
        #expect(rig.backend.displayNames == ["Pixel 8", "Pixel 8"])
        #expect(Set(rig.runner.mountedPoints) == ["/Volumes/Pixel 8", "/Volumes/Pixel 8 2"])
        await rig.service.unmount(serial: "a")
        await rig.service.unmount(serial: "b")
    }

    @Test func aMountMadeWithoutTheServiceGivesTheNameToo() async {
        let rig = DriveRig()
        let mount = rig.makeMount(DriveDevice(serial: "s", name: "Pixel 8 \u{1F4F1}"), mountPoint: "/Volumes/Pixel 8")
        _ = await mount.start()
        #expect(rig.backend.displayNames == ["Pixel 8 \u{1F4F1}"])
        _ = await mount.stop()
    }

    @Test func onlyTheNFSVolumesOfADriveServerAreOurs() {
        for name in ["Pixel 8", "Pixel port=1", "it's \"mine\"", "Pixel \u{1F4F1}", "Caf\u{e9}", "-o rw", "a:b", "x y,port=2 z"] {
            #expect(NFSMount.isOurVolume(fileSystemType: "nfs", source: "127.0.0.1:/\(token)/\(name)"), "\(name)")
        }
        #expect(NFSMount.isOurVolume(fileSystemType: "nfs", source: "127.0.0.1:/\(token)"))
        #expect(NFSMount.isOurVolume(fileSystemType: "nfs", source: "127.0.0.1:/"))
        // the user's own, or somebody else's
        for source in [
            "127.0.0.1:/Users/me/Projects", "127.0.0.1:/Pixel 8", "127.0.0.1:/\(token)/a/b", "127.0.0.1:/\(token.uppercased())/Pixel 8",
            "127.0.0.1:/\(token.dropLast())/Pixel 8", "127.0.0.1:/\(token)0/Pixel 8", "10.0.0.5:/\(token)/Pixel 8", "localhost:/\(token)/Pixel 8",
            "OrbStack:/OrbStack", "", "/dev/disk3s1", "map auto_home",
        ] {
            #expect(!NFSMount.isOurVolume(fileSystemType: "nfs", source: source), "\(source)")
        }
        // not an NFS volume at all
        #expect(!NFSMount.isOurVolume(fileSystemType: "apfs", source: "127.0.0.1:/\(token)/Pixel 8"))
        #expect(!NFSMount.isOurVolume(fileSystemType: "smbfs", source: "127.0.0.1:/\(token)"))
        #expect(!NFSMount.isOurVolume(fileSystemType: "", source: "127.0.0.1:/"))
    }

    @Test func theSystemSaysNoToFoldersThatAreNotDriveVolumes() async throws {
        let runner = SystemDriveMountRunner()
        let base = NSTemporaryDirectory() + "dh-drive-vn-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: base) }
        #expect(await runner.isLoopbackMountPoint(base) == false)
        #expect(await runner.isLoopbackMountPoint("/") == false)
        #expect(await runner.isLoopbackMountPoint(base + "/missing") == false)
        // the mount table is read, not changed
        for volume in await runner.loopbackMounts() { #expect(volume.mountPoint.hasPrefix("/")) }
    }
}
