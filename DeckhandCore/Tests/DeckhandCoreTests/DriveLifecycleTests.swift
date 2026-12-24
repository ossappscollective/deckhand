import DriveKit
import Foundation
import Synchronization
import Testing
@testable import DeckhandCore

private let point = "/Volumes/Pixel 8"
private let pixel = DriveDevice(serial: "emulator-5554", name: "Pixel 8")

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

/// Holds back the first caller until `open()`.
private final class OneShotGate: Sendable {
    private struct State {
        var used = false
        var entered = false
        var continuation: CheckedContinuation<Void, Never>?
        var opened = false
    }

    private let state = Mutex(State())

    var hasEntered: Bool { state.withLock { $0.entered } }

    func wait() async {
        let first = state.withLock { state -> Bool in
            defer { state.used = true }
            return !state.used
        }
        guard first else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resume = state.withLock { state -> Bool in
                state.entered = true
                if state.opened { return true }
                state.continuation = continuation
                return false
            }
            if resume { continuation.resume() }
        }
    }

    func open() {
        let continuation = state.withLock { state -> CheckedContinuation<Void, Never>? in
            state.opened = true
            defer { state.continuation = nil }
            return state.continuation
        }
        continuation?.resume()
    }
}

// MARK: Links in the base folder

@Suite(.timeLimit(.minutes(2)))
struct DriveCanonicalMountPointTests {
    @Test func aBaseFolderReachedThroughALinkIsMountedAtItsRealPlace() async {
        let rig = DriveRig(settings: DriveSettings(baseFolder: "/Volumes/Mac HD/Phones"))
        rig.folders.link("/Volumes/Mac HD", to: "/Users/me/real")
        rig.folders.setCreatable(["/Users/me/real/Phones"])
        let status = await rig.service.mount(pixel)
        #expect(status.drive == .mounted(folder("/Users/me/real/Phones/Pixel 8")), "\(status)")
        #expect(rig.runner.mountedPoints == ["/Users/me/real/Phones/Pixel 8"])
        #expect(rig.store.saved.map(\.mountPoint) == ["/Users/me/real/Phones/Pixel 8"])
        #expect(rig.watchdog.lastWatched == ["/Users/me/real/Phones/Pixel 8"])
    }

    @Test func aLinkToTheTemporaryFolderIsStillForbidden() async {
        let rig = DriveRig(settings: DriveSettings(baseFolder: "/Volumes/Scratch"))
        rig.folders.link("/Volumes/Scratch", to: "/private/tmp/x")
        rig.folders.setCreatable(["/Volumes/Scratch", "/private/tmp/x"])
        let status = await rig.service.mount(pixel)
        guard case .failed = status.drive else { Issue.record("mounted: \(status)"); return }
        #expect(rig.runner.mountedPoints.isEmpty)
    }

    @Test func aVolumeThatTheMountTableSpellsOtherwiseIsStillOurs() async {
        let rig = DriveRig()
        rig.runner.mode = .notInTheTable
        let mount = rig.makeMount()
        #expect(await mount.start() == .mounted(folder(point)))
        #expect(await mount.stop() == .off)
        #expect(inOrder(rig.log.entries, ["mount_nfs", "umount \(point)", "server.stop"]), "\(rig.log.entries)")
        #expect(!rig.runner.isMounted(point))
    }

    @Test func aMountThatIsOnlyKnownToTheFileSystemIsUnmountedBeforeTheServerStops() async {
        let rig = DriveRig()
        rig.runner.mode = .notInTheTable
        rig.runner.hidePort(of: point)   // so the start cannot be confirmed
        let mount = rig.makeMount()
        guard case .failed = await mount.start() else { Issue.record("did not fail"); return }
        let log = rig.log.entries
        #expect(inOrder(log, ["mount_nfs", "umount \(point)", "server.stop"]), "\(log)")
        #expect(!rig.runner.isMounted(point))
        #expect(rig.store.saved.isEmpty)
    }

