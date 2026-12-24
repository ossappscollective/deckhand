import DeckhandCore
import DriveAdb
import Foundation

// usage: DriveLive <adb serial> <device name>
// Clean path only: mount, look, copy a small file in and back, compare, remove, eject. It never stops the server under a mount
// (the service unmounts first), and nothing is killed while the volume is in use.

setvbuf(stdout, nil, _IOLBF, 0)
let arguments = CommandLine.arguments
guard arguments.count >= 3 else { print("usage: DriveLive <serial> <name>"); exit(2) }
let serial = arguments[1], name = arguments[2]

@discardableResult
func sh(_ command: String) -> (status: Int32, output: String) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/zsh")
    process.arguments = ["-c", command]
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    try? process.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (process.terminationStatus, String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
}

func nfsMounts() -> String { sh("mount | grep -E '127\\.0\\.0\\.1.*nfs' || true").output }
@MainActor func step(_ text: String) { print("\n== \(text)") }

var failures = 0
@MainActor func check(_ ok: Bool, _ text: String) { print(ok ? "  ok   \(text)" : "  FAIL \(text)"); if !ok { failures += 1 } }

let service = DriveMountService(backend: NFSDriveBackend(adbOptions: {
    var options = AdbOptions()
    options.startServer = {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/Volumes/dev/Users/mguillon/Library/Android/sdk/platform-tools/adb")
        process.arguments = ["start-server"]
        try? process.run()
        process.waitUntilExit()
    }
    return options
}))

step("before")
print("nfs loopback mounts: \(nfsMounts().isEmpty ? "none" : nfsMounts())")
let cleaned = await service.cleanUpStaleMounts()
print("stale cleanup: unmounted \(cleaned.unmounted), removed \(cleaned.removedFolders), skipped \(cleaned.skipped), busy \(cleaned.busy)")

step("mount \(serial) as \"\(name)\"")
let started = ContinuousClock.now
let status = await service.mount(DriveDevice(serial: serial, name: name))
print("status: \(status)  (\(ContinuousClock.now - started))")
guard case .mounted(let mountPoint) = status.drive else {
    print("NOT MOUNTED: \(status.driveNotice ?? "-")")
    exit(1)
}
let mp = mountPoint.path
print("mount line: \(nfsMounts())")
check(nfsMounts().contains(mp), "mount table lists \(mp)")

// Finder (and the sidebar) call a network volume by the last component of its mount source, `127.0.0.1:/<token>/<device name>`: the name
// that macOS gives the volume must be the device's, whatever the folder it is mounted on is called.
step("what the volume is called")
let sourceLine = nfsMounts().split(separator: "\n").map(String.init).first { $0.contains(" on \(mp) ") || $0.contains(" on \(mp)\u{0}") } ?? "(none)"
print("mount table: \(sourceLine)")
let names = try? URL(fileURLWithPath: mp, isDirectory: true).resourceValues(forKeys: [.volumeNameKey, .volumeLocalizedNameKey])
print("volumeNameKey: \(names?.volumeName.map { "\"\($0)\"" } ?? "nil")")
print("volumeLocalizedNameKey: \(names?.volumeLocalizedName.map { "\"\($0)\"" } ?? "nil")")
check(names?.volumeLocalizedName == name, "the volume's localized name is the device name \"\(name)\"")
check(sourceLine.hasPrefix("127.0.0.1:/") && sourceLine.contains("/\(name) on "), "the mount source ends with the device name")

