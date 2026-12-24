import DriveKit
import Foundation
import Synchronization
import Testing
@testable import DeckhandCore

private func folder(_ path: String) -> URL { URL(fileURLWithPath: path, isDirectory: true) }

private func inOrder(_ log: [String], _ prefixes: [String]) -> Bool {
    var position = 0
    for prefix in prefixes {
        guard let found = log[position...].firstIndex(where: { $0.hasPrefix(prefix) }) else { return false }
        position = found + 1
    }
    return true
}

private func index(_ log: [String], _ prefix: String) -> Int? { log.firstIndex { $0.hasPrefix(prefix) } }

private let pixel = DriveDevice(serial: "emulator-5554", name: "Pixel 8")
private let other = DriveDevice(serial: "emulator-5556", name: "Pixel 8")

@Suite(.timeLimit(.minutes(2)))
struct DriveMountServiceTests {
    @Test func aDeviceBecomesADriveInTheBaseFolder() async {
        let rig = DriveRig()
        let status = await rig.service.mount(pixel)
        #expect(status.drive == .mounted(folder("/Volumes/Pixel 8")))
        #expect(status.mountPoint == folder("/Volumes/Pixel 8"))
        #expect(status.driveNotice == nil)
        #expect(await rig.service.status(of: pixel.serial) == status)
        #expect((await rig.service.unmount(serial: pixel.serial)).drive == .off)
        #expect(await rig.service.status(of: pixel.serial).mountPoint == nil)
    }

    @Test func twoDevicesWithTheSameNameGetTwoMountPoints() async {
        let rig = DriveRig()
        async let first = rig.service.mount(pixel)
        async let second = rig.service.mount(other)
        let (one, two) = await (first, second)
        let points = Set([one.mountPoint?.path, two.mountPoint?.path].compactMap { $0 })
        #expect(points == ["/Volumes/Pixel 8", "/Volumes/Pixel 8 2"])
        #expect(one.drive.isMounted && two.drive.isMounted)
        #expect(Set(rig.runner.mountedPoints) == points)
        #expect(Set(rig.backend.servers.map(\.port)).count == 2)
        #expect(rig.store.saved.count == 2)
        #expect(rig.watchdog.lastWatched == ["/Volumes/Pixel 8", "/Volumes/Pixel 8 2"])

        // one goes, the other stays
        await rig.service.unmount(serial: pixel.serial)
        #expect(rig.runner.mountedPoints.count == 1)
        #expect(rig.watchdog.lastWatched.count == 1)
        #expect(rig.backend.servers.filter { !$0.isStopped }.count == 1)
    }

    @Test func aMountPointThatIsFreeAgainIsUsedAgain() async {
        let rig = DriveRig()
        await rig.service.mount(pixel)
        await rig.service.unmount(serial: pixel.serial)
        let status = await rig.service.mount(other)
        #expect(status.mountPoint == folder("/Volumes/Pixel 8"))
    }

    @Test func mountingADriveThatIsMountedChangesNothing() async {
        let rig = DriveRig()
        async let first = rig.service.mount(pixel)
        async let second = rig.service.mount(pixel)
        let statuses = await [first, second]
        #expect(statuses[0] == statuses[1])
        #expect(rig.log.count { $0.hasPrefix("mount_nfs") } == 1)
        #expect(await rig.service.mount(pixel).drive.isMounted)
        #expect(rig.log.count { $0.hasPrefix("mount_nfs") } == 1)
    }

    @Test func aFolderThatHasThingsInItIsSkipped() async {
        let rig = DriveRig()
        rig.folders.set("/Volumes/Pixel 8", .occupied)
        rig.runner.addExternal("/Volumes/Pixel 8 2")   // somebody else's NFS mount (OrbStack, a NAS)
        let status = await rig.service.mount(pixel)
        #expect(status.mountPoint == folder("/Volumes/Pixel 8 3"))
        #expect(rig.runner.mountedPoints == ["/Volumes/Pixel 8 3"])
    }

    @Test func theFallbackFolderIsUsedWhenTheBaseCannotBeMadeIn() async {
        let rig = DriveRig()
        rig.folders.setCreatable([DriveSettings.fallbackBaseFolder])
        let status = await rig.service.mount(pixel)
        #expect(status.mountPoint?.path == DriveSettings.fallbackBaseFolder + "/Pixel 8")
        #expect(status.drive.isMounted)
    }

