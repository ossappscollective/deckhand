import Foundation
import Testing
@testable import DeckhandCore

private func temporaryHome() throws -> String {
    let path = NSTemporaryDirectory() + "deckhand-home-\(UUID().uuidString)"
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    // the real path: /var is a link to /private/var, and a symlink check compares paths
    return URL(fileURLWithPath: path).resolvingSymlinksInPath().path
}

private func script(version: Int, in directory: String) throws -> URL {
    let url = URL(fileURLWithPath: directory + "/deckhand-\(version)-\(UUID().uuidString)")
    try "#!/bin/sh\n\(CommandLineScript.marker)\(version)\necho deckhand \(version)\n".write(to: url, atomically: true, encoding: .utf8)
    return url
}

@Suite("Command line tool: the logic")
struct CommandLineLogicTests {
    @Test func theShellIsKnownByItsName() {
        #expect(ShellKind(shellPath: "/bin/zsh") == .zsh)
        #expect(ShellKind(shellPath: "/opt/homebrew/bin/fish") == .fish)
        #expect(ShellKind(shellPath: "/usr/local/bin/bash") == .bash)
        #expect(ShellKind(shellPath: "/bin/dash") == .posix)
        #expect(ShellKind(shellPath: "/bin/ksh") == .posix)
        #expect(ShellKind(shellPath: nil) == .posix)
    }

    @Test func aScriptSaysItsVersion() {
        #expect(CommandLineScript.version(of: "#!/bin/bash\n# deckhand-command-line-tool version 3\necho") == 3)
        #expect(CommandLineScript.version(of: "#!/bin/bash\necho hello") == nil)
        #expect(CommandLineScript.version(of: "#!/bin/bash\n# deckhand-command-line-tool version x\n") == nil)
    }

    @Test func theBlockPutsTheDirectoryOnThePathOfEachShell() {
        let home = "/Users/me"
        let bash = StartupBlock.text(for: .bash, directory: "/Users/me/.local/bin", home: home)
        #expect(bash.hasPrefix(StartupBlock.begin) && bash.hasSuffix(StartupBlock.end))
        #expect(bash.contains("$HOME/.local/bin"))
        #expect(!bash.contains("/Users/me"))
        let zsh = StartupBlock.text(for: .zsh, directory: "/Users/me/.local/bin", home: home)
        #expect(zsh.contains(".zshenv"))
        let fish = StartupBlock.text(for: .fish, directory: "/Users/me/.local/bin", home: home)
        #expect(fish.contains("fish_add_path --global --append \"$HOME/.local/bin\""))
        #expect(StartupBlock.text(for: .posix, directory: "/usr/local/bin", home: home).contains("/usr/local/bin"))
    }

    @Test func aBlockIsPutOnceAndLeavesTheRestOfTheFileAlone() {
        let block = StartupBlock.text(for: .zsh, directory: "/Users/me/.local/bin", home: "/Users/me")
        let original = "export EDITOR=vim\nalias ll='ls -l'\n"
        let once = StartupBlock.insert(block, into: original)
        #expect(once.hasPrefix(original))
        #expect(once.components(separatedBy: StartupBlock.begin).count == 2)
        // again: the same text, and no second block
        #expect(StartupBlock.insert(block, into: once) == once)
        // another directory replaces the block where it is
        let other = StartupBlock.text(for: .zsh, directory: "/usr/local/bin", home: "/Users/me")
        let replaced = StartupBlock.insert(other, into: once + "export LATER=1\n")
        #expect(replaced.components(separatedBy: StartupBlock.begin).count == 2)
        #expect(replaced.contains("/usr/local/bin") && !replaced.contains(".local/bin"))
        #expect(replaced.hasSuffix("export LATER=1\n"))
    }

    @Test func removingTheBlockGivesTheFileBack() {
        let block = StartupBlock.text(for: .bash, directory: "/Users/me/.local/bin", home: "/Users/me")
        for original in ["", "export A=1\n", "export A=1\n\nexport B=2\n", "# only a comment\n"] {
            let inserted = StartupBlock.insert(block, into: original)
            #expect(StartupBlock.remove(from: inserted) == original, "\(original.debugDescription)")
        }
        #expect(StartupBlock.remove(from: "nothing here\n") == "nothing here\n")
        // a block in the middle goes, the rest stays
        let middle = "first\n\n" + block + "\nlast\n"
        #expect(StartupBlock.remove(from: middle) == "first\nlast\n")
    }

