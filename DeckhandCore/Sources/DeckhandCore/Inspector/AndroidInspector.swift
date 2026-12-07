import CryptoKit
import Foundation

public enum AndroidInspectorError: LocalizedError, Equatable, CustomStringConvertible, Sendable {
    case notBuilt
    case notDebuggable(String)
    case unsupported(String)
    case failed(String)

    public var description: String {
        switch self {
        case .notBuilt: "This build of Deckhand has no view inspector for Android. DeckhandInspectorAndroid/build.sh makes it."
        case .notDebuggable(let package):
            "\(package) is not a debuggable build, and Android only lets a debuggable app load the inspector. "
                + "Run a debug build of it (android:debuggable=\"true\") to see its views with their text and to change them."
        case .unsupported(let reason): reason
        case .failed(let reason): reason
        }
    }

    public var errorDescription: String? { description }
}

/// Loads the view inspector into a debuggable Android app that is already running, with no change to the app and nothing
/// installed: `cmd activity attach-agent` makes the app load a small native library that loads the inspector's dex. It ends with
/// the app's process. The inspector then connects out to Deckhand through `adb reverse`.
public struct AndroidInspector: Sendable {
    public static let socketName = "deckhand-inspector"

    private let runner: any ShellRunner
    private let locateSDK: @Sendable () -> AndroidSDK?
    private let bundled: @Sendable () -> String?
    private let supportDirectory: String

    public init(runner: any ShellRunner = ProcessShellRunner(), supportDirectory: String = NSHomeDirectory() + "/Library/Application Support/Deckhand/AndroidInspector",
                bundled: @escaping @Sendable () -> String? = { nil }, locateSDK: @escaping @Sendable () -> AndroidSDK?) {
        self.runner = runner
        self.supportDirectory = supportDirectory
        self.bundled = bundled
        self.locateSDK = locateSDK
    }

    var adbPath: String? { locateSDK()?.adbPath }

    public var isAvailable: Bool { bundled().map { FileManager.default.isReadableFile(atPath: $0) } ?? false }

    /// What Android's `run-as` says when it will not run as an app.
    static func notDebuggable(_ stderr: String) -> Bool {
        let text = stderr.lowercased()
        return text.contains("not debuggable") || text.contains("is unknown") || text.contains("not an application")
    }

    /// The `lib/<abi>` the app runs as: `primaryCpuAbi=arm64-v8a` in its package dump.
    static func abi(inPackageDump dump: String) -> String? {
        guard let match = dump.firstMatch(of: /primaryCpuAbi=([A-Za-z0-9_-]+)/), match.1 != "null" else { return nil }
        return String(match.1)
    }