    @Test func aVolumeThatIsOnlyKnownToTheFileSystemIsNotTakenForEjected() async {
        let rig = DriveRig()
        rig.runner.mode = .notInTheTable
        var timings = DriveTimings.test
        timings.monitorInterval = .seconds(5)
        let mount = rig.makeMount(timings: timings)
        await mount.start()
        for _ in 0..<3 {
            await rig.clock.waitForSleepers(1)
            rig.clock.advance(by: .seconds(5))
        }
        await rig.clock.waitForSleepers(1)
        #expect(mount.status.state == .mounted(folder(point)))
        #expect(await mount.stop() == .off)
    }
}

// MARK: Stops that nobody confirmed are plain

@Suite(.timeLimit(.minutes(2)))
struct DrivePlainUnmountTests {
    @Test func aForcedStopEscalatesWhenTheVolumeStaysBusy() async {
        let rig = DriveRig()
        let mount = rig.makeMount()
        await mount.start()
        rig.runner.effective = []
        #expect(await mount.stop(reason: .forced) == .mounted(folder(point)))
        #expect(inOrder(rig.log.entries, ["umount \(point)", "umount -f \(point)", "diskutil unmount force \(point)"]))
        #expect(index(rig.log.entries, "server.stop") == nil)
    }

    @Test(arguments: [DriveStopReason.user, .appQuit, .deviceGone, .ejected])
    func aStopThatNobodyConfirmedNeverForces(reason: DriveStopReason) async {
        let rig = DriveRig()
        let mount = rig.makeMount()
        await mount.start()
        rig.runner.effective = []
        #expect(await mount.stop(reason: reason) == .mounted(folder(point)))
        #expect(mount.status.notice == DriveMount.busyNotice)
        #expect(index(rig.log.entries, "umount -f") == nil && index(rig.log.entries, "diskutil") == nil, "\(rig.log.entries)")
        #expect(index(rig.log.entries, "server.stop") == nil)
    }

    @Test func aBusyVolumeIsTriedAgainWhileWhatIsWaitingGoesDown() async {
        let rig = DriveRig()
        rig.backend.configureServers(pending: 4, flushFails: true)
        let mount = rig.makeMount()
        await mount.start()
        let server = rig.backend.servers[0]
        let runner = rig.runner
        runner.effective = []
        // each attempt finds one file less waiting for the device; the last one lets go
        runner.onUnmount = { _ in
            server.pendingWrites -= 1
            if server.pendingWrites == 0 { runner.effective = [.plain] }
        }
        #expect(await mount.stop() == .off)
        #expect(rig.log.count { $0 == "umount \(point)" } == 4, "\(rig.log.entries)")
        #expect(index(rig.log.entries, "umount -f") == nil)
    }

    @Test func aBusyVolumeThatIsNotGettingAnyEmptierIsGivenUpOn() async {
        let rig = DriveRig()
        rig.backend.configureServers(pending: 3, flushFails: true)
        let mount = rig.makeMount()
        await mount.start()
        rig.runner.effective = []
        #expect(await mount.stop() == .mounted(folder(point)))
        #expect(rig.log.count { $0 == "umount \(point)" } == 2, "\(rig.log.entries)")
        #expect(rig.backend.servers[0].pendingWrites == 3)
        #expect(index(rig.log.entries, "server.stop") == nil)
    }

    @Test func quittingForcesOnlyWhenToldTo() async {
        let rig = DriveRig()
        await rig.service.mount(pixel)
        rig.runner.effective = [.force]
        #expect(await rig.service.unmountAll(timeout: .seconds(30)).stillMounted == [pixel])
        #expect(index(rig.log.entries, "umount -f") == nil)
        #expect(await rig.service.unmountAll(timeout: .seconds(30), force: true).isClean)
        #expect(inOrder(rig.log.entries, ["umount -f \(point)", "server.stop"]))
    }

    @Test func theUserCanForceADriveThatIsInUse() async {
        let rig = DriveRig()
        await rig.service.mount(pixel)
        rig.runner.effective = [.force]
        #expect((await rig.service.unmount(serial: pixel.serial)).drive.isMounted)
        #expect((await rig.service.unmount(serial: pixel.serial, force: true)).drive == .off)
    }
}

