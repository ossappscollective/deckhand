import Foundation
import Synchronization
import Testing
@testable import DeckhandCore

private let point = "/Volumes/Pixel 8"

private func folder(_ path: String) -> URL { URL(fileURLWithPath: path, isDirectory: true) }

/// Whether the lines that start with each of `prefixes` come in that order (the first one found after the previous one).
private func inOrder(_ log: [String], _ prefixes: [String]) -> Bool {
    var position = 0
    for prefix in prefixes {
        guard let found = log[position...].firstIndex(where: { $0.hasPrefix(prefix) }) else { return false }
        position = found + 1
    }
    return true
}

private func index(_ log: [String], _ prefix: String) -> Int? { log.firstIndex { $0.hasPrefix(prefix) } }

private final class Recorder: Sendable {
    private let items = Mutex<[DriveMountStatus]>([])
    func add(_ status: DriveMountStatus) { items.withLock { $0.append(status) } }
    var states: [DriveState] { items.withLock { $0.map(\.state) } }
}

@Suite(.timeLimit(.minutes(2)))
struct DriveMountLifecycleTests {
    @Test func aDriveIsRecordedAndWatchedBeforeItIsMountedAndForgottenAfterTheUnmount() async {
        let rig = DriveRig()
        let mount = rig.makeMount()
        #expect(await mount.start() == .mounted(folder(point)))
        let started = rig.log.entries
        #expect(inOrder(started, ["fs.acquire", "server.start", "mkdir \(point)", "registry.save \(point)", "watchdog \(point)", "mount_nfs \(point)"]), "\(started)")
        let entry = rig.store.saved.first
        #expect(entry?.mountPoint == point)
        #expect(entry?.pid == 4242)
        #expect(entry?.port == rig.backend.servers.first?.port)
        #expect(entry?.createdFolder == true)
        #expect(rig.runner.isMounted(point))

        #expect(await mount.stop() == .off)
        let all = rig.log.entries
        #expect(inOrder(all, ["mount_nfs", "server.flush", "umount \(point)", "registry.save", "server.stop", "fs.release"]), "\(all)")
        #expect(rig.store.saved.isEmpty)
        #expect(rig.watchdog.lastWatched == [])
        #expect(rig.log.contains("rmdir \(point)"))
        #expect(!rig.runner.isMounted(point))
    }

    @Test func theStatusGoesFromStartingToMountedToStoppingToOff() async {
        let rig = DriveRig()
        let recorder = Recorder()
        let mount = rig.makeMount { recorder.add($0) }
        await mount.start()
        await mount.stop()
        #expect(recorder.states == [.starting, .mounted(folder(point)), .stopping, .off])
        #expect(mount.status == DriveMountStatus(state: .off, notice: nil))
    }

    @Test func theServerStopsOnlyAfterTheUnmountIsConfirmed() async {
        let rig = DriveRig()
        let mount = rig.makeMount()
        await mount.start()
        rig.runner.effective = [.force]   // the plain umount does not work, the forced one does
        await mount.stop(reason: .forced)
        let log = rig.log.entries
        let stop = index(log, "server.stop")
        #expect(stop != nil)
        #expect(stop! > index(log, "umount -f")!)
        #expect(stop! > index(log, "umount \(point)")!)
        #expect(log.filter { $0.hasPrefix("diskutil") }.isEmpty)
    }

    @Test func aVolumeThatWillNotUnmountKeepsItsServerAndIsMountedAgain() async {
        let rig = DriveRig()
        let mount = rig.makeMount()
        await mount.start()
        rig.runner.effective = []
        let state = await mount.stop()
        #expect(state == .mounted(folder(point)))
        #expect(mount.status.notice == "busy: close the files using it")
        let log = rig.log.entries
        #expect(inOrder(log, ["server.flush", "umount \(point)"]), "\(log)")
        // nobody said to force it: files that are open on the volume keep it
        #expect(index(log, "umount -f") == nil && index(log, "diskutil") == nil, "\(log)")
        #expect(index(log, "server.stop") == nil)
        #expect(index(log, "fs.release") == nil)
        #expect(rig.store.saved.count == 1)
        #expect(rig.watchdog.lastWatched == [point])
        #expect(!rig.log.contains("rmdir \(point)"))

        // closing the files, the user tries again
        rig.runner.effective = [.plain]
        #expect(await mount.stop() == .off)
        #expect(mount.status.notice == nil)
        #expect(rig.log.entries.contains { $0.hasPrefix("server.stop") })
        #expect(rig.store.saved.isEmpty)
    }