    @Test func nothingIsMountedWhenNoFolderCanBeMadeIn() async {
        let rig = DriveRig()
        rig.folders.setCreatable([])
        let status = await rig.service.mount(pixel)
        guard case .failed(let reason) = status.drive else { Issue.record("did not fail"); return }
        #expect(reason.contains("cannot be mounted"))
        #expect(status.driveNotice == reason)
        #expect(rig.log.entries.isEmpty)
    }

    @Test func aBaseFolderInTmpIsNeverUsed() async {
        let rig = DriveRig(settings: DriveSettings(baseFolder: "/private/tmp/drives"))
        rig.folders.setCreatable(["/private/tmp/drives", "/tmp/drives", DriveSettings.fallbackBaseFolder])
        let status = await rig.service.mount(pixel)
        #expect(status.mountPoint?.path == DriveSettings.fallbackBaseFolder + "/Pixel 8")
    }

    @Test func aFailedStartIsShownWithItsReason() async {
        let rig = DriveRig()
        rig.runner.mode = .fail("Operation not permitted")
        let status = await rig.service.mount(pixel)
        #expect(status.drive == .failed("Operation not permitted"))
        #expect(status.driveNotice == "Operation not permitted")
        #expect(status.mountPoint == nil)
        // and it can be tried again
        rig.runner.mode = .ok
        #expect(await rig.service.mount(pixel).drive.isMounted)
    }

    @Test func aVolumeInUseStaysMountedAndSaysWhy() async {
        let rig = DriveRig()
        await rig.service.mount(pixel)
        rig.runner.effective = []
        let busy = await rig.service.unmount(serial: pixel.serial)
        #expect(busy.drive == .mounted(folder("/Volumes/Pixel 8")))
        #expect(busy.driveNotice == "busy: close the files using it")
        #expect(index(rig.log.entries, "server.stop") == nil)
        rig.runner.effective = [.plain]
        let done = await rig.service.unmount(serial: pixel.serial)
        #expect(done.drive == .off)
        #expect(done.driveNotice == nil)
    }

    @Test func theFinderLocationDoesNotEraseTheNoticeOfTheDrive() async {
        let rig = DriveRig()
        await rig.service.mount(pixel)
        rig.runner.effective = []
        #expect((await rig.service.unmount(serial: pixel.serial)).driveNotice == DriveMount.busyNotice)
        // turning the Finder location on and off, and a failure of it, leave "in use" where it is
        var status = await rig.service.setFinderLocation(enabled: true, for: pixel)
        #expect(status.finderLocation)
        #expect(status.driveNotice == DriveMount.busyNotice)
        #expect(status.finderError == nil)
        status = await rig.service.setFinderLocation(enabled: false, for: pixel)
        #expect(status.driveNotice == DriveMount.busyNotice)
        rig.providers.failure = "The extension is not allowed"
        status = await rig.service.setFinderLocation(enabled: true, for: pixel)
        #expect(!status.finderLocation)
        #expect(status.finderError == "The extension is not allowed")
        #expect(status.driveNotice == DriveMount.busyNotice)
        #expect(status.drive.isMounted)
    }

    @Test func theDriveDoesNotEraseTheErrorOfTheFinderLocation() async {
        let rig = DriveRig()
        rig.providers.failure = "The extension is not allowed"
        await rig.service.setFinderLocation(enabled: true, for: pixel)
        #expect(await rig.service.mount(pixel).drive.isMounted)
        #expect(await rig.service.status(of: pixel.serial).finderError == "The extension is not allowed")
        rig.runner.effective = []
        let busy = await rig.service.unmount(serial: pixel.serial)
        #expect(busy.driveNotice == DriveMount.busyNotice)
        #expect(busy.finderError == "The extension is not allowed")
        rig.runner.effective = [.plain]
        let done = await rig.service.unmount(serial: pixel.serial)
        #expect(done.driveNotice == nil)
        #expect(done.finderError == "The extension is not allowed")
        // the error goes when the location is turned on again (and works), or off
        rig.providers.failure = nil
        let shown = await rig.service.setFinderLocation(enabled: true, for: pixel)
        #expect(shown.finderLocation && shown.finderError == nil)
        rig.providers.failure = "again"
        await rig.service.setFinderLocation(enabled: false, for: pixel)
        #expect(await rig.service.setFinderLocation(enabled: true, for: pixel).finderError == "again")
        #expect(await rig.service.setFinderLocation(enabled: false, for: pixel).finderError == nil)
    }