// MARK: A device that blinks

@Suite(.timeLimit(.minutes(2)))
struct DriveDeviceBlipTests {
    private func rig(lists: Int = 3, pending: Int = 0) -> DriveRig {
        var timings = DriveTimings.test
        timings.deviceGoneLists = lists
        let rig = DriveRig(timings: timings)
        rig.backend.configureServers(pending: pending)
        return rig
    }

    @Test func oneListWithoutTheDeviceDoesNotUnmountIt() async {
        let rig = rig()
        await rig.service.mount(pixel)
        await rig.service.reconcile(devices: [])
        await rig.service.reconcile(devices: [])
        #expect(await rig.service.status(of: pixel.serial).drive.isMounted)
        #expect(index(rig.log.entries, "umount") == nil)
    }

    @Test func aDeviceThatComesBackStartsCountingAgain() async {
        let rig = rig()
        await rig.service.mount(pixel)
        let back = [androidDevice(pixel.serial, name: "Pixel 8")]
        await rig.service.reconcile(devices: [])
        await rig.service.reconcile(devices: [])
        await rig.service.reconcile(devices: back)
        await rig.service.reconcile(devices: [])
        await rig.service.reconcile(devices: [])
        #expect(await rig.service.status(of: pixel.serial).drive.isMounted)
    }

    @Test func aDeviceThatStaysAwayIsUnmountedAfterEnoughLists() async {
        let rig = rig()
        await rig.service.mount(pixel)
        for _ in 0..<3 { await rig.service.reconcile(devices: []) }
        #expect(await rig.service.status(of: pixel.serial).drive == .off)
        #expect(inOrder(rig.log.entries, ["umount \(point)", "server.stop"]))
    }

    @Test func aDeviceThatIsOfflineKeepsItsDriveWhileWritesAreWaiting() async {
        let rig = rig(lists: 1, pending: 3)
        rig.backend.configureServers(pending: 3, flushFails: true)
        await rig.service.mount(pixel)
        let offline = [androidDevice(pixel.serial, name: "Pixel 8", state: .stopped)]
        for _ in 0..<5 { await rig.service.reconcile(devices: offline) }
        let status = await rig.service.status(of: pixel.serial)
        #expect(status.drive.isMounted)
        #expect(status.deviceNotice == DriveMountService.waitingNotice)
        #expect(index(rig.log.entries, "umount") == nil)

        // it answers again: the notice goes
        await rig.service.reconcile(devices: [androidDevice(pixel.serial, name: "Pixel 8")])
        #expect(await rig.service.status(of: pixel.serial).deviceNotice == nil)

        // and when nothing is waiting any more, an offline device is gone
        rig.backend.servers[0].pendingWrites = 0
        await rig.service.reconcile(devices: offline)
        #expect(await rig.service.status(of: pixel.serial).drive == .off)
    }

    @Test func aDeviceThatIsNotListedAtAllIsUnmountedEvenWithWritesWaiting() async {
        let rig = rig(lists: 2, pending: 3)
        rig.backend.configureServers(pending: 3, flushFails: true)
        await rig.service.mount(pixel)
        await rig.service.reconcile(devices: [])
        await rig.service.reconcile(devices: [])
        #expect(await rig.service.status(of: pixel.serial).drive == .off)
    }

    @Test func aFinderLocationOutlastsABlipToo() async {
        let rig = rig()
        await rig.service.setFinderLocation(enabled: true, for: pixel)
        await rig.service.reconcile(devices: [])
        await rig.service.reconcile(devices: [])
        #expect(rig.providers.serials == [pixel.serial])
        await rig.service.reconcile(devices: [])
        #expect(rig.providers.serials.isEmpty)
    }
}

// MARK: Quitting