    @Test func theLastResortIsDiskutil() async {
        let rig = DriveRig()
        let mount = rig.makeMount()
        await mount.start()
        rig.runner.effective = [.diskutil]
        #expect(await mount.stop(reason: .forced) == .off)
        #expect(inOrder(rig.log.entries, ["umount \(point)", "umount -f \(point)", "diskutil unmount force \(point)", "server.stop"]))
    }

    @Test func pendingWritesAreFlushedBeforeTheUnmountAndAFlushThatFailsDoesNotStopIt() async {
        let rig = DriveRig()
        rig.backend.configureServers(pending: 3, flushFails: true)
        let mount = rig.makeMount()
        await mount.start()
        #expect(await mount.pendingWrites() == 3)
        #expect(await mount.stop() == .off)
        let log = rig.log.entries
        #expect(inOrder(log, ["server.flush", "umount", "server.flush", "server.stop"]), "\(log)")
        #expect(mount.status.notice == "Some changes could not be written to the device.")
    }

    @Test func aDeviceThatWentAwayIsUnmountedBeforeTheServerStops() async {
        let rig = DriveRig()
        let mount = rig.makeMount()
        await mount.start()
        #expect(await mount.stop(reason: .deviceGone) == .off)
        #expect(inOrder(rig.log.entries, ["umount \(point)", "server.stop"]))
        #expect(mount.status.notice == "The device was disconnected, so its drive was unmounted.")
    }

    @Test func aVolumeEjectedInFinderStopsItsServer() async {
        let rig = DriveRig()
        var timings = DriveTimings.test
        timings.monitorInterval = .seconds(5)
        let mount = rig.makeMount(timings: timings)
        await mount.start()
        await rig.clock.waitForSleepers(1)
        rig.runner.ejectBehindOurBack(point)
        rig.clock.advance(by: .seconds(5))
        #expect(await eventually { mount.status.state == .off })
        #expect(mount.status.notice == "The drive was ejected.")
        #expect(rig.log.entries.contains { $0.hasPrefix("server.stop") })
        #expect(!rig.log.entries.contains { $0.hasPrefix("umount") })
        #expect(rig.store.saved.isEmpty)
    }

    @Test func aVolumeThatIsStillThereIsLeftAloneByTheMonitor() async {
        let rig = DriveRig()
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

    @Test func theThumbnailMarkerIsOnlyMadeWhenAsked() async {
        let plain = DriveRig()
        await plain.makeMount().start()
        #expect(plain.folders.markers.isEmpty)

        let skipping = DriveRig()
        await skipping.makeMount(settings: DriveSettings(thumbnails: .skip)).start()
        #expect(skipping.folders.markers == ["\(point)/.ql_disablethumbnails"])
    }
}

@Suite(.timeLimit(.minutes(2)))
struct DriveMountFailureTests {
    @Test func aServerThatDoesNotStartMountsNothing() async {
        let rig = DriveRig()
        rig.backend.configureServers(startFails: true)
        let mount = rig.makeMount()
        let state = await mount.start()
        guard case .failed(let reason) = state else { Issue.record("not failed: \(state)"); return }
        #expect(reason.contains("file server"))
        let log = rig.log.entries
        #expect(index(log, "mount_nfs") == nil)
        #expect(index(log, "registry.save") == nil)
        #expect(index(log, "server.stop") != nil)
        #expect(index(log, "fs.release") != nil)
    }

    @Test func aFolderThatHasThingsInItIsNotMountedOn() async {
        let rig = DriveRig()
        rig.folders.set(point, .occupied)
        let mount = rig.makeMount()
        guard case .failed(let reason) = await mount.start() else { Issue.record("did not fail"); return }
        #expect(reason.contains(point))
        let log = rig.log.entries
        #expect(index(log, "mount_nfs") == nil)
        #expect(index(log, "mkdir") == nil)
        #expect(index(log, "rmdir") == nil)   // not ours to remove
        #expect(index(log, "server.stop") != nil)
        #expect(rig.folders.state(of: point) == .occupied)
    }

    @Test func anEmptyFolderOfTheUsersIsMountedOnAndKept() async {
        let rig = DriveRig()
        rig.folders.set(point, .emptyFolder)
        let mount = rig.makeMount()
        await mount.start()
        #expect(rig.store.saved.first?.createdFolder == false)
        await mount.stop()
        #expect(rig.folders.exists(point))
        #expect(index(rig.log.entries, "rmdir") == nil)
    }

