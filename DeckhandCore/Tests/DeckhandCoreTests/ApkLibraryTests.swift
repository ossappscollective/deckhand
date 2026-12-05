import Foundation
import Testing
@testable import DeckhandCore

@Suite("APK library")
struct ApkLibraryTests {
    private let badging = """
        package: name='com.example.app' versionCode='42' versionName='1.4.2' platformBuildVersionName='14'
        sdkVersion:'24'
        application-label:'Example App'
        application-label-fr:'Exemple'
        application-icon-160:'res/mipmap-mdpi-v4/ic_launcher.png'
        application-icon-640:'res/mipmap-xxxhdpi-v4/ic_launcher.png'
        application-icon-65534:'res/mipmap-anydpi-v26/ic_launcher.xml'
        application: label='Example App' icon='res/mipmap-anydpi-v26/ic_launcher.xml'
        """

    @Test func badgingGivesPackageVersionNameAndTheSharpestPictureIcon() throws {
        let metadata = try #require(ApkMetadata.parseBadging(badging))
        #expect(metadata == ApkMetadata(packageName: "com.example.app", label: "Example App", versionName: "1.4.2",
                                        versionCode: 42, iconPath: "res/mipmap-xxxhdpi-v4/ic_launcher.png"))
    }

    @Test func badgingWithoutAPackageIsNotAnApp() {
        #expect(ApkMetadata.parseBadging("ERROR: could not process archive") == nil)
    }

    @Test func badgingUnescapesAQuoteInTheLabel() throws {
        let metadata = try #require(ApkMetadata.parseBadging("package: name='a.b' versionCode='1'\napplication-label:'Bob\\'s App'"))
        #expect(metadata.label == "Bob's App")
        #expect(metadata.versionName == nil)
    }

    @Test func apkmInfoGivesTheAppsDetails() throws {
        let json = #"{"apkm_version":4,"app_name":"Reader","pname":"com.reader","versioncode":900,"release_version":"9.0"}"#
        let metadata = try #require(ApkMetadata.parseBundleManifest(Data(json.utf8)))
        #expect(metadata == ApkMetadata(packageName: "com.reader", label: "Reader", versionName: "9.0", versionCode: 900))
    }

    @Test func xapkManifestGivesTheAppsDetails() throws {
        let json = #"{"xapk_version":2,"package_name":"com.game","name":"Game","version_code":"12","version_name":"2.1","icon":"icon.png"}"#
        let metadata = try #require(ApkMetadata.parseBundleManifest(Data(json.utf8)))
        #expect(metadata == ApkMetadata(packageName: "com.game", label: "Game", versionName: "2.1", versionCode: 12, iconPath: "icon.png"))
    }

    @Test func aManifestWithoutAPackageIsIgnored() {
        #expect(ApkMetadata.parseBundleManifest(Data(#"{"name":"x"}"#.utf8)) == nil)
        #expect(ApkMetadata.parseBundleManifest(Data("not json".utf8)) == nil)
    }

    @Test func theBestIconIsTheSharpestPlainLauncherPicture() {
        let files = ["res/mipmap-hdpi-v4/ic_launcher.png", "res/mipmap-xxhdpi-v4/ic_launcher.png",
                     "res/mipmap-xxxhdpi-v4/ic_launcher_round.png", "res/mipmap-xxxhdpi-v4/ic_launcher_foreground.png",
                     "res/drawable/splash.png", "classes.dex"]
        #expect(ApkMetadata.bestIcon(in: files) == "res/mipmap-xxhdpi-v4/ic_launcher.png")
        #expect(ApkMetadata.bestIcon(in: ["res/drawable/splash.png"]) == nil)
    }

    @Test func theBaseApkIsTheOneWithTheManifest() {
        #expect(ApkLibrary.baseApk(in: ["config.en.apk", "base.apk", "config.xxhdpi.apk"], kind: .apkm) == "base.apk")
        #expect(ApkLibrary.baseApk(in: ["config.en.apk", "com.app.apk", "split_config.arm64.apk"], kind: .xapk) == "com.app.apk")
        #expect(ApkLibrary.baseApk(in: ["splits/base-master.apk", "splits/base-xxhdpi.apk", "toc.pb"], kind: .apks) == "splits/base-master.apk")
        #expect(ApkLibrary.baseApk(in: ["standalones/standalone-arm64.apk", "toc.pb"], kind: .apks) == "standalones/standalone-arm64.apk")
        #expect(ApkLibrary.baseApk(in: ["toc.pb"], kind: .apks) == nil)
    }

    @Test func statusComparesTheDevicesVersionWithTheLibraryOnes() {
        let entry = ApkLibraryEntry(fileName: "a.apk", kind: .apk, packageName: "com.a", label: "A", versionName: "1",
                                    versionCode: 10, iconFile: nil, size: 1)
        #expect(ApkInstallStatus.of(entry, installed: nil) == .unknown)
        #expect(ApkInstallStatus.of(entry, installed: [:]) == .notInstalled)
        #expect(ApkInstallStatus.of(entry, installed: ["com.a": 10]) == .installed)
        #expect(ApkInstallStatus.of(entry, installed: ["com.a": 0]) == .installed)
        #expect(ApkInstallStatus.of(entry, installed: ["com.a": 7]) == .differentVersion(7))
        var unread = entry
        unread.packageName = nil
        #expect(ApkInstallStatus.of(unread, installed: [:]) == .unknown)
    }

    @Test func installedVersionsAreReadFromThePackageList() {
        let output = "package:com.a versionCode:10\npackage:com.b versionCode:2 \npackage:com.old\n"
        #expect(EmulatorTools.parseVersionedPackages(output) == ["com.a": 10, "com.b": 2, "com.old": 0])
    }

    @Test func theNewestBuildToolsProvideAapt2() {
        let sdk = AndroidSDK(root: "/sdk")
        let path = sdk.aapt2Path(listDirectory: { _ in ["34.0.0", "9.0.0", "36.1.0"] }, isExecutable: { $0.hasSuffix("/aapt2") })
        #expect(path == "/sdk/build-tools/36.1.0/aapt2")
        #expect(sdk.aapt2Path(listDirectory: { _ in [] }, isExecutable: { _ in true }) == nil)
    }

    // MARK: The store

    private func makeSource(_ name: String, in folder: String, bytes: Int = 16) throws -> String {
        let path = "\(folder)/\(name)"
        try Data(count: bytes).write(to: URL(fileURLWithPath: path))
        return path
    }

    private func scratch() throws -> String {
        let folder = NSTemporaryDirectory() + "deckhand-library-test-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        return folder
    }

    @Test func addingAnApkKeepsItWithItsDetails() async throws {
        let scratch = try scratch()
        defer { try? FileManager.default.removeItem(atPath: scratch) }
        let source = try makeSource("example.apk", in: scratch)
        let runner = MockShellRunner()
        runner.responses["/sdk/aapt2 dump badging \(source)"] = .success(badging)
        runner.responses["/usr/bin/unzip -Z1 \(source)"] = .success("AndroidManifest.xml\nclasses.dex\n")
        let library = ApkLibrary(directory: "\(scratch)/library", runner: runner, locateAapt2: { "/sdk/aapt2" },
                                 temporaryDirectory: scratch)

        let entry = try await library.add(path: source)

        #expect(entry.packageName == "com.example.app")
        #expect(entry.label == "Example App")
        #expect(entry.versionDescription == "1.4.2 (42)")
        #expect(FileManager.default.fileExists(atPath: library.filePath(of: entry)))
        #expect(library.entries().map(\.id) == [entry.id])
    }

    @Test func theSameVersionAddedAgainReplacesItAndAnotherVersionStaysBeside() async throws {
        let scratch = try scratch()
        defer { try? FileManager.default.removeItem(atPath: scratch) }
        let source = try makeSource("example.apk", in: scratch)
        let runner = MockShellRunner()
        runner.responses["/sdk/aapt2 dump badging \(source)"] = .success(badging)
        let library = ApkLibrary(directory: "\(scratch)/library", runner: runner, locateAapt2: { "/sdk/aapt2" },
                                 temporaryDirectory: scratch)

        let first = try await library.add(path: source)
        let second = try await library.add(path: source)
        #expect(library.entries().map(\.id) == [second.id])
        #expect(!FileManager.default.fileExists(atPath: library.filePath(of: first)))

        runner.responses["/sdk/aapt2 dump badging \(source)"] = .success(badging.replacing("versionCode='42'", with: "versionCode='43'"))
        try await library.add(path: source)
        #expect(library.entries().compactMap(\.versionCode) == [43, 42])
    }

    @Test func withoutAapt2ABuildIsKeptUnderItsFileName() async throws {
        let scratch = try scratch()
        defer { try? FileManager.default.removeItem(atPath: scratch) }
        let source = try makeSource("My Build.apk", in: scratch)
        let library = ApkLibrary(directory: "\(scratch)/library", runner: MockShellRunner(), locateAapt2: { nil },
                                 temporaryDirectory: scratch)

        let entry = try await library.add(path: source)

        #expect(entry.label == "My Build")
        #expect(entry.packageName == nil)
        #expect(ApkInstallStatus.of(entry, installed: [:]) == .unknown)
    }

    @Test func anApkmGetsItsDetailsFromItsInfoFileWithoutAapt2() async throws {
        let scratch = try scratch()
        defer { try? FileManager.default.removeItem(atPath: scratch) }
        let source = try makeSource("reader.apkm", in: scratch)
        let runner = MockShellRunner()
        runner.responses["/usr/bin/unzip -Z1 \(source)"] = .success("base.apk\nconfig.en.apk\ninfo.json\n")
        runner.responses["/usr/bin/unzip -p \(source) info.json"] =
            .success(#"{"app_name":"Reader","pname":"com.reader","versioncode":900,"release_version":"9.0"}"#)
        let library = ApkLibrary(directory: "\(scratch)/library", runner: runner, locateAapt2: { nil }, temporaryDirectory: scratch)

        let entry = try await library.add(path: source)

        #expect(entry.kind == .apkm)
        #expect(entry.packageName == "com.reader")
        #expect(entry.versionDescription == "9.0 (900)")
    }

    @Test func otherFilesDoNotGoInTheLibrary() async throws {
        let scratch = try scratch()
        defer { try? FileManager.default.removeItem(atPath: scratch) }
        let source = try makeSource("notes.txt", in: scratch)
        let library = ApkLibrary(directory: "\(scratch)/library", runner: MockShellRunner(), locateAapt2: { nil },
                                 temporaryDirectory: scratch)

        await #expect(throws: ShellError.self) { try await library.add(path: source) }
        #expect(library.entries().isEmpty)
    }
}