@Suite(.timeLimit(.minutes(2)))
struct DriveQuitRaceTests {
    @Test func nothingIsMountedOnceTheAppIsCommittedToQuit() async {
        let rig = DriveRig()
        #expect(await rig.service.commitToQuit().isClean)
        guard case .failed = await rig.service.mount(pixel).drive else { Issue.record("mounted"); return }
        #expect(rig.runner.mountedPoints.isEmpty)
        await rig.service.setFinderLocation(enabled: true, for: pixel)
        #expect(rig.providers.serials.isEmpty)
    }

    @Test func aMountThatWasReadingTheMountsWhenTheAppCommittedIsNotMade() async {
        let rig = DriveRig()
        let gate = OneShotGate()
        rig.runner.loopbackGate = { await gate.wait() }
        let mounting = Task { await rig.service.mount(pixel) }
        #expect(await eventually { gate.hasEntered })
        // the quit finds nothing to unmount, says it is clean and commits; the mount resumes afterwards
        #expect(await rig.service.unmountAll(timeout: .seconds(30)).isClean)
        #expect(await rig.service.commitToQuit().isClean)
        gate.open()
        let status = await mounting.value
        guard case .failed = status.drive else { Issue.record("mounted: \(status)"); return }
        #expect(rig.runner.mountedPoints.isEmpty)
        #expect(index(rig.log.entries, "mount_nfs") == nil)
    }

    @Test func aMountThatWasStartingWhenTheAppCommittedDoesNotOutliveIt() async {
        let rig = DriveRig()
        let service = rig.service
        rig.runner.afterMount = { Task { _ = await service.commitToQuit() } }
        await service.mount(pixel)
        #expect(await eventually { rig.runner.mountedPoints.isEmpty })
        var off = false
        for _ in 0..<600 where !off {
            off = await rig.service.status(of: pixel.serial).drive == .off
            if !off { try? await Task.sleep(for: .milliseconds(5)) }
        }
        #expect(off)
    }

    @Test func decliningToQuitLetsDrivesBeMountedAgain() async {
        let rig = DriveRig()
        #expect(await rig.service.unmountAll(timeout: .seconds(30)).isClean)
        #expect(await rig.service.mount(pixel).drive.isMounted)
    }
}

// MARK: Launch clean-up and the shared registry

@Suite(.timeLimit(.minutes(2)))
struct DriveSharedRegistryTests {
    private func entry(_ point: String, port: UInt16, pid: Int32 = 99, created: Bool = true) -> DriveRegistryEntry {
        DriveRegistryEntry(serial: "s", mountPoint: point, port: port, pid: pid, createdFolder: created)
    }

    @Test func aMountThatAnotherDeckhandIsAboutToMakeIsLeftAlone() async {
        let rig = DriveRig(registry: [entry("/Volumes/Mid", port: 6010)])
        rig.runner.setAlive(6010)   // its server runs, `mount_nfs` has not finished
        rig.folders.set("/Volumes/Mid", .emptyFolder)
        let report = await rig.service.cleanUpStaleMounts()
        #expect(report.skipped == ["/Volumes/Mid"])
        #expect(report.removedFolders.isEmpty)
        #expect(rig.folders.exists("/Volumes/Mid"))
        #expect(rig.store.saved.map(\.mountPoint) == ["/Volumes/Mid"])
    }

    @Test func aRecordedMountPointOfADeadServerThatIsNotMountedIsForgotten() async {
        let rig = DriveRig(registry: [entry("/Volumes/Old", port: 6011)])
        rig.folders.set("/Volumes/Old", .emptyFolder)
        let report = await rig.service.cleanUpStaleMounts()
        #expect(report.removedFolders == ["/Volumes/Old"])
        #expect(rig.store.saved.isEmpty)
    }