    @Test func aMountThatCannotBeRecordedIsNotMade() async {
        let rig = DriveRig()
        rig.store.failsToSave = true
        let mount = rig.makeMount()
        guard case .failed(let reason) = await mount.start() else { Issue.record("did not fail"); return }
        #expect(reason.contains("will not mount"))
        let log = rig.log.entries
        #expect(index(log, "mount_nfs") == nil)
        #expect(index(log, "server.stop") != nil)
        #expect(log.contains("rmdir \(point)"))
    }

    @Test func aFailedMountNfsTearsTheServerDownWithoutUnmounting() async {
        let rig = DriveRig()
        rig.runner.mode = .fail("mount_nfs: can't mount / from 127.0.0.1 onto \(point): Operation not permitted")
        let mount = rig.makeMount()
        guard case .failed(let reason) = await mount.start() else { Issue.record("did not fail"); return }
        #expect(reason.contains("Operation not permitted"))
        let log = rig.log.entries
        #expect(index(log, "umount") == nil && index(log, "diskutil") == nil)
        #expect(inOrder(log, ["mount_nfs", "registry.save", "server.stop"]))
        #expect(rig.store.saved.isEmpty)
        #expect(rig.watchdog.lastWatched == [])
        #expect(log.contains("rmdir \(point)"))
        #expect(mount.status.state == .failed(reason))
    }

    @Test func aMountThatNeverShowsUpIsNotReportedAsMounted() async {
        let rig = DriveRig()
        rig.runner.mode = .invisible
        let mount = rig.makeMount()
        guard case .failed(let reason) = await mount.start() else { Issue.record("did not fail"); return }
        #expect(reason.contains("does not show up"))
        let log = rig.log.entries
        #expect(index(log, "umount") == nil)
        #expect(index(log, "server.stop") != nil)
        #expect(rig.store.saved.isEmpty)
    }

    @Test func aMountFromAnotherPortIsUnmountedBeforeTheServerStops() async {
        let rig = DriveRig()
        rig.runner.mode = .otherPort(9)
        let mount = rig.makeMount()
        guard case .failed(let reason) = await mount.start() else { Issue.record("did not fail"); return }
        #expect(reason.contains("port 9"))
        #expect(inOrder(rig.log.entries, ["mount_nfs", "umount \(point)", "server.stop"]))
        #expect(!rig.runner.isMounted(point))
    }

    @Test func aMountOfUnknownPortIsNotTrusted() async {
        let rig = DriveRig()
        rig.runner.hidePort(of: point)
        let mount = rig.makeMount()
        guard case .failed = await mount.start() else { Issue.record("did not fail"); return }
        #expect(inOrder(rig.log.entries, ["mount_nfs", "umount \(point)", "server.stop"]))
    }

    @Test func aMountThatCannotBeUndoneKeepsItsServer() async {
        let rig = DriveRig()
        rig.runner.mode = .otherPort(9)
        rig.runner.effective = []
        let mount = rig.makeMount()
        #expect(await mount.start() == .mounted(folder(point)))
        #expect(mount.status.notice == DriveMount.busyNotice)
        #expect(index(rig.log.entries, "server.stop") == nil)
        #expect(rig.store.saved.count == 1)
    }

    @Test func aMountNfsThatNeverAnswersIsGivenUpOnAndRemembered() async {
        let rig = DriveRig()
        rig.runner.mode = .wedge
        let mount = rig.makeMount()
        let start = Task { await mount.start() }
        await rig.clock.waitForSleepers(1)
        #expect(await eventually { rig.log.entries.contains { $0.hasPrefix("mount_nfs") } })
        await rig.clock.waitForSleepers(1)
        rig.clock.advance(by: .seconds(61))
        let state = await start.value
        guard case .failed(let reason) = state else { Issue.record("not failed: \(state)"); return }
        #expect(reason.contains("mount_nfs"))
        #expect(index(rig.log.entries, "server.stop") != nil)
        // it may still complete later: the mount point stays in the registry and under the watchdog
        #expect(rig.store.saved.map(\.mountPoint) == [point])
        #expect(rig.watchdog.lastWatched == [point])
    }