@MainActor func work() {
    step("look")
    let top = sh("/bin/ls -la '\(mp)' | head -30")
    print(top.output)
    check(top.status == 0, "ls of the volume works")
    check(sh("/bin/ls '\(mp)'").output.contains("Download"), "Download is listed (a real phone/emulator folder)")
    let st = sh("stat -f '%Su %Sp %z' '\(mp)'")
    print("stat root: \(st.output)")
    let df = sh("df -h '\(mp)' | tail -1")
    print("df: \(df.output)")

    step("write, read back, compare (1 MiB, then 3 small files)")
    let dir = "\(mp)/Download/deckhand-drive-test"
    check(sh("mkdir -p '\(dir)'").status == 0, "mkdir on the device through the drive")
    let local = "/Volumes/dev/macos/dh-replay/live-drive"
    sh("mkdir -p '\(local)' && head -c 1048576 /dev/urandom > '\(local)/a.bin' && for i in 1 2 3; do echo \"file $i é ü 日本\" > \"\(local)/small$i name.txt\"; done")
    check(sh("cp '\(local)/a.bin' '\(dir)/a.bin'").status == 0, "cp 1 MiB in")
    check(sh("cp \(local)/small*.txt '\(dir)/'").status == 0, "cp 3 small files in")
    let t0 = ContinuousClock.now
    check(sh("sync; cmp '\(local)/a.bin' '\(dir)/a.bin'").status == 0, "1 MiB reads back identical")
    print("  read-back took \(ContinuousClock.now - t0)")
    check(sh("cmp '\(local)/small1 name.txt' '\(dir)/small1 name.txt'").status == 0, "small file with spaces and unicode identical")
    print(sh("/bin/ls -la '\(dir)'").output)

    step("on the device itself (adb), to be sure it really arrived")
    let onDevice = sh("adb -s \(serial) shell 'ls -la /sdcard/Download/deckhand-drive-test; md5sum /sdcard/Download/deckhand-drive-test/a.bin'").output
    print(onDevice)
    let localMD5 = sh("md5 -q '\(local)/a.bin'").output
    check(onDevice.contains(localMD5), "device md5 equals the local file's")

    step("rename, delete")
    check(sh("mv '\(dir)/a.bin' '\(dir)/b.bin' && test -f '\(dir)/b.bin' && ! test -e '\(dir)/a.bin'").status == 0, "rename")
    check(sh("rm '\(dir)'/*.txt '\(dir)/b.bin' && rmdir '\(dir)'").status == 0, "remove files and the folder")
    check(sh("adb -s \(serial) shell 'test -e /sdcard/Download/deckhand-drive-test && echo there || echo gone'").output.contains("gone"), "gone on the device too")
    sh("rm -rf '\(local)'")
}

@MainActor func perf(_ mp: String) {
    func timed(_ text: String, _ command: String) {
        let t0 = ContinuousClock.now
        let r = sh(command)
        let d = ContinuousClock.now - t0
        print("  \(text): \(d)  [exit \(r.status)] \(r.output.split(separator: "\n").last.map(String.init) ?? "")")
    }
    step("perf")
    let local = "/Volumes/dev/macos/dh-replay/live-drive-perf"
    let dir = "\(mp)/Download/deckhand-drive-test"
    sh("mkdir -p '\(local)/thumbs' '\(dir)' && head -c 67108864 /dev/urandom > '\(local)/big.bin'")
    timed("write 64 MiB (cp, then sync)", "cp '\(local)/big.bin' '\(dir)/big.bin' && sync")
    timed("read 64 MiB back + cmp", "cmp '\(local)/big.bin' '\(dir)/big.bin'")
    timed("read 64 MiB again (cached?)", "cat '\(dir)/big.bin' > /dev/null")
    timed("tail 4 KiB of the file (ranged read)", "tail -c 4096 '\(dir)/big.bin' | wc -c")
    timed("dd 1 MiB from the middle", "dd if='\(dir)/big.bin' bs=1048576 skip=30 count=1 2>&1 >/dev/null | tail -1")
    sh("rm -f '\(dir)/big.bin'")
    timed("ls -l of the root (cold)", "/bin/ls -l '\(mp)' | wc -l")
    timed("ls -l of the root (warm)", "/bin/ls -l '\(mp)' | wc -l")
    timed("find the whole volume, count", "find '\(mp)' 2>/dev/null | wc -l")
    timed("stat storm: 3x ls -lR of the volume", "for i in 1 2 3; do /bin/ls -lR '\(mp)' > /dev/null 2>&1; done")
    step("quicklook thumbnails of real images on the volume")
    let images = sh("find '\(mp)' \\( -iname '*.jpg' -o -iname '*.jpeg' -o -iname '*.png' \\) -size +20k 2>/dev/null | head -8").output
    for image in images.split(separator: "\n") {
        timed("qlmanage -t \(image.split(separator: "/").last ?? "")", "qlmanage -t -s 256 -o '\(local)/thumbs' '\(image)' 2>&1 | tail -1")
    }
    if images.isEmpty { print("  (no images on this device)") }
    sh("rm -rf '\(local)'; rmdir '\(dir)' 2>/dev/null")
}
work()
if arguments.count > 3 && arguments[3] == "perf" { perf(mp) }

step("what Finder says")
print(sh("osascript -e 'tell application \"Finder\" to get name of every disk' 2>&1").output)

step("eject")
let ejectStart = ContinuousClock.now
let ended = await service.unmount(serial: serial)
print("status after eject: \(ended)  (\(ContinuousClock.now - ejectStart))")
check(ended.drive == .off, "drive is off")
check(nfsMounts().isEmpty, "no loopback nfs mount left: \(nfsMounts())")
check(!FileManager.default.fileExists(atPath: mp), "mount point folder removed")
print("\n\(failures == 0 ? "ALL OK" : "\(failures) FAILED")")
exit(failures == 0 ? 0 : 1)