    @Test func twoDeckhandsDoNotOverwriteEachOthersEntries() async throws {
        let log = DriveCallLog()
        let store = FakeDriveStore(log: log)
        let first = DriveSafetyNet(store: store, watchdog: FakeDriveWatchdog(log: log), pid: 1)
        let second = DriveSafetyNet(store: store, watchdog: FakeDriveWatchdog(log: log), pid: 2)
        try await first.arm(serial: "a", mountPoint: "/Volumes/A", port: 5001, createdFolder: true)
        try await second.arm(serial: "b", mountPoint: "/Volumes/B", port: 5002, createdFolder: true)
        await first.disarm(mountPoint: "/Volumes/A")
        #expect(store.saved.map(\.mountPoint) == ["/Volumes/B"])
        try await first.arm(serial: "c", mountPoint: "/Volumes/C", port: 5003, createdFolder: true)
        #expect(Set(store.saved.map(\.mountPoint)) == ["/Volumes/B", "/Volumes/C"])
        #expect(await first.inheritedEntries().map(\.mountPoint) == ["/Volumes/B"])
    }

    @Test func theWatchdogKeepsWatchingWhatThisRunArmedWhateverTheFileSays() async throws {
        let log = DriveCallLog()
        let store = FakeDriveStore(log: log)
        let watchdog = FakeDriveWatchdog(log: log)
        let net = DriveSafetyNet(store: store, watchdog: watchdog, pid: 1)
        try await net.arm(serial: "a", mountPoint: "/Volumes/A", port: 5001, createdFolder: true)
        try store.save([])   // another Deckhand cleaned the file
        try await net.arm(serial: "b", mountPoint: "/Volumes/B", port: 5002, createdFolder: true)
        #expect(watchdog.lastWatched == ["/Volumes/A", "/Volumes/B"])
    }

    @Test func theRegistryFileTakesChangesFromManyProcessesWithoutLosingAny() throws {
        let folder = NSTemporaryDirectory() + "dh-registry-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let store = FileDriveRegistryStore(path: folder + "/drives.json")
        let count = 24
        DispatchQueue.concurrentPerform(iterations: count) { number in
            _ = try? store.update { list in
                list + [DriveRegistryEntry(serial: "s\(number)", mountPoint: "/Volumes/D\(number)", port: UInt16(6000 + number), pid: 1, createdFolder: true)]
            }
        }
        #expect(store.load().count == count)
    }
}

// MARK: One file system per device

@Suite(.timeLimit(.minutes(2)))
struct DriveSharedFileSystemTests {
    private let dcim = DriveSettings(deviceRoot: "/storage/emulated/0/DCIM")

    @Test func aDriveWithAnotherStartFolderThanTheFinderLocationIsRefused() async {
        let rig = DriveRig(settings: dcim)
        await rig.service.setFinderLocation(enabled: true, for: pixel)
        rig.settings.value.withLock { $0 = DriveSettings() }
        let status = await rig.service.mount(pixel)
        guard case .failed(let message) = status.drive else { Issue.record("mounted: \(status)"); return }
        #expect(message.contains("Finder location"), "\(message)")
        #expect(rig.runner.mountedPoints.isEmpty)
        #expect(rig.backend.filesystems.count == 1)
        #expect(await rig.service.status(of: pixel.serial).finderLocation)

        // with the location off, the drive gets a file system of its own
        await rig.service.setFinderLocation(enabled: false, for: pixel)
        #expect(await rig.service.mount(pixel).drive.isMounted)
        #expect(rig.backend.filesystems.count == 2)
    }

    @Test func aFinderLocationWithAnotherStartFolderThanTheDriveIsRefused() async {
        let rig = DriveRig(settings: dcim)
        await rig.service.mount(pixel)
        rig.settings.value.withLock { $0 = DriveSettings() }
        let status = await rig.service.setFinderLocation(enabled: true, for: pixel)
        #expect(!status.finderLocation)
        #expect(status.finderError?.contains("drive") == true, "\(String(describing: status.finderError))")
        #expect(status.driveNotice == nil)
        #expect(rig.providers.serials.isEmpty)
        #expect(status.drive.isMounted)
    }

    @Test func surfacesWithTheSameSettingsStillShareOne() async {
        let rig = DriveRig(settings: dcim)
        await rig.service.mount(pixel)
        await rig.service.setFinderLocation(enabled: true, for: pixel)
        #expect(rig.backend.filesystems.count == 1)
        #expect(await rig.service.status(of: pixel.serial).finderLocation)
    }
}
