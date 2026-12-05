import Foundation

/// An app the user keeps in the library: the file, and what it says about itself.
public struct ApkLibraryEntry: Identifiable, Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case apk, apks, apkm, xapk

        init?(fileExtension: String) {
            self.init(rawValue: fileExtension.lowercased())
        }
    }

    public let id: String
    public var fileName: String
    public var kind: Kind
    /// Nil when the manifest could not be read (no `aapt2`): the entry still installs, but nothing says whether a device has it.
    public var packageName: String?
    public var label: String
    public var versionName: String?
    public var versionCode: Int?
    /// The icon's file name inside the entry's folder.
    public var iconFile: String?
    public var size: Int64
    public var addedAt: Date

    public init(id: String = UUID().uuidString, fileName: String, kind: Kind, packageName: String?, label: String,
                versionName: String?, versionCode: Int?, iconFile: String?, size: Int64, addedAt: Date = Date()) {
        self.id = id
        self.fileName = fileName
        self.kind = kind
        self.packageName = packageName
        self.label = label
        self.versionName = versionName
        self.versionCode = versionCode
        self.iconFile = iconFile
        self.size = size
        self.addedAt = addedAt
    }

    /// `1.2.3 (45)`, as far as the build says.
    public var versionDescription: String? {
        switch (versionName, versionCode) {
        case let (name?, code?): "\(name) (\(code))"
        case let (name?, nil): name
        case let (nil, code?): "build \(code)"
        default: nil
        }
    }
}

/// Whether a device has a library app, by the package name and the version code the device reports.
public enum ApkInstallStatus: Equatable, Sendable {
    /// Not known: the build has no package name, or the device was not asked yet.
    case unknown
    case notInstalled
    case installed
    /// A different build is on the device, with this version code.
    case differentVersion(Int)

    public static func of(_ entry: ApkLibraryEntry, installed: [String: Int]?) -> ApkInstallStatus {
        guard let installed, let package = entry.packageName else { return .unknown }
        guard let code = installed[package] else { return .notInstalled }
        // a device that does not report version codes says 0
        guard let wanted = entry.versionCode, code > 0, code != wanted else { return .installed }
        return .differentVersion(code)
    }
}

/// The apps the user keeps for installing again, copied into Deckhand's own folder so they stay when the download is
/// deleted. Each lives in a folder of its own with its icon and a small `entry.json`: nothing else indexes them.
public struct ApkLibrary: Sendable {
    public static let defaultDirectory = NSHomeDirectory() + "/Library/Application Support/Deckhand/APK Library"
    public static let acceptedExtensions = ["apk", "apks", "apkm", "xapk"]

    public let directory: String
    private let runner: any ShellRunner
    private let locateAapt2: @Sendable () -> String?
    private let temporaryDirectory: String

    public init(directory: String = ApkLibrary.defaultDirectory, runner: any ShellRunner,
                locateAapt2: @escaping @Sendable () -> String?, temporaryDirectory: String = NSTemporaryDirectory()) {
        self.directory = directory
        self.runner = runner
        self.locateAapt2 = locateAapt2
        self.temporaryDirectory = temporaryDirectory
    }