    /// Makes `package` load the inspector, and join `socketPath` (the socket Deckhand listens on for this device) through
    /// `adb reverse`. The app is asked to connect; whether it did is for the caller to see on the socket.
    public func attach(package: String, on device: Device, socketPath: String) async throws {
        guard let sdk = locateSDK() else { throw AndroidInspectorError.unsupported("Android SDK not found — set path in Settings") }
        guard let serial = device.serial else { throw AndroidInspectorError.unsupported("\(device.name) is not running") }
        let files = try unpack()
        let adb = sdk.adbPath
        func run(_ arguments: [String]) async throws -> String { try await runner.run(adb, ["-s", serial] + arguments) }

        // only a debuggable app can be run as
        do {
            _ = try await run(["shell", "run-as", package, "id"])
        } catch let error as ShellError {
            if Self.notDebuggable(error.stderr) { throw AndroidInspectorError.notDebuggable(package) }
            throw error
        }
        let dump = (try? await run(["shell", "dumpsys", "package", package])) ?? ""
        let deviceAbi = (try? await run(["shell", "getprop", "ro.product.cpu.abi"]))?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let abi = [Self.abi(inPackageDump: dump), deviceAbi].compactMap({ $0 }).first(where: { files.libraries[$0] != nil }) else {
            throw AndroidInspectorError.unsupported("This build of Deckhand has no inspector for the processor of \(device.name)")
        }
        let library = files.libraries[abi]!

        _ = try await run(["reverse", "localabstract:\(Self.socketName)", "localfilesystem:\(socketPath)"])
        // each version has files of its own in the app, and the shell's copies are only the way there
        let name = "deckhand-inspector-\(files.version)"
        let staged = ["/data/local/tmp/\(name).so", "/data/local/tmp/\(name).dex"]
        _ = try await run(["push", library, staged[0]])
        _ = try await run(["push", files.dex, staged[1]])
        // an earlier attach left the files read-only (Android refuses to load a dex that can be written), so they go first
        let copy = "rm -f code_cache/\(name).so code_cache/\(name).dex && cp \(staged[0]) code_cache/\(name).so "
            + "&& cp \(staged[1]) code_cache/\(name).dex && chmod 444 code_cache/\(name).so code_cache/\(name).dex"
        defer { Task { _ = try? await run(["shell", "rm", "-f", staged[0], staged[1]]) } }
        _ = try await run(["shell", "run-as \(package) sh -c \(RemoteShell.quote(copy))"])
        let directory = "/data/data/\(package)/code_cache"
        // the options hold a `;`, which the device's shell would take for the end of the command
        let agent = "\(directory)/\(name).so=\(directory)/\(name).dex;socket=\(Self.socketName)"
        _ = try await run(["shell", "cmd activity attach-agent \(package) \(RemoteShell.quote(agent))"])
    }

    /// Takes the device's `adb reverse` for the inspector away. Apps that have the inspector keep it until they quit.
    public func detach(from device: Device) async {
        guard let sdk = locateSDK(), let serial = device.serial else { return }
        _ = try? await runner.run(sdk.adbPath, ["-s", serial, "reverse", "--remove", "localabstract:\(Self.socketName)"])
    }

    /// For quitting, when nothing can be awaited.
    static func removeReverseNow(adb: String, serial: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: adb)
        process.arguments = ["-s", serial, "reverse", "--remove", "localabstract:\(socketName)"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
        process.waitUntilExit()
    }

    // MARK: The bundled files

    struct Files {
        let version: String
        let dex: String
        let libraries: [String: String]
    }

    /// The zip the app carries, unpacked once for each version into the support folder: the version and the folder.
    func extract() throws -> (version: String, directory: String) {
        guard let archive = bundled(), FileManager.default.isReadableFile(atPath: archive) else { throw AndroidInspectorError.notBuilt }
        do {
            let version = SHA256.hash(data: try Data(contentsOf: URL(fileURLWithPath: archive))).prefix(5)
                .map { String(format: "%02x", $0) }.joined()
            let directory = "\(supportDirectory)/\(version)"
            if !FileManager.default.fileExists(atPath: directory + "/inspector.dex") {
                try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
                process.arguments = ["-x", "-k", archive, directory]
                try process.run()
                process.waitUntilExit()
                guard process.terminationStatus == 0 else { throw AndroidInspectorError.failed("the inspector could not be unpacked") }
            }
            return (version, directory)
        } catch let error as AndroidInspectorError {
            throw error
        } catch {
            throw AndroidInspectorError.failed(error.localizedDescription)
        }
    }

    func unpack() throws -> Files {
        let (version, directory) = try extract()
        do {
            var libraries: [String: String] = [:]
            for abi in (try? FileManager.default.contentsOfDirectory(atPath: directory + "/lib")) ?? [] {
                let path = "\(directory)/lib/\(abi)/libdeckhand_agent.so"
                if FileManager.default.fileExists(atPath: path) { libraries[abi] = path }
            }
            guard FileManager.default.fileExists(atPath: directory + "/inspector.dex"), !libraries.isEmpty else {
                throw AndroidInspectorError.failed("the inspector archive is incomplete")
            }
            return Files(version: version, dex: directory + "/inspector.dex", libraries: libraries)
        } catch let error as AndroidInspectorError {
            throw error
        } catch {
            throw AndroidInspectorError.failed(error.localizedDescription)
        }
    }
}
