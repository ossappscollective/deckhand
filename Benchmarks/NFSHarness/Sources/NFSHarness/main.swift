import DriveKit
import DriveNFS
import Darwin
import Foundation

// Serves a folder through Deckhand's NFS server on one interface address, for the Linux client of Benchmarks/NFSHarness (see its README).
//
//   NFSHarness --root DIR --address A.B.C.D [--port N] [--read-only] [--secret-path [--volume-name NAME]] [--idle-flush SECONDS] [--staging DIR] [--allowed-root DIR]
//
// It only serves a folder at or below the allowed root: `--allowed-root`, else $NFSHARNESS_ALLOWED_ROOT, else `.scratch` in the
// current folder. A throwaway tree is all it is meant for, never a folder with anything in it that matters.
//
// By default the server answers MOUNT for `/` (any client mounts, as the tests and the suite expect). `--secret-path` makes it answer
// only for a random path of 32 hex digits, the way the app does, and prints it as `MOUNTPATH /<digits>` after READY: a client has to
// mount `address:/<digits>`, and `address:/` or any other path is refused. The app mounts `/<digits>/<name>` (Finder calls the volume by
// the last component), so the harness also gives the server a volume name (`--volume-name`, default `Deckhand Test`) and prints
// `MOUNTNAME /<digits>/<name>`: that path and the secret alone mount, every other name is refused.
//
// Prints `READY <address> <port>` when it listens and stops (uploading what is pending) on SIGTERM or SIGINT; SIGKILL is the crash.

func usage() -> Never {
    FileHandle.standardError.write(Data("usage: NFSHarness --root DIR --address A.B.C.D [--port N] [--read-only] [--secret-path] [--volume-name NAME] [--idle-flush S] [--staging DIR] [--allowed-root DIR]\n".utf8))
    exit(64)
}

/// True when `path` is `base` or below it, once both are made absolute and their links and `..` are resolved.
func isInside(_ path: String, _ base: String) -> Bool {
    let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    let allowed = URL(fileURLWithPath: base).resolvingSymlinksInPath().standardizedFileURL.path
    return resolved == allowed || resolved.hasPrefix(allowed.hasSuffix("/") ? allowed : allowed + "/")
}

var root: String?
var address: String?
var port: UInt16 = 0
var readOnly = false
var secretPath = false
var volumeName = "Deckhand Test"
var idleFlush: Double?
var staging: String?
var allowedRoot: String?
var arguments = Array(CommandLine.arguments.dropFirst())
while !arguments.isEmpty {
    let flag = arguments.removeFirst()
    switch flag {
    case "--root": root = arguments.isEmpty ? nil : arguments.removeFirst()
    case "--address": address = arguments.isEmpty ? nil : arguments.removeFirst()
    case "--port": port = arguments.isEmpty ? 0 : UInt16(arguments.removeFirst()) ?? 0
    case "--read-only": readOnly = true
    case "--secret-path": secretPath = true
    case "--volume-name": volumeName = arguments.isEmpty ? volumeName : arguments.removeFirst()
    case "--idle-flush": idleFlush = arguments.isEmpty ? nil : Double(arguments.removeFirst())
    case "--staging": staging = arguments.isEmpty ? nil : arguments.removeFirst()
    case "--allowed-root": allowedRoot = arguments.isEmpty ? nil : arguments.removeFirst()
    default: usage()
    }
}
guard let root, let address else { usage() }
let allowed = allowedRoot ?? ProcessInfo.processInfo.environment["NFSHARNESS_ALLOWED_ROOT"]
    ?? FileManager.default.currentDirectoryPath + "/.scratch"
guard isInside(root, allowed) else {
    FileHandle.standardError.write(Data("refusing to serve \(root): only the allowed root and the folders below \(allowed) are served (--allowed-root or NFSHARNESS_ALLOWED_ROOT)\n".utf8))
    exit(65)
}
var isDirectory: ObjCBool = false
guard FileManager.default.fileExists(atPath: root, isDirectory: &isDirectory), isDirectory.boolValue else {
    FileHandle.standardError.write(Data("\(root) is not a folder\n".utf8))
    exit(66)
}

var options = NFSExportOptions()
options.readOnly = readOnly
if let idleFlush { options.idleFlushDelay = .milliseconds(Int(idleFlush * 1000)) }
if let staging { options.stagingDirectory = URL(fileURLWithPath: staging) }
let export = NFSExport(fileSystem: LocalFolderFileSystem(root: URL(fileURLWithPath: root)), rootPath: "/", options: options)
/// 16 random bytes in hex behind a slash: the shape of the mount path the app's server makes for itself.
func makeSecretPath() -> String {
    var generator = SystemRandomNumberGenerator()
    return "/" + (0..<16).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max, using: &generator)) }.joined()
}

let server = NFSServer(export: export, testOnlyBindAddress: address, testOnlyBindPort: port, mountPath: secretPath ? makeSecretPath() : nil, displayName: secretPath ? volumeName : nil) { line in
    FileHandle.standardError.write(Data("[nfs] \(line)\n".utf8))
}

// A signal handler runs on a queue of its own, so it is made outside the top-level code (which is bound to the main actor).
enum Shutdown {
    static func install(_ server: NFSServer) -> [DispatchSourceSignal] {
        signal(SIGTERM, SIG_IGN)
        signal(SIGINT, SIG_IGN)
        return [SIGTERM, SIGINT].map { number in
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
            source.setEventHandler {
                Task {
                    await server.stop()
                    print("STOPPED")
                    fflush(stdout)
                    exit(0)
                }
            }
            source.resume()
            return source
        }
    }
}

let signalSources = Shutdown.install(server)

do {
    let bound = try await server.start()
    print("READY \(address) \(bound)")
    if secretPath {
        print("MOUNTPATH \(server.mountPath)")
        print("MOUNTNAME \(server.volumePath)")
    }
    fflush(stdout)
} catch {
    FileHandle.standardError.write(Data("could not start: \(error.localizedDescription)\n".utf8))
    exit(1)
}

// Prints the counters now and then, so the log shows what the server thinks of itself; ends when a signal calls `exit`.
while true {
    try? await Task.sleep(for: .seconds(10))
    let stats = server.stats
    let line = "[stats] requests=\(stats.requests) errors=\(stats.errors) dup=\(stats.duplicates) pending=\(stats.pendingWrites)"
    FileHandle.standardError.write(Data("\(line) conns=\(stats.connections) in=\(stats.bytesIn) out=\(stats.bytesOut)\n".utf8))
}