    @Test func theDirectoryIsLookedForOnAPath() {
        let home = "/Users/me"
        #expect(PathCheck.contains("/Users/me/.local/bin", in: "/usr/bin:/Users/me/.local/bin:/bin", home: home))
        #expect(PathCheck.contains("/Users/me/.local/bin", in: "/usr/bin:/Users/me/.local/bin/", home: home))
        #expect(PathCheck.contains("/Users/me/.local/bin", in: "~/.local/bin:/bin", home: home))
        #expect(PathCheck.contains("/Users/me/.local/bin", in: "$HOME/.local/bin", home: home))
        #expect(!PathCheck.contains("/Users/me/.local/bin", in: "/usr/bin:/Users/me/.local/binary", home: home))
        #expect(!PathCheck.contains("/Users/me/.local/bin", in: "", home: home))
    }

    @Test func anotherDeckhandThatComesFirstIsFound() {
        let existing: Set<String> = ["/opt/homebrew/bin/deckhand", "/Users/me/.local/bin/deckhand"]
        let path = "/usr/bin:/opt/homebrew/bin:/Users/me/.local/bin"
        #expect(PathCheck.shadowing("/Users/me/.local/bin/deckhand", in: path, home: "/Users/me") { existing.contains($0) } == "/opt/homebrew/bin/deckhand")
        #expect(PathCheck.shadowing("/Users/me/.local/bin/deckhand", in: "/Users/me/.local/bin:/opt/homebrew/bin", home: "/Users/me") { existing.contains($0) } == nil)
        #expect(PathCheck.shadowing("/x/deckhand", in: "/usr/bin", home: "/Users/me") { _ in false } == nil)
    }

    @Test func theFilesAreChosenForTheShellsOfTheUser() {
        let home = "/Users/me"
        let none: (String) -> Bool = { _ in false }
        #expect(StartupPlan.targets(home: home, loginShell: "/bin/zsh", exists: none).map(\.path) == ["/Users/me/.zshenv"])
        // bash on macOS reads the first of .bash_profile, .bash_login, .profile that is there: the one that is there is the one used
        #expect(StartupPlan.targets(home: home, loginShell: "/bin/bash", exists: { $0 == "/Users/me/.profile" }).map(\.path) == ["/Users/me/.profile", "/Users/me/.zshenv"])
        #expect(StartupPlan.targets(home: home, loginShell: "/bin/bash", exists: none).map(\.path) == ["/Users/me/.bash_profile", "/Users/me/.zshenv"])
        let both = StartupPlan.targets(home: home, loginShell: "/bin/bash", exists: { $0 == "/Users/me/.bash_profile" || $0 == "/Users/me/.bashrc" })
        #expect(both.map(\.path) == ["/Users/me/.bash_profile", "/Users/me/.bashrc", "/Users/me/.zshenv"])
        let fish = StartupPlan.targets(home: home, loginShell: "/opt/homebrew/bin/fish", exists: none)
        #expect(fish.map(\.path) == ["/Users/me/.config/fish/conf.d/deckhand.fish", "/Users/me/.zshenv"])
        #expect(fish[0].ownedByDeckhand)
        // fish is written when it is there, though zsh is the login shell
        #expect(StartupPlan.targets(home: home, loginShell: "/bin/zsh", exists: { $0 == "/Users/me/.config/fish" }).map(\.path)
            == ["/Users/me/.zshenv", "/Users/me/.config/fish/conf.d/deckhand.fish"])
        // sh and bash share ~/.profile: one block
        let shared = StartupPlan.targets(home: home, loginShell: "/bin/sh", exists: { $0 == "/Users/me/.profile" }).map(\.path)
        #expect(shared.filter { $0 == "/Users/me/.profile" }.count == 1)
    }
}

