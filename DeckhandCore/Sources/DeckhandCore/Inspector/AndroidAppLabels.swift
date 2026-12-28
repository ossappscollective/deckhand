import Foundation

/// The names that the apps of an Android device show on its Home Screen. `pm list packages` has the package names only; the labels
/// are in each app's resources, which a small program on the device reads (`DeckhandInspectorAndroid/java/com/deckhand/hierarchy/Apps.java`,
/// in the same dex as the screen reader) and which `app_process` runs as the shell. It takes about half a second.
public struct AndroidAppLabels: Sendable {
    private let archive: AndroidInspector
    private let runner: any ShellRunner

    public init(archive: AndroidInspector, runner: any ShellRunner = ProcessShellRunner()) {
        self.archive = archive
        self.runner = runner
    }

    /// The label of every package that has one, by package name. Empty when it cannot be read (a build without the dex, an
    /// Android before 8): the list then goes on with the package names.
    public func read(adb: String, serial: String) async -> [String: String] {
        guard let (version, directory) = try? archive.extract() else { return [:] }
        let dex = directory + "/hierarchy.dex"
        guard FileManager.default.fileExists(atPath: dex) else { return [:] }
        let remote = "/data/local/tmp/deckhand-hierarchy-\(version).dex"
        do {
            _ = try await runner.run(adb, ["-s", serial, "push", dex, remote])
            let output = try await runner.run(adb, ["-s", serial, "shell", "CLASSPATH=\(remote) app_process /system/bin com.deckhand.hierarchy.Apps"])
            return Self.parse(output)
        } catch {
            return [:]
        }
    }

    /// `package<TAB>label` lines; a line that says `failed …`, or that has no label, is left out.
    static func parse(_ output: String) -> [String: String] {
        var labels: [String: String] = [:]
        for line in output.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            let (package, label) = (String(parts[0]), parts[1].trimmingCharacters(in: .whitespaces))
            if !label.isEmpty, label != package { labels[package] = label }
        }
        return labels
    }
}
