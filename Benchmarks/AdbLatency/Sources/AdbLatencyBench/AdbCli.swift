import Foundation

struct CliError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// The `adb` command line: for the reference numbers that shell out — the price of a naive mount server that
/// spawns an `adb pull` per file — and for the test data. The sync protocol itself never needs it.
struct AdbCli {
    static let notFound = "No adb found: set DECKHAND_ADB, or have platform-tools/adb in ~/Library/Android/sdk, "
        + "on the PATH, or in Homebrew's folders"

    let path: String

    /// The same order Deckhand looks in: the chosen path, the environment, Android Studio's folder, then the PATH
    /// and Homebrew.
    static func locate(environment: [String: String] = ProcessInfo.processInfo.environment,
                       home: String = NSHomeDirectory()) -> String? {
        if let chosen = environment["DECKHAND_ADB"], FileManager.default.isExecutableFile(atPath: chosen) { return chosen }
        let folders = [environment["ANDROID_HOME"], environment["ANDROID_SDK_ROOT"], home + "/Library/Android/sdk"]
        for root in folders.compactMap({ $0 }) {
            let adb = root + "/platform-tools/adb"
            if FileManager.default.isExecutableFile(atPath: adb) { return adb }
        }
        let search = (environment["PATH"] ?? "").split(separator: ":").map(String.init) + ["/opt/homebrew/bin", "/usr/local/bin"]
        for folder in search {
            let adb = folder + "/adb"
            if FileManager.default.isExecutableFile(atPath: adb) { return URL(fileURLWithPath: adb).resolvingSymlinksInPath().path }
        }
        return nil
    }

    /// Runs adb once; `milliseconds` covers the whole life of the process, spawn to exit, which is the number a
    /// mount server that shells out pays per call.
    func run(serial: String?, _ arguments: [String]) throws -> (output: Data, milliseconds: Double) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = (serial.map { ["-s", $0] } ?? []) + arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        let start = monotonicNs()
        try process.run()
        let output = try pipe.fileHandleForReading.readToEnd() ?? Data()
        process.waitUntilExit()
        let milliseconds = Double(monotonicNs() - start) / 1_000_000
        guard process.terminationStatus == 0 else {
            let invocation = (serial.map { "-s \($0) " } ?? "") + arguments.joined(separator: " ")
            throw CliError(message: "adb \(invocation) failed with status \(process.terminationStatus)")
        }
        return (output, milliseconds)
    }

    func version() throws -> String {
        let (output, _) = try run(serial: nil, ["version"])
        return String(decoding: output, as: UTF8.self)
    }

    func devices() throws -> [(serial: String, state: String, description: String)] {
        let (output, _) = try run(serial: nil, ["devices", "-l"])
        var attached: [(serial: String, state: String, description: String)] = []
        for line in String(decoding: output, as: UTF8.self).split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("List of devices") { continue }
            let parts = trimmed.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true).map(String.init)
            guard parts.count >= 2 else { continue }
            attached.append((parts[0], parts[1], parts.count > 2 ? parts[2] : ""))
        }
        return attached
    }

    func shell(serial: String, _ script: String) throws -> String {
        let (output, _) = try run(serial: serial, ["shell", script])
        return String(decoding: output, as: UTF8.self)
    }
}
