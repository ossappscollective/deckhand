import Foundation

struct BenchOptions {
    var serial: String
    var label: String?
    var rttMs: Double = 0
    var bwMiBps: Double?
    var out: URL?
}

/// One pass of the benchmark against one transport. The sync operations ride one connection, as a mount server's
/// would; the ranged reads compare three ways to fetch a window out of a big file; and the CLI operations (skipped
/// on simulated runs, where no real link is in the way) price what shelling out to adb costs.
func runBench(_ options: BenchOptions) throws -> RunResult {
    guard let adbPath = AdbCli.locate() else { throw CliError(message: AdbCli.notFound) }
    let adb = AdbCli(path: adbPath)
    let adbVersion = ((try? adb.version()) ?? "?").trimmingCharacters(in: .whitespacesAndNewlines)
    guard let attached = try adb.devices().first(where: { $0.serial == options.serial }) else {
        throw CliError(message: "\(options.serial) is not attached. See `AdbLatencyBench devices`.")
    }
    guard attached.state == "device" else { throw CliError(message: "\(options.serial) is attached but \(attached.state)") }
    let model = try adb.shell(serial: options.serial, "getprop ro.product.model").trimmingCharacters(in: .whitespacesAndNewlines)
    let transport = options.serial.hasPrefix("emulator-") ? "emulator" : (options.serial.contains(":") ? "tcp" : "usb")
    try BenchData.ensure(on: adb, serial: options.serial)

    let simulated = (options.rttMs > 0 || options.bwMiBps != nil)
        ? Simulation(rttMs: options.rttMs, bwMiBps: options.bwMiBps) : nil
    let label = options.label ?? "\(model) \(transport)"
    let client = AdbSyncClient(serial: options.serial)
    client.simulatedRTTms = options.rttMs
    client.simulatedMiBPerSecond = options.bwMiBps ?? .infinity

    let file1 = BenchData.filesFolder + "/f1"
    let missing = BenchData.root + "/not-there"
    var operations: [OpResult] = []

    /// Best effort per operation: a link that dies mid-run (Wi-Fi adb under sustained load) costs the operations
    /// that needed it, not the whole run. The error is recorded, the connection is brought back if it can be,
    /// and what survived still lands in the json.
    func record(_ name: String, unit: String, note: String, reps: Int,
                convert: (Double) -> Double = { $0 }, _ body: () throws -> Void) {
        do {
            operations.append(try measured(name, unit: unit, note: note, reps: reps, convert: convert, body))
        } catch {
            operations.append(OpResult(name: name, unit: unit, note: note, samples: [],
                                       error: error.localizedDescription))
            print(" failed: \(error.localizedDescription)")
            try? client.connect()
        }
    }

    // cold: a fresh connection each round, what a mount server pays when it has none pooled
    record("connect+stat", unit: "ms",
           note: "a fresh sync connection (transport handshake) and one stat", reps: 20) {
        let fresh = AdbSyncClient(serial: options.serial)
        fresh.simulatedRTTms = options.rttMs
        fresh.simulatedMiBPerSecond = options.bwMiBps ?? .infinity
        defer { fresh.close() }
        try fresh.connect()
        _ = try fresh.stat(file1)
    }

    // warm: most of what Finder does rides this one connection
    do {
        try client.connect()
        _ = try client.stat(file1)   // one untimed round to wake the service
    } catch {
        print("warning: no pooled connection — the rest may fail: \(error.localizedDescription)")
    }

    record("stat", unit: "µs",
           note: "STAT of an existing file, warm connection", reps: 300, convert: { $0 * 1000 }) {
        _ = try client.stat(file1)
    }
    record("stat-miss", unit: "µs",
           note: "STAT of a path that is not there, warm connection", reps: 100, convert: { $0 * 1000 }) {
        do { _ = try client.stat(missing) } catch SyncError.device { }
    }
    record("readdir-200", unit: "ms",
           note: "LIST of the folder with 200 files, warm connection", reps: 50) {
        let entries = try client.list(BenchData.filesFolder)
        guard entries.count == BenchData.fileCount else { throw CliError(message: "listed \(entries.count) of \(BenchData.fileCount) files") }
    }
    record("read-64kb", unit: "ms",
           note: "RECV of the 64 KiB file, whole", reps: 30) {
        let size = try client.recv(BenchData.smallFile)
        guard size == UInt64(BenchData.smallBytes) else { throw CliError(message: "read \(size) bytes, expected \(BenchData.smallBytes)") }
    }
    record("throughput-recv", unit: "MiB/s",
           note: "RECV of the whole 64 MiB file, one connection", reps: 3, convert: { 64 / max($0 / 1000, 0.0001) }) {
        let size = try client.recv(BenchData.bigFile)
        guard size == UInt64(BenchData.bigBytes) else { throw CliError(message: "read \(size) bytes, expected \(BenchData.bigBytes)") }
    }
    record("finder-open-200", unit: "ms",
           note: "a Finder folder open: LIST of 200 names, then a stat of each name (a mount that does not trust the LIST's sizes)", reps: 3) {
        let entries = try client.list(BenchData.filesFolder)
        for entry in entries { _ = try client.stat(BenchData.filesFolder + "/" + entry.name) }
    }

    // the ranged reads, the decision QuickLook turns on: the same 64 KiB window at 32 MiB of the 64 MiB file, three ways
    record("range-recv-discard", unit: "ms",
           note: "stream RECV from byte 0, throw the bytes away, drop the connection once the window is had", reps: 10) {
        let bytes = try client.recvRangeNaive(path: BenchData.bigFile, offset: 32 * 1024 * 1024, length: 64 * 1024)
        guard bytes.count == 64 * 1024 else { throw CliError(message: "got \(bytes.count) bytes of the window") }
    }
    record("range-exec-socket", unit: "ms",
           note: "exec dd through the adb server socket: one device-side process, no adb CLI", reps: 20) {
        let output = try client.execRaw("dd if=\(BenchData.bigFile) bs=4096 skip=8192 count=16 status=none")
        guard output.count == 64 * 1024 else { throw CliError(message: "dd answered \(output.count) bytes") }
    }
    var shuffler = SplitMix64(seed: 0x5EED_CAFE_F00D)
    let offsets = (0..<20).map { _ in shuffler.next() % 256 * 262_144 }
    record("quicklook-scrub", unit: "s",
           note: "a video scrub: 20 reads of 256 KiB at spread offsets of the 64 MiB file, exec dd", reps: 3, convert: { $0 / 1000 }) {
        for offset in offsets {
            let output = try client.execRaw("dd if=\(BenchData.bigFile) bs=4096 skip=\(offset / 4096) count=64 status=none")
            guard output.count == 256 * 1024 else { throw CliError(message: "dd answered \(output.count) bytes at \(offset)") }
        }
    }

    // the reference numbers that shell out: only worth paying for on a real link
    if simulated == nil {
        record("spawn-cli", unit: "ms",
               note: "one whole adb CLI process (exec-out true): the floor of any design that shells out", reps: 20) {
            _ = try adb.run(serial: options.serial, ["exec-out", "true"])
        }
        record("range-exec-cli", unit: "ms",
               note: "the same ranged read, but shelling out to adb exec-out", reps: 20) {
            let (output, _) = try adb.run(serial: options.serial, ["exec-out", "dd", "if=\(BenchData.bigFile)",
                                                                   "bs=4096", "skip=8192", "count=16", "status=none"])
            guard output.count == 64 * 1024 else { throw CliError(message: "adb answered \(output.count) bytes") }
        }
        record("throughput-pull", unit: "MiB/s",
               note: "adb pull of the whole 64 MiB file, the CLI reference", reps: 3, convert: { 64 / max($0 / 1000, 0.0001) }) {
            let target = FileManager.default.temporaryDirectory
                .appendingPathComponent("deckhand-bench-\(UUID().uuidString).bin")
            _ = try adb.run(serial: options.serial, ["pull", BenchData.bigFile, target.path])
            try? FileManager.default.removeItem(at: target)
        }
    }
    client.close()

    let run = RunResult(label: label, serial: options.serial, transport: transport, deviceModel: model,
                        simulated: simulated, started: ISO8601DateFormatter().string(from: Date()),
                        host: Host.description, adbVersion: adbVersion, ops: operations)
    if let out = options.out {
        try FileManager.default.createDirectory(at: out.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(run).write(to: out)
    }
    return run
}

/// Times `body` `reps` times, in milliseconds, shapes the samples into the operation's unit, and prints the
/// result as it lands: a slow run (Wi-Fi adb) then shows how far it got even if a later operation fails.
private func measured(_ name: String, unit: String, note: String, reps: Int,
                      convert: (Double) -> Double = { $0 }, _ body: () throws -> Void) throws -> OpResult {
    print("\(name.padding(toLength: 22, withPad: " ", startingAt: 0))", terminator: "")
    fflush(stdout)
    var milliseconds: [Double] = []
    for _ in 0..<reps {
        let start = monotonicNs()
        try body()
        milliseconds.append(Double(monotonicNs() - start) / 1_000_000)
    }
    let samples = milliseconds.map(convert)
    let result = OpResult(name: name, unit: unit, note: note, samples: samples)
    print(" p50 \(Report.value(result.summary.p50, unit: unit))  p95 \(Report.value(result.summary.p95, unit: unit))")
    return result
}