    @Test func aServerThatNeverStartsIsGivenUpOn() async {
        let rig = DriveRig()
        rig.backend.configureServers(startHangs: true)
        let mount = rig.makeMount()
        let start = Task { await mount.start() }
        await rig.clock.waitForSleepers(1)
        rig.clock.advance(by: .seconds(21))
        guard case .failed(let reason) = await start.value else { Issue.record("did not fail"); return }
        #expect(reason.contains("file server"))
        #expect(index(rig.log.entries, "mount_nfs") == nil)
        #expect(rig.store.saved.isEmpty)
    }
}

@Suite(.timeLimit(.minutes(2)))
struct DriveMountConcurrencyTests {
    @Test func startingTwiceMountsOnce() async {
        let rig = DriveRig()
        let mount = rig.makeMount()
        async let first = mount.start()
        async let second = mount.start()
        async let third = mount.start()
        let states = await [first, second, third]
        #expect(states.allSatisfy { $0 == .mounted(folder(point)) })
        #expect(rig.log.count { $0.hasPrefix("mount_nfs") } == 1)
        #expect(rig.log.count { $0.hasPrefix("server.start") } == 1)
        #expect(rig.log.count { $0.hasPrefix("fs.acquire") } == 1)
        #expect(await mount.start() == .mounted(folder(point)))
        #expect(rig.log.count { $0.hasPrefix("mount_nfs") } == 1)
    }

    @Test func stoppingTwiceUnmountsOnce() async {
        let rig = DriveRig()
        let mount = rig.makeMount()
        await mount.start()
        async let first = mount.stop()
        async let second = mount.stop()
        async let third = mount.stop()
        let states = await [first, second, third]
        #expect(states.allSatisfy { $0 == .off })
        #expect(rig.log.count { $0.hasPrefix("umount") } == 1)
        #expect(rig.log.count { $0.hasPrefix("server.stop") } == 1)
        #expect(await mount.stop() == .off)
        #expect(rig.log.count { $0.hasPrefix("server.stop") } == 1)
    }

    @Test func stoppingADriveThatIsOffDoesNothing() async {
        let rig = DriveRig()
        let mount = rig.makeMount()
        #expect(await mount.stop() == .off)
        #expect(rig.log.entries.isEmpty)
    }

    @Test func aDriveCanBeMountedAgainAfterItWasStopped() async {
        let rig = DriveRig()
        let mount = rig.makeMount()
        await mount.start()
        await mount.stop()
        #expect(await mount.start() == .mounted(folder(point)))
        #expect(rig.backend.servers.count == 2)
        #expect(rig.runner.isMounted(point))
        await mount.stop()
        #expect(rig.runner.mountedPoints.isEmpty)
    }

    @Test func aDriveCanBeMountedAgainAfterItFailed() async {
        let rig = DriveRig()
        rig.runner.mode = .fail("no")
        let mount = rig.makeMount()
        guard case .failed = await mount.start() else { Issue.record("did not fail"); return }
        rig.runner.mode = .ok
        #expect(await mount.start() == .mounted(folder(point)))
    }

    @Test func stoppingWhileItStartsUndoesTheStart() async {
        let rig = DriveRig()
        rig.runner.mode = .hang
        let mount = rig.makeMount()
        let start = Task { await mount.start() }
        #expect(await eventually { rig.log.entries.contains { $0.hasPrefix("mount_nfs") } })
        #expect(await mount.stop() == .off)
        #expect(await start.value == .off)
        #expect(index(rig.log.entries, "server.stop") != nil)
        #expect(rig.store.saved.isEmpty)
        #expect(!rig.runner.isMounted(point))
    }

    @Test func aCancelledStartIsUndone() async {
        let rig = DriveRig()
        rig.runner.mode = .hang
        let mount = rig.makeMount()
        let start = Task { await mount.start() }
        #expect(await eventually { rig.log.entries.contains { $0.hasPrefix("mount_nfs") } })
        start.cancel()
        #expect(await start.value == .off)
        let log = rig.log.entries
        #expect(index(log, "server.stop") != nil)
        #expect(index(log, "fs.release") != nil)
        #expect(log.contains("rmdir \(point)"))
        #expect(rig.store.saved.isEmpty)
        #expect(rig.watchdog.lastWatched == [])
    }

    @Test func aStartThatIsCancelledBeforeItBeginsMountsNothing() async {
        let rig = DriveRig()
        let mount = rig.makeMount()
        let start = Task { () -> DriveState in
            withUnsafeCurrentTask { $0?.cancel() }
            return await mount.start()
        }
        #expect(await start.value == .off)
        #expect(index(rig.log.entries, "mount_nfs") == nil)
        #expect(rig.runner.mountedPoints.isEmpty)
        #expect(rig.log.entries.contains { $0.hasPrefix("fs.release") })
    }