    @Test func aMountThatReportsDoesNotEraseTheNoticeOfAnUnansweringDevice() async {
        let rig = DriveRig(timings: .test)
        rig.backend.configureServers(pending: 3, flushFails: true)
        await rig.service.mount(pixel)
        let offline = [androidDevice(pixel.serial, name: "Pixel 8", state: .stopped)]
        for _ in 0..<5 { await rig.service.reconcile(devices: offline) }
        #expect(await rig.service.status(of: pixel.serial).deviceNotice == DriveMountService.waitingNotice)
        // the drive reports again (an unmount that finds the volume busy)
        rig.runner.effective = []
        let busy = await rig.service.unmount(serial: pixel.serial)
        #expect(busy.driveNotice == DriveMount.busyNotice)
        #expect(busy.deviceNotice == DriveMountService.waitingNotice)
        // and the notice of the drive is not the one that goes when the device answers
        let back = [androidDevice(pixel.serial, name: "Pixel 8")]
        await rig.service.reconcile(devices: back)
        let answered = await rig.service.status(of: pixel.serial)
        #expect(answered.deviceNotice == nil)
        #expect(answered.driveNotice == DriveMount.busyNotice)
    }

    @Test func pendingWritesAreReportedWhileMounted() async {
        let rig = DriveRig()
        rig.backend.configureServers(pending: 4)
        await rig.service.mount(pixel)
        await rig.service.refreshPendingWrites()
        #expect(await rig.service.status(of: pixel.serial).pendingWrites == 4)
        await rig.service.unmount(serial: pixel.serial)
        #expect(await rig.service.status(of: pixel.serial).pendingWrites == 0)
    }

    @Test func statusChangesAreToldToWhoListens() async {
        let rig = DriveRig()
        var seen: [DriveState] = []
        let events = rig.service.events()
        let listener = Task { () -> [DriveState] in
            var states: [DriveState] = []
            for await event in events where event.serial == pixel.serial {
                states.append(event.status.drive)
                if event.status.drive == .off, states.count > 1 { break }
            }
            return states
        }
        await rig.service.mount(pixel)
        await rig.service.unmount(serial: pixel.serial)
        seen = await listener.value
        #expect(seen.first == .starting)
        #expect(seen.contains(.mounted(folder("/Volumes/Pixel 8"))))
        #expect(seen.contains(.stopping))
        #expect(seen.last == .off)
    }
}

@Suite(.timeLimit(.minutes(2)))
struct DriveDeviceLifecycleTests {
    @Test func aDeviceThatGoesAwayIsUnmountedFirst() async {
        let rig = DriveRig()
        await rig.service.mount(pixel)
        await rig.service.mount(DriveDevice(serial: "R5CT", name: "Galaxy"))
        await rig.service.reconcile(devices: [androidDevice("R5CT", name: "Galaxy")])
        let log = rig.log.entries
        #expect(inOrder(log, ["umount /Volumes/Pixel 8", "server.stop"]), "\(log)")
        #expect(rig.runner.mountedPoints == ["/Volumes/Galaxy"])
        let status = await rig.service.status(of: pixel.serial)
        #expect(status.drive == .off)
        #expect(status.driveNotice == "The device was disconnected, so its drive was unmounted.")
        #expect(await rig.service.status(of: "R5CT").drive.isMounted)
    }

    @Test func aDeviceThatStoppedCountsAsGone() async {
        let rig = DriveRig()
        await rig.service.mount(pixel)
        await rig.service.reconcile(devices: [androidDevice(pixel.serial, name: "Pixel 8", state: .stopped)])
        #expect(await rig.service.status(of: pixel.serial).drive == .off)
    }

    @Test func aDeviceThatIsStillThereIsLeftAlone() async {
        let rig = DriveRig()
        await rig.service.mount(pixel)
        await rig.service.reconcile(devices: [androidDevice(pixel.serial, name: "Pixel 8")])
        #expect(await rig.service.status(of: pixel.serial).drive.isMounted)
        #expect(index(rig.log.entries, "umount") == nil)
    }