@Suite("Command line tool: in a home directory")
struct CommandLineInstallerTests {
    @Test func installsACopyThatCanBeRun() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let installer = CommandLineInstaller(home: home, bundledScript: try script(version: 1, in: home))
        #expect(installer.status().state == .notInstalled)
        try installer.install()
        let file = home + "/.local/bin/deckhand"
        #expect(FileManager.default.isExecutableFile(atPath: file))
        #expect(installer.status().state == .installed(version: 1))
        // a copy and not a link, so it outlives the app that gave it
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: file)) == nil)
        // again: replaced, still one file
        try installer.install()
        #expect(try FileManager.default.contentsOfDirectory(atPath: home + "/.local/bin") == ["deckhand"])
    }

    @Test func aFileThatIsNotOursIsLeftAlone() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(atPath: home) }
        try FileManager.default.createDirectory(atPath: home + "/.local/bin", withIntermediateDirectories: true)
        try "#!/bin/sh\necho mine\n".write(toFile: home + "/.local/bin/deckhand", atomically: true, encoding: .utf8)
        let installer = CommandLineInstaller(home: home, bundledScript: try script(version: 1, in: home))
        #expect(installer.status().state == .foreign)
        #expect(throws: CommandLineError.self) { try installer.install() }
        #expect(throws: CommandLineError.self) { try installer.uninstall() }
        #expect(try String(contentsOfFile: home + "/.local/bin/deckhand", encoding: .utf8) == "#!/bin/sh\necho mine\n")
    }

    @Test func aCopyOlderThanTheBundledOneIsOutdatedAndIsRefreshed() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(atPath: home) }
        try CommandLineInstaller(home: home, bundledScript: try script(version: 1, in: home)).install()
        let newer = CommandLineInstaller(home: home, bundledScript: try script(version: 2, in: home))
        #expect(newer.status().state == .outdated(installed: 1, bundled: 2))
        #expect(newer.refreshIfInstalled())
        #expect(newer.status().state == .installed(version: 2))
        #expect(!newer.refreshIfInstalled())
        // nothing is installed for a user who did not install it
        let other = try temporaryHome()
        defer { try? FileManager.default.removeItem(atPath: other) }
        #expect(!CommandLineInstaller(home: other, bundledScript: try script(version: 2, in: other)).refreshIfInstalled())
        #expect(!FileManager.default.fileExists(atPath: other + "/.local"))
    }

    @Test func statusSaysWhetherTheShellFindsItAndWhatComesFirst() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let installer = CommandLineInstaller(home: home, bundledScript: try script(version: 1, in: home))
        try installer.install()
        #expect(installer.status().onPath == nil)
        #expect(installer.status(loginPath: "/usr/bin:/bin").onPath == false)
        #expect(installer.status(loginPath: "/usr/bin:\(home)/.local/bin").onPath == true)
        // another deckhand ahead of ours
        try FileManager.default.createDirectory(atPath: home + "/other", withIntermediateDirectories: true)
        try "#!/bin/sh\n".write(toFile: home + "/other/deckhand", atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: home + "/other/deckhand")
        #expect(installer.status(loginPath: "\(home)/other:\(home)/.local/bin").shadowedBy == home + "/other/deckhand")
        #expect(installer.status(loginPath: "\(home)/.local/bin:\(home)/other").shadowedBy == nil)
    }

    @Test func writesTheBlockOnceKeepsABackupAndTakesItOut() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let installer = CommandLineInstaller(home: home, bundledScript: try script(version: 1, in: home))
        try "export EDITOR=vim\n".write(toFile: home + "/.zshenv", atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(atPath: home + "/.config/fish", withIntermediateDirectories: true)
        let first = installer.writeStartupBlocks(loginShell: "/bin/zsh")
        #expect(first.map(\.outcome) == [.written, .written])
        let zshenv = try String(contentsOfFile: home + "/.zshenv", encoding: .utf8)
        #expect(zshenv.hasPrefix("export EDITOR=vim\n"))
        #expect(StartupBlock.contains(zshenv))
        #expect(try String(contentsOfFile: home + "/.zshenv.deckhand-backup", encoding: .utf8) == "export EDITOR=vim\n")
        #expect(FileManager.default.fileExists(atPath: home + "/.config/fish/conf.d/deckhand.fish"))
        // again: nothing changes, the backup is the first state
        #expect(installer.writeStartupBlocks(loginShell: "/bin/zsh").map(\.outcome) == [.unchanged, .unchanged])
        #expect(try String(contentsOfFile: home + "/.zshenv", encoding: .utf8) == zshenv)
        #expect(try String(contentsOfFile: home + "/.zshenv.deckhand-backup", encoding: .utf8) == "export EDITOR=vim\n")
        installer.removeStartupBlocks()
        #expect(try String(contentsOfFile: home + "/.zshenv", encoding: .utf8) == "export EDITOR=vim\n")
        #expect(!FileManager.default.fileExists(atPath: home + "/.config/fish/conf.d/deckhand.fish"))
    }

    @Test func aStartupFileThatIsALinkOutsideTheHomeIsNotWritten() throws {
        let home = try temporaryHome()
        let elsewhere = try temporaryHome()
        defer {
            try? FileManager.default.removeItem(atPath: home)
            try? FileManager.default.removeItem(atPath: elsewhere)
        }
        try "dotfiles\n".write(toFile: elsewhere + "/zshenv", atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: home + "/.zshenv", withDestinationPath: elsewhere + "/zshenv")
        let result = CommandLineInstaller(home: home, bundledScript: nil).writeStartupBlocks(loginShell: "/bin/zsh")
        #expect(result == [StartupWrite(path: home + "/.zshenv", outcome: .skippedSymlink(to: elsewhere + "/zshenv"))])
        #expect(try String(contentsOfFile: elsewhere + "/zshenv", encoding: .utf8) == "dotfiles\n")
        // a link inside the home (dotfiles kept in ~/dotfiles) is followed
        try FileManager.default.removeItem(atPath: home + "/.zshenv")
        try FileManager.default.createDirectory(atPath: home + "/dotfiles", withIntermediateDirectories: true)
        try "inside\n".write(toFile: home + "/dotfiles/zshenv", atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: home + "/.zshenv", withDestinationPath: home + "/dotfiles/zshenv")
        #expect(CommandLineInstaller(home: home, bundledScript: nil).writeStartupBlocks(loginShell: "/bin/zsh").map(\.outcome) == [.written])
        #expect(StartupBlock.contains(try String(contentsOfFile: home + "/dotfiles/zshenv", encoding: .utf8)))
    }

    @Test func uninstallTakesAwayTheCopyAndTheBlocks() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let installer = CommandLineInstaller(home: home, bundledScript: try script(version: 1, in: home))
        try installer.install()
        _ = installer.writeStartupBlocks(loginShell: "/bin/bash")
        #expect(StartupBlock.contains(try String(contentsOfFile: home + "/.bash_profile", encoding: .utf8)))
        try installer.uninstall()
        #expect(!FileManager.default.fileExists(atPath: home + "/.local/bin/deckhand"))
        #expect(!StartupBlock.contains(try String(contentsOfFile: home + "/.bash_profile", encoding: .utf8)))
        #expect(!StartupBlock.contains(try String(contentsOfFile: home + "/.zshenv", encoding: .utf8)))
    }

    @Test func theAdministratorInstallQuotesWhatItCopies() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let installer = CommandLineInstaller(home: home, bundledScript: URL(fileURLWithPath: "/Applications/Deck 'hand.app/Contents/Resources/deckhand"))
        let command = try #require(installer.administratorScript(directory: "/usr/local/bin"))
        #expect(command.hasPrefix("do shell script \""))
        #expect(command.hasSuffix("\" with administrator privileges"))
        #expect(command.contains("mkdir -p '/usr/local/bin'"))
        #expect(command.contains("chmod 755 '/usr/local/bin/deckhand'"))
        // the quote of the path is closed, escaped and opened again
        #expect(command.contains("Deck '\\\\''hand.app"))
        #expect(CommandLineInstaller(home: home, bundledScript: nil).administratorScript(directory: "/usr/local/bin") == nil)
    }
}