    @Test func aMountThatCompletedAfterTheCancellationIsUnmountedBeforeTheServerStops() async {
        let rig = DriveRig()
        let mount = rig.makeMount()
        let handle = Mutex<Task<DriveState, Never>?>(nil)
        rig.runner.afterMount = { handle.withLock { $0 }?.cancel() }
        let start = Task { () -> DriveState in
            while handle.withLock({ $0 }) == nil { await Task.yield() }
            return await mount.start()
        }
        handle.withLock { $0 = start }
        #expect(await start.value == .off)
        let log = rig.log.entries
        #expect(inOrder(log, ["mount_nfs", "umount \(point)", "server.stop"]), "\(log)")
        #expect(rig.runner.mountedPoints.isEmpty)
        #expect(rig.store.saved.isEmpty)
    }

    @Test func aCallerThatIsCancelledDoesNotCutTheStopShort() async {
        let rig = DriveRig()
        let mount = rig.makeMount()
        await mount.start()
        let stop = Task { await mount.stop() }
        stop.cancel()
        #expect(await stop.value == .off)
        #expect(inOrder(rig.log.entries, ["umount", "server.stop"]))
    }
}

@Suite(.timeLimit(.minutes(2)))
struct DriveMountTimeoutTests {
    @Test func anUnmountThatHangsGivesWayToTheNextWay() async {
        let rig = DriveRig()
        let mount = rig.makeMount()
        await mount.start()
        rig.runner.hangingUnmounts = [.plain]
        rig.runner.effective = [.force]
        let stop = Task { await mount.stop(reason: .forced) }
        await rig.clock.waitForSleepers(1)
        #expect(await eventually { rig.log.contains("umount \(point)") })
        await rig.clock.waitForSleepers(1)
        rig.clock.advance(by: .seconds(41))
        #expect(await stop.value == .off)
        #expect(inOrder(rig.log.entries, ["umount \(point)", "umount -f \(point)", "server.stop"]))
    }

    @Test func unmountsThatAllHangLeaveTheDriveMountedWithItsServer() async {
        let rig = DriveRig()
        let mount = rig.makeMount()
        await mount.start()
        rig.runner.hangingUnmounts = [.plain, .force, .diskutil]
        rig.runner.effective = []
        let stop = Task { await mount.stop(reason: .forced) }
        for expected in ["umount \(point)", "umount -f \(point)", "diskutil unmount force \(point)"] {
            #expect(await eventually { rig.log.contains(expected) })
            await rig.clock.waitForSleepers(1)
            rig.clock.advance(by: .seconds(41))
        }
        #expect(await stop.value == .mounted(folder(point)))
        #expect(mount.status.notice == DriveMount.busyNotice)
        #expect(index(rig.log.entries, "server.stop") == nil)
    }

    @Test func aFlushThatHangsDoesNotHoldTheUnmount() async {
        let rig = DriveRig()
        let mount = rig.makeMount()
        await mount.start()
        rig.backend.servers[0].flushHangs = true
        let stop = Task { await mount.stop() }
        await rig.clock.waitForSleepers(1)
        rig.clock.advance(by: .seconds(31))
        #expect(await stop.value == .off)
        #expect(inOrder(rig.log.entries, ["server.flush", "umount \(point)", "server.stop"]))
    }
}

@Suite(.timeLimit(.minutes(1)))
struct DriveTimeoutTests {
    @Test func aValueComesBack() async throws {
        let clock = FakeDriveClock()
        let value = try await DriveTimeout.run(.seconds(10), clock: clock, "x") { 7 }
        #expect(value == 7)
        #expect(clock.sleeperCount == 0)
    }

    @Test func anErrorComesBack() async {
        let clock = FakeDriveClock()
        await #expect(throws: DriveMountError.mountFailed("no")) {
            try await DriveTimeout.run(.seconds(10), clock: clock, "x") { () -> Int in throw DriveMountError.mountFailed("no") }
        }
    }

    @Test func anOperationThatIgnoresCancellationIsGivenUpOn() async {
        let clock = FakeDriveClock()
        let task = Task {
            try await DriveTimeout.run(.seconds(10), clock: clock, "the thing") {
                await withUnsafeContinuation { (_: UnsafeContinuation<Void, Never>) in }
            }
        }
        await clock.waitForSleepers(1)
        clock.advance(by: .seconds(11))
        guard case .failure(let error) = await task.result else { Issue.record("did not fail"); return }
        #expect(error as? DriveMountError == .timedOut("the thing"))
    }

    @Test func aCallerThatIsCancelledStillGetsAnAnswer() async {
        let clock = FakeDriveClock()
        let task = Task {
            try await DriveTimeout.run(.seconds(10), clock: clock, "x") { try await Task.sleep(for: .seconds(3600)) }
        }
        await clock.waitForSleepers(1)
        task.cancel()
        let result = await task.result
        #expect(throws: CancellationError.self) { try result.get() }
    }
}
