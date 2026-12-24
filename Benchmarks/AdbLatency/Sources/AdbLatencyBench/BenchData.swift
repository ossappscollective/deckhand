import Foundation

/// The files every run needs on the device: 200 named files in one folder (listing), a 64 KiB file (small reads)
/// and a 64 MiB one (ranged reads and throughput). Idempotent, so a repeat run costs one shell call.
enum BenchData {
    static let root = "/sdcard/deckhand-bench"
    static let filesFolder = root + "/files"
    static let smallFile = root + "/small.bin"
    static let bigFile = root + "/big.bin"
    static let fileCount = 200
    static let bigBytes = 64 * 1024 * 1024
    static let smallBytes = 64 * 1024

    static func ensure(on adb: AdbCli, serial: String) throws {
        let script = """
        D=\(root)
        mkdir -p $D/files
        S=$(stat -c %s $D/big.bin 2>/dev/null || echo 0)
        [ "$S" = "\(bigBytes)" ] || dd if=/dev/urandom of=$D/big.bin bs=1048576 count=64 status=none
        S=$(stat -c %s $D/small.bin 2>/dev/null || echo 0)
        [ "$S" = "\(smallBytes)" ] || dd if=/dev/urandom of=$D/small.bin bs=1024 count=64 status=none
        cd $D/files || exit 1
        i=1
        while [ $i -le \(fileCount) ]; do
            [ -f f$i ] || dd if=/dev/urandom of=f$i bs=1024 count=1 status=none
            i=$((i + 1))
        done
        ls | wc -l
        """
        let listing = try adb.shell(serial: serial, script).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let count = Int(listing), count >= fileCount else {
            throw CliError(message: "could not prepare the test data on \(serial): \(listing.isEmpty ? "no answer from the device" : listing)")
        }
    }

    static func clean(on adb: AdbCli, serial: String) throws {
        _ = try adb.shell(serial: serial, "rm -rf \(root)")
    }
}