    @Test func aDeviceThatGoesAwayLosesItsFinderLocationToo() async {
        let rig = DriveRig()
        await rig.service.setFinderLocation(enabled: true, for: pixel)
        await rig.service.reconcile(devices: [])
        #expect(rig.providers.serials.isEmpty)
        #expect(await rig.service.status(of: pixel.serial).finderLocation == false)
    }

    @Test func aVolumeInUseOfAVanishedDeviceKeepsItsServer() async {
        let rig = DriveRig()
        await rig.service.mount(pixel)
        rig.runner.effective = []
        await rig.service.reconcile(devices: [])
        #expect(await rig.service.status(of: pixel.serial).drive.isMounted)
        #expect(index(rig.log.entries, "server.stop") == nil)
    }
}

@Suite(.timeLimit(.minutes(2)))
struct DriveQuitTests {
    @Test func everyDriveIsUnmountedAndTheWatchdogEnds() async {
        let rig = DriveRig()
        await rig.service.mount(pixel)
        await rig.service.mount(DriveDevice(serial: "R5CT", name: "Galaxy"))
        await rig.service.setFinderLocation(enabled: true, for: pixel)
        let report = await rig.service.unmountAll(timeout: .seconds(30))
        #expect(report.isClean)
        #expect(rig.runner.mountedPoints.isEmpty)
        #expect(rig.backend.servers.allSatisfy { $0.isStopped })
        #expect(rig.providers.serials.isEmpty)
        #expect(rig.watchdog.stops == 1)
        #expect(rig.store.saved.isEmpty)
        let log = rig.log.entries
        #expect(inOrder(log, ["umount", "server.stop", "watchdog.stop"]), "\(log)")
    }

    @Test func aDriveInUseIsReportedAndStaysServedAndWatched() async {
        let rig = DriveRig()
        await rig.service.mount(pixel)
        await rig.service.mount(DriveDevice(serial: "R5CT", name: "Galaxy"))
        rig.runner.effective = []
        // the Galaxy can be unmounted, the Pixel cannot: the plain unmount works on one point only
        let report = await rig.service.unmountAll(timeout: .seconds(30))
        #expect(report.stillMounted.map(\.serial).sorted() == ["R5CT", pixel.serial])
        #expect(rig.watchdog.stops == 0)
        #expect(rig.backend.servers.allSatisfy { !$0.isStopped })
        #expect(rig.store.saved.count == 2)
        #expect(rig.watchdog.lastWatched.count == 2)

        // closing the files, the user quits again
        rig.runner.effective = [.plain]
        #expect(await rig.service.unmountAll(timeout: .seconds(30)).isClean)
        #expect(rig.watchdog.stops == 1)
    }

