import AppKit
import DeckhandCore
import Observation

/// Settings › Command line tool: puts `deckhand` (the command line of Deckhand) on the PATH of the user, in `~/.local/bin` (no
/// administrator needed) or in `/usr/local/bin` when asked, and says what it found.
@MainActor
@Observable
final class CommandLineToolController {
    static let systemDirectory = "/usr/local/bin"

    private(set) var status: CommandLineStatus
    /// What the last action did, or why it could not.
    private(set) var message: String?
    private(set) var isError = false
    private(set) var isBusy = false
    /// The shell the user logs in with, as the system says (a program started from the Finder has no `$SHELL`).
    let loginShell: String

    private let installer: CommandLineInstaller
    private var loginPath: String?

    init() {
        let bundled = Bundle.main.url(forResource: "deckhand", withExtension: nil)
        installer = CommandLineInstaller(bundledScript: bundled)
        status = installer.status()
        loginShell = getpwuid(getuid()).flatMap { String(cString: $0.pointee.pw_shell) } ?? "/bin/zsh"
    }

    var homeDirectory: String { installer.home }
    var isAvailable: Bool { installer.bundledScript != nil }
    var bundledVersion: Int? { installer.bundledVersion() }

    /// The files that would get the lines, and the lines, for the person to read before they agree.
    var startupPreview: [(path: String, shell: String, block: String)] {
        installer.startupPreview(directory: status.directory, loginShell: loginShell).map { ($0.target.path, $0.target.shell.rawValue, $0.block) }
    }

    /// Whether the person still has to put the directory on their PATH (installed, and the login shell does not find it).
    var needsPath: Bool {
        switch status.state {
        case .installed, .outdated: status.onPath == false
        default: false
        }
    }

    // MARK: Reading

    /// Looks at the files, and asks the login shell for its PATH, which takes a moment: never on the main actor.
    func refresh() async {
        let shell = loginShell
        let path = await Task.detached(priority: .utility) { LoginShellPath.read(shellPath: shell) }.value
        loginPath = path
        status = currentStatus()
    }

    private func currentStatus() -> CommandLineStatus {
        let home = installer.status(loginPath: loginPath)
        if home.state == .notInstalled {
            // a copy that was put in /usr/local/bin with the administrator
            let system = installer.status(directory: Self.systemDirectory, loginPath: loginPath)
            if system.state != .notInstalled { return system }
        }
        return home
    }

    /// At launch: a copy that the user installed and that is older than this Deckhand is replaced, when it is still ours.
    func refreshInstalledCopy() {
        if installer.refreshIfInstalled() { status = currentStatus() }
    }

    // MARK: Doing

    func install() {
        run("Installed in \(status.directory == Self.systemDirectory ? status.directory : installer.defaultDirectory).") {
            try installer.install(directory: installer.defaultDirectory)
        }
    }

    /// Puts the lines in the startup files the person was shown.
    func addToPath() {
        isBusy = true
        let results = installer.writeStartupBlocks(directory: installer.defaultDirectory, loginShell: loginShell)
        isBusy = false
        let failed = results.compactMap { result -> String? in
            if case .failed(let reason) = result.outcome { return "\(result.path): \(reason)" }
            return nil
        }
        let skipped = results.compactMap { result -> String? in
            if case .skippedSymlink(let destination) = result.outcome { return "\(result.path) is a link to \(destination), outside your home: not changed" }
            return nil
        }
        if failed.isEmpty {
            show(((["Added to your PATH. Open a new terminal window (or run `source` on the file) to use it."] + skipped).joined(separator: "\n")), error: false)
        } else {
            show((failed + skipped).joined(separator: "\n"), error: true)
        }
        Task { await refresh() }
    }

    func uninstall() {
        run("Removed the command line tool and the lines in your startup files.") {
            if status.directory == Self.systemDirectory, status.state != .notInstalled {
                throw CommandLineError("It is in \(Self.systemDirectory): remove it there with `sudo rm \(Self.systemDirectory)/deckhand`.")
            }
            try installer.uninstall(directory: installer.defaultDirectory)
        }
    }

    /// Installs into /usr/local/bin, which is on the PATH of every shell, with the administrator's password.
    func installForAllUsers() {
        guard let source = installer.administratorScript(directory: Self.systemDirectory) else {
            show("This build of Deckhand has no command line tool inside it.", error: true)
            return
        }
        isBusy = true
        Task {
            let failure = await Task.detached { () -> String? in
                var errorInfo: NSDictionary?
                NSAppleScript(source: source)?.executeAndReturnError(&errorInfo)
                return errorInfo?[NSAppleScript.errorMessage] as? String
            }.value
            isBusy = false
            if let failure {
                show(failure, error: true)
            } else {
                show("Installed in \(Self.systemDirectory).", error: false)
            }
            await refresh()
        }
    }

    private func run(_ success: String, _ work: () throws -> Void) {
        isBusy = true
        defer { isBusy = false }
        do {
            try work()
            show(success, error: false)
        } catch {
            show(ErrorMessage.friendly(error), error: true)
        }
        status = currentStatus()
        Task { await refresh() }
    }

    private func show(_ text: String, error: Bool) {
        message = text
        isError = error
    }
}
