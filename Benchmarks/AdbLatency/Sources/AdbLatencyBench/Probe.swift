import Foundation

/// The smoke test: checks the sync client's idea of `STAT`, `LIST` and `RECV` against what `adb shell stat` says,
/// and that a second `LIST` on the same connection works — the pooled numbers depend on the protocol staying in
/// step after `DONE`.
func probe(serial: String) throws {
    guard let adbPath = AdbCli.locate() else { throw CliError(message: AdbCli.notFound) }
    let adb = AdbCli(path: adbPath)
    print(try adb.version().trimmingCharacters(in: .whitespacesAndNewlines))
    for device in try adb.devices() { print("\(device.serial)\t\(device.state)\t\(device.description)") }
    try BenchData.ensure(on: adb, serial: serial)

    let client = AdbSyncClient(serial: serial)
    try client.connect()
    let file = BenchData.filesFolder + "/f1"

    let stat = try client.stat(file)
    print("sync STAT:   mode 0o\(String(stat.mode, radix: 8))  size \(stat.size)  mtime \(stat.mtime)")
    let shell = try adb.shell(serial: serial, "stat -c '%f %s %Y' \(file)").trimmingCharacters(in: .whitespacesAndNewlines)
    print("shell stat: \(shell)")
    let fields = shell.split(separator: " ").map(String.init)
    guard fields.count == 3, UInt32(fields[0], radix: 16) == stat.mode,
          UInt64(fields[1]) == stat.size, UInt32(fields[2]) == stat.mtime else {
        throw CliError(message: "STAT does not match the shell's stat — the framing guess needs fixing")
    }
    print("STAT matches the shell ✓")

    let entries = try client.list(BenchData.filesFolder)
    print("sync LIST: \(entries.count) entries; first: \(entries.first?.name ?? "?")")
    let shellCount = try adb.shell(serial: serial, "ls \(BenchData.filesFolder) | wc -l").trimmingCharacters(in: .whitespacesAndNewlines)
    guard Int(shellCount) == entries.count else {
        throw CliError(message: "LIST counted \(entries.count), the shell counted \(shellCount)")
    }
    print("LIST matches the shell's count ✓")
    let again = try client.list(BenchData.filesFolder)
    guard again.count == entries.count else {
        throw CliError(message: "the second LIST on the same connection is out of step")
    }
    print("second LIST on the same connection ✓")

    let size = try client.recv(BenchData.smallFile)
    guard size == UInt64(BenchData.smallBytes) else { throw CliError(message: "RECV moved \(size) bytes") }
    print("RECV of the 64 KiB file ✓")

    let window = try client.recvRangeNaive(path: BenchData.bigFile, offset: 32 * 1024 * 1024, length: 64 * 1024)
    guard window.count == 64 * 1024 else { throw CliError(message: "the naive window is \(window.count) bytes") }
    print("ranged RECV window ✓")

    let dd = try client.execRaw("dd if=\(BenchData.bigFile) bs=4096 skip=8192 count=16 status=none")
    guard dd.count == 64 * 1024 else { throw CliError(message: "exec dd answered \(dd.count) bytes") }
    print("exec dd window ✓")

    do {
        try client.connect()   // the naive window read drops the connection; bring one back
        let missing = try client.stat(BenchData.root + "/not-there")
        print("STAT of a missing path answers zeros (mode 0o\(String(missing.mode, radix: 8)))")
    } catch let error as SyncError {
        print("STAT of a missing path answers FAIL: \(error.localizedDescription)")
    }
    client.close()
    print("probe passed")
}