/// The blocks, with the real shells: a login shell of a home with the block finds `deckhand`.
@Suite("Command line tool: real shells", .serialized)
struct CommandLineShellTests {
    private let basicPath = "/usr/bin:/bin:/usr/sbin:/sbin"

    private func resolve(_ shell: String, home: String) -> String? {
        let environment = ["HOME": home, "PATH": basicPath, "ZDOTDIR": home, "USER": "tester", "TERM": "dumb", "XDG_CONFIG_HOME": home + "/.config"]
        guard let path = LoginShellPath.read(shellPath: shell, environment: environment, timeout: 20) else { return nil }
        // only the directories of this home: a machine may have a deckhand of its own in /usr/local/bin
        let found = path.split(separator: ":").map(String.init).first { $0.hasPrefix(home) && FileManager.default.isExecutableFile(atPath: $0 + "/deckhand") }
        return found.map { $0 + "/deckhand" }
    }

    private func installed(for shell: String, in home: String) throws {
        let installer = CommandLineInstaller(home: home, bundledScript: try script(version: 1, in: home))
        try installer.install()
        _ = installer.writeStartupBlocks(loginShell: shell)
    }

    @Test func zshFindsItAfterTheBlockIsWritten() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(atPath: home) }
        #expect(resolve("/bin/zsh", home: home) == nil)
        try installed(for: "/bin/zsh", in: home)
        #expect(resolve("/bin/zsh", home: home) == home + "/.local/bin/deckhand")
    }

    @Test func bashFindsItAfterTheBlockIsWritten() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(atPath: home) }
        #expect(resolve("/bin/bash", home: home) == nil)
        try installed(for: "/bin/bash", in: home)
        #expect(FileManager.default.fileExists(atPath: home + "/.bash_profile"))
        #expect(resolve("/bin/bash", home: home) == home + "/.local/bin/deckhand")
    }

    @Test func shFindsItThroughDotProfile() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(atPath: home) }
        try "# mine\n".write(toFile: home + "/.profile", atomically: true, encoding: .utf8)
        try installed(for: "/bin/sh", in: home)
        #expect(resolve("/bin/sh", home: home) == home + "/.local/bin/deckhand")
    }

    @Test func fishFindsItWhenFishIsThere() throws {
        guard let fish = ["/opt/homebrew/bin/fish", "/usr/local/bin/fish"].first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return }
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(atPath: home) }
        try FileManager.default.createDirectory(atPath: home + "/.config/fish", withIntermediateDirectories: true)
        try installed(for: fish, in: home)
        #expect(resolve(fish, home: home) == home + "/.local/bin/deckhand")
    }
}
