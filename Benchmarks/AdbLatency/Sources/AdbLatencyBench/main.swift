import Foundation

let usage = """
usage: AdbLatencyBench <command> [options]

  devices                                  list the attached devices
  bench --serial <serial> [--label <text>] [--rtt-ms <n>] [--bw-mibps <n>] [--out <file.json>]
  probe --serial <serial>                  protocol smoke test against one device
  setup --serial <serial>                  create the test data on one device
  clean --serial <serial>                  remove the test data from one device
  report <run.json>... --html <file> --markdown <file>
                                           combine runs into a report

  a simulated run adds --rtt-ms to every sync operation and caps the transfer at
  --bw-mibps, so an emulator can stand in for a phone's USB or Wi-Fi link
"""

func main(_ arguments: [String]) -> Int32 {
    func option(_ name: String) -> String? {
        guard let index = arguments.firstIndex(of: name), index + 1 < arguments.count else { return nil }
        return arguments[index + 1]
    }
    func files() -> [String] {
        var values: [String] = []
        var index = 2
        while index < arguments.count {
            if arguments[index].hasPrefix("--") { index += 2 } else { values.append(arguments[index]); index += 1 }
        }
        return values
    }

    guard arguments.count > 1 else { print(usage); return 0 }
    do {
        switch arguments[1] {
        case "-h", "--help", "help":
            print(usage)
        case "devices":
            guard let adbPath = AdbCli.locate() else { throw CliError(message: AdbCli.notFound) }
            for device in try AdbCli(path: adbPath).devices() {
                print("\(device.serial)\t\(device.state)\t\(device.description)")
            }
        case "setup":
            guard let serial = option("--serial") else { throw CliError(message: "setup needs --serial <serial>") }
            guard let adbPath = AdbCli.locate() else { throw CliError(message: AdbCli.notFound) }
            try BenchData.ensure(on: AdbCli(path: adbPath), serial: serial)
            print("test data ready on \(serial)")
        case "clean":
            guard let serial = option("--serial") else { throw CliError(message: "clean needs --serial <serial>") }
            guard let adbPath = AdbCli.locate() else { throw CliError(message: AdbCli.notFound) }
            try BenchData.clean(on: AdbCli(path: adbPath), serial: serial)
            print("removed the test data from \(serial)")
        case "probe":
            guard let serial = option("--serial") else { throw CliError(message: "probe needs --serial <serial>") }
            try probe(serial: serial)
        case "bench":
            guard let serial = option("--serial") else { throw CliError(message: "bench needs --serial <serial>") }
            var benchOptions = BenchOptions(serial: serial)
            benchOptions.label = option("--label")
            benchOptions.rttMs = Double(option("--rtt-ms") ?? "0") ?? 0
            benchOptions.bwMiBps = option("--bw-mibps").flatMap(Double.init)
            benchOptions.out = option("--out").map { URL(fileURLWithPath: $0) }
            _ = try runBench(benchOptions)
            if let out = benchOptions.out { print("wrote \(out.path)") }
        case "report":
            let paths = files()
            guard !paths.isEmpty else { throw CliError(message: "report needs the run json files: report run1.json run2.json…") }
            let runs = try paths.map { path -> RunResult in
                do { return try JSONDecoder().decode(RunResult.self, from: Data(contentsOf: URL(fileURLWithPath: path))) }
                catch { throw CliError(message: "could not read \(path): \(error.localizedDescription)") }
            }
            if let markdownPath = option("--markdown") {
                try Report.markdown(runs).data(using: .utf8)!.write(to: URL(fileURLWithPath: markdownPath))
            }
            if let htmlPath = option("--html") {
                try Report.html(runs).data(using: .utf8)!.write(to: URL(fileURLWithPath: htmlPath))
            }
            print(Report.markdown(runs))
        default:
            FileHandle.standardError.write(Data(("unknown command \(arguments[1])\n").utf8))
            print(usage)
            return 64
        }
        return 0
    } catch {
        FileHandle.standardError.write(Data(("error: \(error.localizedDescription)\n").utf8))
        return 1
    }
}

exit(main(CommandLine.arguments))