    @Test func quittingGivesUpWaitingAfterTheTimeout() async {
        let rig = DriveRig()
        await rig.service.mount(pixel)
        rig.runner.hangingUnmounts = [.plain, .force, .diskutil]
        rig.runner.effective = []
        let quit = Task { await rig.service.unmountAll(timeout: .seconds(30)) }
        await rig.clock.waitForSleepers(2)
        rig.clock.advance(by: .seconds(31))   // the quit timer is up; the unmount timers (40 s) are not
        let report = await quit.value
        #expect(report.stillMounted == [pixel])
        #expect(rig.watchdog.stops == 0)
        for _ in 0..<5 {   // let what is left run out
            rig.clock.advance(by: .seconds(100))
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    @Test func nothingIsMountedWhileQuitting() async {
        let rig = DriveRig()
        async let report = rig.service.unmountAll(timeout: .seconds(30))
        _ = await report
        #expect(await rig.service.mount(pixel).drive.isMounted)   // quitting is over: a later mount works
    }
}

@Suite(.timeLimit(.minutes(2)))
struct DriveFinderLocationTests {
    @Test func theDriveAndTheFinderLocationShareOneFileSystem() async {
        let rig = DriveRig()
        await rig.service.mount(pixel)
        await rig.service.setFinderLocation(enabled: true, for: pixel)
        #expect(rig.backend.filesystems.count == 1)
        #expect(rig.providers.fileSystem(for: pixel.serial) as AnyObject === rig.backend.filesystems[0])
        let status = await rig.service.status(of: pixel.serial)
        #expect(status.finderLocation)
        #expect(status.drive.isMounted)

        // the file system lives as long as one of them uses it
        await rig.service.unmount(serial: pixel.serial)
        #expect(rig.backend.closedCount == 0)
        await rig.service.setFinderLocation(enabled: false, for: pixel)
        #expect(rig.backend.closedCount == 1)
        #expect(await rig.service.status(of: pixel.serial).finderLocation == false)
    }

    @Test func aFinderLocationFirstShareItWithTheDriveAfterwards() async {
        let rig = DriveRig()
        await rig.service.setFinderLocation(enabled: true, for: pixel)
        await rig.service.mount(pixel)
        #expect(rig.backend.filesystems.count == 1)
        await rig.service.setFinderLocation(enabled: false, for: pixel)
        #expect(rig.backend.closedCount == 0)
        await rig.service.unmount(serial: pixel.serial)
        #expect(rig.backend.closedCount == 1)
    }

    @Test func aFinderLocationThatCannotBeAddedSaysWhy() async {
        let rig = DriveRig()
        rig.providers.failure = "The extension is not allowed"
        let status = await rig.service.setFinderLocation(enabled: true, for: pixel)
        #expect(!status.finderLocation)
        #expect(status.finderError == "The extension is not allowed")
        #expect(rig.backend.closedCount == 1)
    }

    @Test func withoutTheFinderSideThereIsAnError() async {
        let rig = DriveRig(withFinder: false)
        let status = await rig.service.setFinderLocation(enabled: true, for: pixel)
        #expect(!status.finderLocation)
        #expect(status.finderError == "Finder locations are not available")
        #expect(rig.backend.filesystems.isEmpty)
    }

    @Test func turningItOnAndOffInAHurryEndsUpOff() async {
        let rig = DriveRig()
        async let on = rig.service.setFinderLocation(enabled: true, for: pixel)
        async let off = rig.service.setFinderLocation(enabled: false, for: pixel)
        _ = await (on, off)
        #expect(rig.providers.serials.isEmpty)
        #expect(await rig.service.status(of: pixel.serial).finderLocation == false)
        #expect(rig.backend.closedCount == rig.backend.filesystems.count)
    }

    @Test func theLocationOnDiskIsKnownWhileItIsShown() async {
        let rig = DriveRig()
        #expect(await rig.service.finderLocationURL(serial: pixel.serial) == nil)
        await rig.service.setFinderLocation(enabled: true, for: pixel)
        #expect(await rig.service.finderLocationURL(serial: pixel.serial)?.lastPathComponent == "Deckhand-emulator-5554")
    }

    @Test func theDriveAndTheLocationAreIndependent() async {
        let rig = DriveRig()
        await rig.service.setFinderLocation(enabled: true, for: pixel)
        await rig.service.mount(pixel)
        await rig.service.unmount(serial: pixel.serial)
        #expect(await rig.service.status(of: pixel.serial).finderLocation)
        #expect(rig.providers.serials == [pixel.serial])
    }
}

@Suite(.timeLimit(.minutes(2)))
struct DriveStaleMountTests {
    private func entry(_ point: String, port: UInt16, pid: Int32 = 99, created: Bool = true) -> DriveRegistryEntry {
        DriveRegistryEntry(serial: "s", mountPoint: point, port: port, pid: pid, createdFolder: created)
    }

    @Test func onlyWhatTheRegistryNamesAndNoServerServesIsUnmounted() async {
        let rig = DriveRig(registry: [
            entry("/Volumes/Dead", port: 6001),
            entry("/Volumes/Alive", port: 6002),
            entry("/Volumes/Gone", port: 6003),
        ])
        rig.runner.addStale("/Volumes/Dead", port: 6001)
        rig.runner.addStale("/Volumes/Alive", port: 6002)
        rig.runner.setAlive(6002)
        rig.folders.set("/Volumes/Dead", .emptyFolder)
        rig.folders.set("/Volumes/Gone", .emptyFolder)
        // mounts that are not ours: OrbStack's NFS, and a mount that is in nobody's registry
        rig.runner.addExternal("/Users/me/OrbStack")
        rig.runner.addStale("/Volumes/Stranger", port: 7000)
        rig.folders.set("/Volumes/Stranger", .occupied)

        let report = await rig.service.cleanUpStaleMounts()
        #expect(report.unmounted == ["/Volumes/Dead"])
        #expect(report.skipped == ["/Volumes/Alive"])
        #expect(Set(report.removedFolders) == ["/Volumes/Dead", "/Volumes/Gone"])
        #expect(report.busy.isEmpty)

        let unmounts = rig.log.entries.filter { $0.hasPrefix("umount") || $0.hasPrefix("diskutil") }
        #expect(unmounts == ["umount /Volumes/Dead"])
        #expect(rig.runner.isMounted("/Volumes/Alive"))
        #expect(rig.runner.isMounted("/Volumes/Stranger"))
        #expect(!rig.runner.isMounted("/Volumes/Dead"))
        // what is left in the registry is what is still served
        #expect(rig.store.saved.map(\.mountPoint) == ["/Volumes/Alive"])
        #expect(!rig.folders.exists("/Volumes/Dead") && !rig.folders.exists("/Volumes/Gone"))
        #expect(rig.log.entries.contains("rmdir /Volumes/Dead"))
        #expect(!rig.log.entries.contains("rmdir /Volumes/Stranger"))
    }

    @Test func aMountThatIsNotTheOneRecordedIsLeftAlone() async {
        let rig = DriveRig(registry: [entry("/Volumes/Pixel 8", port: 6001)])
        rig.runner.addStale("/Volumes/Pixel 8", port: 7777)   // something else mounted there since
        let report = await rig.service.cleanUpStaleMounts()
        #expect(report.unmounted.isEmpty)
        #expect(report.skipped == ["/Volumes/Pixel 8"])
        #expect(rig.log.entries.allSatisfy { !$0.hasPrefix("umount") && !$0.hasPrefix("diskutil") })
        #expect(rig.runner.isMounted("/Volumes/Pixel 8"))
        #expect(rig.store.saved.isEmpty)
    }

    @Test func aFolderThatWasNotMadeByUsIsNotRemoved() async {
        let rig = DriveRig(registry: [entry("/Volumes/Mine", port: 6001, created: false)])
        rig.folders.set("/Volumes/Mine", .emptyFolder)
        let report = await rig.service.cleanUpStaleMounts()
        #expect(report.removedFolders.isEmpty)
        #expect(rig.folders.exists("/Volumes/Mine"))
        #expect(rig.store.saved.isEmpty)
    }

    @Test func aStaleMountThatIsBusyIsKeptInTheRegistry() async {
        let rig = DriveRig(registry: [entry("/Volumes/Dead", port: 6001)])
        rig.runner.addStale("/Volumes/Dead", port: 6001)
        rig.runner.effective = []
        let report = await rig.service.cleanUpStaleMounts()
        #expect(report.busy == ["/Volumes/Dead"])
        #expect(rig.store.saved.map(\.mountPoint) == ["/Volumes/Dead"])
        #expect(inOrder(rig.log.entries, ["umount /Volumes/Dead", "umount -f /Volumes/Dead", "diskutil unmount force /Volumes/Dead"]))
    }

    @Test func aStaleMountWithAnUnknownPortIsJudgedByTheRecordedOne() async {
        let rig = DriveRig(registry: [entry("/Volumes/Dead", port: 6001)])
        rig.runner.addStale("/Volumes/Dead", port: 6001)
        rig.runner.hidePort(of: "/Volumes/Dead")
        let report = await rig.service.cleanUpStaleMounts()
        #expect(report.unmounted == ["/Volumes/Dead"])
    }

    @Test func theDrivesOfThisRunAreNotStale() async {
        let rig = DriveRig()
        await rig.service.mount(pixel)
        let report = await rig.service.cleanUpStaleMounts()
        #expect(report == DriveCleanupReport())
        #expect(rig.runner.isMounted("/Volumes/Pixel 8"))
    }

    @Test func nothingRecordedMeansNothingIsLookedAt() async {
        let rig = DriveRig()
        rig.runner.addStale("/Volumes/Whatever", port: 1)
        #expect(await rig.service.cleanUpStaleMounts() == DriveCleanupReport())
        #expect(rig.log.entries.isEmpty)
    }
}