    public func entries() -> [ApkLibraryEntry] {
        let folders = (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return folders.compactMap { folder in
            (FileManager.default.contents(atPath: "\(directory)/\(folder)/entry.json"))
                .flatMap { try? decoder.decode(ApkLibraryEntry.self, from: $0) }
        }
        .sorted {
            let order = $0.label.localizedCaseInsensitiveCompare($1.label)
            return order == .orderedSame ? ($0.versionCode ?? 0) > ($1.versionCode ?? 0) : order == .orderedAscending
        }
    }

    public func filePath(of entry: ApkLibraryEntry) -> String { "\(directory)/\(entry.id)/\(entry.fileName)" }

    public func iconPath(of entry: ApkLibraryEntry) -> String? {
        entry.iconFile.map { "\(directory)/\(entry.id)/\($0)" }
    }

    public func remove(_ entry: ApkLibraryEntry) {
        try? FileManager.default.removeItem(atPath: "\(directory)/\(entry.id)")
    }

    /// Copies a build into the library. The same package and version code as one already there replaces it, so dropping a
    /// build twice does not make two entries, while another version of the same app is kept next to it.
    @discardableResult
    public func add(path: String) async throws -> ApkLibraryEntry {
        let fileName = (path as NSString).lastPathComponent
        guard let kind = ApkLibraryEntry.Kind(fileExtension: (fileName as NSString).pathExtension) else {
            throw ShellError(command: "library", exitCode: 1,
                             stderr: "\(fileName): only .apk, .apks, .apkm and .xapk files go in the library")
        }
        let work = "\(temporaryDirectory)/deckhand-library-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: work) }

        let read = try await metadata(of: path, kind: kind, work: work)
        let size = ((try? FileManager.default.attributesOfItem(atPath: path)[.size]) as? NSNumber)?.int64Value ?? 0
        let existing = entries().first {
            if let package = read.metadata?.packageName, let code = read.metadata?.versionCode {
                return $0.packageName == package && $0.versionCode == code
            }
            return $0.packageName == nil && $0.fileName == fileName && $0.size == size
        }

        let entry = ApkLibraryEntry(
            fileName: fileName, kind: kind, packageName: read.metadata?.packageName,
            label: read.metadata?.label ?? (fileName as NSString).deletingPathExtension,
            versionName: read.metadata?.versionName, versionCode: read.metadata?.versionCode,
            iconFile: read.icon.map { "icon." + ($0 as NSString).pathExtension.lowercased() }, size: size)
        let folder = "\(directory)/\(entry.id)"
        do {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            try FileManager.default.copyItem(atPath: path, toPath: "\(folder)/\(fileName)")
            if let icon = read.icon, let iconFile = entry.iconFile {
                try FileManager.default.copyItem(atPath: icon, toPath: "\(folder)/\(iconFile)")
            }
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(entry).write(to: URL(fileURLWithPath: "\(folder)/entry.json"), options: .atomic)
        } catch {
            try? FileManager.default.removeItem(atPath: folder)
            throw error
        }
        if let existing { remove(existing) }
        return entry
    }

    // MARK: Reading a build

    private struct Read {
        var metadata: ApkMetadata?
        /// A local file with the icon.
        var icon: String?
    }

    private func metadata(of path: String, kind: ApkLibraryEntry.Kind, work: String) async throws -> Read {
        switch kind {
        case .apk:
            return try await readApk(path, work: work)
        case .apkm, .xapk:
            let listing = try await archiveEntries(path)
            for name in ["info.json", "manifest.json"] where listing.contains(name) {
                let json = try await runner.run("/usr/bin/unzip", ["-p", path, name])
                if var found = ApkMetadata.parseBundleManifest(Data(json.utf8)) {
                    let iconName = found.iconPath.flatMap { listing.contains($0) ? $0 : nil } ?? (listing.contains("icon.png") ? "icon.png" : nil)
                    found.iconPath = iconName
                    return Read(metadata: found, icon: try await extract(iconName, from: path, into: work))
                }
            }
            // no manifest of its own: the base APK inside knows
            guard let base = Self.baseApk(in: listing, kind: kind), let file = try await extract(base, from: path, into: work) else {
                throw ShellError(command: "library", exitCode: 1, stderr: "No .apk found in \((path as NSString).lastPathComponent)")
            }
            return try await readApk(file, work: work)
        case .apks:
            let listing = try await archiveEntries(path)
            guard let base = Self.baseApk(in: listing, kind: kind), let file = try await extract(base, from: path, into: work) else {
                throw ShellError(command: "library", exitCode: 1, stderr: "No .apk found in \((path as NSString).lastPathComponent)")
            }
            return try await readApk(file, work: work)
        }
    }

    /// Without `aapt2` the build is still kept, under its file name.
    private func readApk(_ path: String, work: String) async throws -> Read {
        guard let aapt2 = locateAapt2() else { return Read(metadata: nil, icon: nil) }
        let output = try await runner.run(aapt2, ["dump", "badging", path])
        guard var found = ApkMetadata.parseBadging(output) else {
            throw ShellError(command: "library", exitCode: 1, stderr: "\((path as NSString).lastPathComponent) is not an Android app")
        }
        let listing = (try? await archiveEntries(path)) ?? []
        found.iconPath = found.iconPath ?? ApkMetadata.bestIcon(in: listing)
        return Read(metadata: found, icon: try? await extract(found.iconPath, from: path, into: work))
    }

    private func archiveEntries(_ path: String) async throws -> [String] {
        try await runner.run("/usr/bin/unzip", ["-Z1", path]).split(whereSeparator: \.isNewline).map(String.init)
    }

    /// Unpacks one file of an archive into `work`, and returns where it is.
    private func extract(_ name: String?, from archive: String, into work: String) async throws -> String? {
        guard let name else { return nil }
        let folder = "\(work)/\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try await runner.run("/usr/bin/unzip", ["-q", "-o", "-j", archive, Self.escapedForUnzip(name), "-d", folder])
        let file = "\(folder)/\((name as NSString).lastPathComponent)"
        return FileManager.default.fileExists(atPath: file) ? file : nil
    }

    /// `unzip` reads `*`, `?` and `[` in a name as a pattern.
    static func escapedForUnzip(_ name: String) -> String {
        var escaped = ""
        for character in name {
            if "*?[]\\".contains(character) { escaped.append("\\") }
            escaped.append(character)
        }
        return escaped
    }

    /// The APK inside a bundle that carries the app's manifest, rather than one of its configuration splits.
    static func baseApk(in listing: [String], kind: ApkLibraryEntry.Kind) -> String? {
        let apks = listing.filter { $0.lowercased().hasSuffix(".apk") }
        switch kind {
        case .apks:
            return apks.first { $0.hasSuffix("base-master.apk") } ?? apks.first { $0.hasPrefix("standalones/") }
                ?? apks.first { $0.hasSuffix("universal.apk") } ?? apks.first { $0.contains("base") } ?? apks.first
        default:
            let roots = apks.filter { !$0.contains("/") }
            return roots.first { $0 == "base.apk" }
                ?? roots.first { !$0.contains("config.") && !$0.contains("split_") } ?? roots.first ?? apks.first
        }
    }
}

extension AndroidSDK {
    /// The newest `aapt2` of the SDK's build-tools, which reads an APK's manifest.
    public func aapt2Path(listDirectory: (String) -> [String] = { (try? FileManager.default.contentsOfDirectory(atPath: $0)) ?? [] },
                   isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }) -> String? {
        listDirectory(root + "/build-tools")
            .sorted { $0.compare($1, options: .numeric) == .orderedDescending }
            .map { root + "/build-tools/\($0)/aapt2" }
            .first(where: isExecutable)
    }
}
