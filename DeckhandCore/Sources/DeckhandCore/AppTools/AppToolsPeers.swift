import Foundation

/// The device an app runs on, as found from the process on the other end of its connection.
public enum AppToolsPeerDevice: Equatable, Sendable {
    /// An iOS simulator (the app is a process of this Mac, inside the simulator's folder).
    case simulator(udid: String)
    /// An Android emulator (the connection came in through `10.0.2.2` from the emulator's own process): its AVD, and its serial when
    /// the command line gave the console port.
    case emulator(avd: String?, serial: String?)
}

extension AppToolsPeerDevice {
    var udid: String? { if case .simulator(let udid) = self { udid } else { nil } }
    var avd: String? { if case .emulator(let avd, _) = self { avd } else { nil } }
    var serial: String? { if case .emulator(_, let serial) = self { serial } else { nil } }
}

/// Says which device the app on the other end of a connection runs on, for an app that did not say (agent-bridge's own React Native and
/// Swift clients send no `udid`, and an Android app that dials `10.0.2.2` comes in by no listener of a device). The connection comes
/// from a process of this Mac, which the socket tells and the command line of the process explains.
public protocol AppToolsPeerResolving: Sendable {
    /// `port` is the port the app connected from.
    func device(forRemotePort port: UInt16) async -> AppToolsPeerDevice?
}

public enum SimulatorProcessPaths {
    /// The UDID in the path of a process that runs inside a simulator: `…/CoreSimulator/Devices/<UDID>/data/…`.
    public static func udid(in path: String) -> String? {
        path.firstMatch(of: /\/CoreSimulator\/Devices\/([0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12})\//)
            .map { String($0.1).uppercased() }
    }

    /// The process that holds the client end of a loopback connection from `port`, in the output of `lsof -nP -iTCP:<port> -F pn`.
    static func clientProcess(in output: String, port: UInt16) -> Int32? {
        var current: Int32?
        for line in output.split(whereSeparator: \.isNewline) {
            if line.hasPrefix("p") {
                current = Int32(line.dropFirst())
            } else if line.hasPrefix("n"), let current {
                // the client says `127.0.0.1:<port>->127.0.0.1:8099`; the server, the other way round
                let name = line.dropFirst()
                if name.hasPrefix("127.0.0.1:\(port)->") || name.hasPrefix("[::1]:\(port)->") { return current }
            }
        }
        return nil
    }
}

public enum EmulatorProcessCommand {
    /// The AVD and the serial in the command line of an emulator process (`…/qemu-system-aarch64-headless -avd Medium_Phone_2 -port
    /// 5556 …`). The serial is only known when the emulator was started with `-port`.
    public static func parse(_ command: String) -> AppToolsPeerDevice? {
        guard command.contains("qemu-system") || command.contains("/emulator"),
              let avd = command.firstMatch(of: /\s-avd\s+(\S+)/).map({ String($0.1) }) else { return nil }
        let serial = command.firstMatch(of: /\s-port\s+(\d+)/).map { "emulator-\($0.1)" }
        return .emulator(avd: avd, serial: serial)
    }
}

/// Looks at the process table of this Mac with `lsof` and `ps`.
public struct ProcessTablePeerResolver: AppToolsPeerResolving {
    private let runner: any ShellRunner

    public init(runner: any ShellRunner = ProcessShellRunner()) {
        self.runner = runner
    }

    public func device(forRemotePort port: UInt16) async -> AppToolsPeerDevice? {
        guard let listing = try? await runner.run("/usr/sbin/lsof", ["-nP", "-iTCP:\(port)", "-sTCP:ESTABLISHED", "-F", "pn"]),
              let pid = SimulatorProcessPaths.clientProcess(in: listing, port: port),
              let command = try? await runner.run("/bin/ps", ["-o", "command=", "-p", String(pid)]) else { return nil }
        let text = command.trimmingCharacters(in: .whitespacesAndNewlines)
        if let udid = SimulatorProcessPaths.udid(in: text) { return .simulator(udid: udid) }
        return EmulatorProcessCommand.parse(text)
    }
}
