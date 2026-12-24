import DriveNFS
import Foundation
import Testing
@testable import DeckhandCore

@Suite(.timeLimit(.minutes(1)))
struct DriveSettingsTests {
    @Test func theDefaultsAreTheOnesThatWereAskedFor() {
        let settings = DriveSettings()
        #expect(settings.baseFolder == "/Volumes")
        #expect(!settings.readOnly)
        #expect(settings.browsable)
        #expect(settings.thumbnails == .generate)
        #expect(settings.deviceRoot == "/storage/emulated/0")
        #expect(DriveSettings.fallbackBaseFolder == NSHomeDirectory() + "/Deckhand")
    }

    @Test func settingsSurviveAnEncodeAndDecode() throws {
        let settings = DriveSettings(baseFolder: "/Users/me/Phones", readOnly: true, browsable: false, thumbnails: .skip, deviceRoot: "/sdcard/DCIM",
                                     fileCacheMegabytes: 128, readCacheMegabytes: 32, maxCachedItems: 5000)
        let data = try JSONEncoder().encode(settings)
        #expect(try JSONDecoder().decode(DriveSettings.self, from: data) == settings)
    }

    @Test func missingAndOddFieldsFallBackToTheirDefaults() throws {
        #expect(try JSONDecoder().decode(DriveSettings.self, from: Data("{}".utf8)) == DriveSettings())
        let odd = #"{"baseFolder":"relative/path","deviceRoot":"sdcard","thumbnails":"sometimes","fileCacheMegabytes":-5,"maxCachedItems":3}"#
        let decoded = try JSONDecoder().decode(DriveSettings.self, from: Data(odd.utf8))
        #expect(decoded.baseFolder == "/Volumes")
        #expect(decoded.deviceRoot == "/storage/emulated/0")
        #expect(decoded.thumbnails == .generate)
        #expect(decoded.fileCacheMegabytes == 0)
        #expect(decoded.maxCachedItems == 1000)
    }

    @Test func theStoreKeepsTheSettingsInUserDefaults() throws {
        let suite = "dh-drive-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = DriveSettingsStore()
        #expect(store.load(from: defaults) == DriveSettings())
        let settings = DriveSettings(readOnly: true)
        store.save(settings, to: defaults)
        #expect(store.load(from: defaults) == settings)
    }

    @Test func theSettingsDecideTheMountOptions() {
        var settings = DriveSettings(readOnly: true, browsable: false)
        let arguments = NFSMount.arguments(port: 1234, mountPoint: "/Volumes/X", options: settings.mountOptions)
        #expect(arguments[1].contains("rdonly") && arguments[1].contains("nobrowse") && arguments[1].contains("soft"))
        settings = DriveSettings()
        let plain = NFSMount.arguments(port: 1234, mountPoint: "/Volumes/X", options: settings.mountOptions)
        #expect(!plain[1].contains("rdonly") && !plain[1].contains("nobrowse"))
        #expect(plain.last == "/Volumes/X")
    }

    @Test func theSettingsDecideTheCachesAndTheExport() {
        let settings = DriveSettings(readOnly: true, fileCacheMegabytes: 8, readCacheMegabytes: 2, maxCachedItems: 5000)
        #expect(settings.cacheConfiguration.chunkBudget == 8 << 20)
        #expect(settings.cacheConfiguration.maxItems == 5000)
        #expect(settings.exportOptions.readOnly)
        #expect(settings.exportOptions.readCacheSize == 2 << 20)
        #expect(settings.exportOptions.maxInodes == 5000)
    }
}

@Suite(.timeLimit(.minutes(1)))
struct DriveMountPointTests {
    private let log = DriveCallLog()

    private func choose(_ name: String, base: String = "/Volumes", reserved: [String] = [], mounted: [String] = [],
                        folders: FakeDriveFolders? = nil) throws -> String {
        try DriveMountPoints.choose(deviceName: name, base: base, reserved: reserved, mounted: mounted, folders: folders ?? FakeDriveFolders(log: log))
    }

    @Test func aNameIsMadeSafeForAFolder() {
        #expect(DriveMountPoints.folderName(for: "Pixel 8") == "Pixel 8")
        #expect(DriveMountPoints.folderName(for: "a/b:c") == "a-b-c")
        #expect(DriveMountPoints.folderName(for: "  .hidden  ") == "hidden")
        #expect(DriveMountPoints.folderName(for: "..") == "Android")
        #expect(DriveMountPoints.folderName(for: "") == "Android")
        #expect(DriveMountPoints.folderName(for: "line\nbreak\u{7}tab\t") == "line break tab")
        #expect(DriveMountPoints.folderName(for: "Pixel\u{0}8") == "Pixel 8")
        #expect(DriveMountPoints.folderName(for: String(repeating: "x", count: 500)).count == 64)
        #expect(DriveMountPoints.folderName(for: "it's \"quoted\" $(x)") == "it's \"quoted\" $(x)")
    }

    @Test func aNameThatIsTakenGetsANumber() throws {
        #expect(try choose("Pixel 8") == "/Volumes/Pixel 8")
        #expect(try choose("Pixel 8", reserved: ["/Volumes/Pixel 8"]) == "/Volumes/Pixel 8 2")
        #expect(try choose("Pixel 8", reserved: ["/Volumes/Pixel 8", "/Volumes/Pixel 8 2"]) == "/Volumes/Pixel 8 3")
        // the volumes of a Mac do not tell Pixel and pixel apart
        #expect(try choose("pixel 8", reserved: ["/Volumes/Pixel 8"]) == "/Volumes/pixel 8 2")
    }

    @Test func whatExistsAndHasThingsInItIsNeverUsed() throws {
        let folders = FakeDriveFolders(log: log)
        folders.set("/Volumes/Pixel 8", .occupied)
        folders.set("/Volumes/Pixel 8 2", .emptyFolder)
        #expect(try choose("Pixel 8", folders: folders) == "/Volumes/Pixel 8 2")
        folders.set("/Volumes/Pixel 8 2", .occupied)
        #expect(try choose("Pixel 8", folders: folders) == "/Volumes/Pixel 8 3")
    }

    @Test func aMountOfAnotherAppIsNeverUsedOrNestedIn() throws {
        #expect(try choose("NAS", mounted: ["/Volumes/NAS"]) == "/Volumes/NAS 2")
        #expect(try choose("Pixel", mounted: ["/Volumes/Pixel/inside"]) == "/Volumes/Pixel 2")   // it would hold a mount
        #expect(throws: DriveMountError.self) { try choose("Pixel", base: "/Volumes/NAS/phones", mounted: ["/Volumes/NAS"]) }
        #expect(throws: DriveMountError.self) { try choose("Pixel", base: "/Volumes/Pixel 8/x", reserved: ["/Volumes/Pixel 8"]) }
    }

    @Test func nothingIsMountedUnderTmp() throws {
        for base in ["/private/tmp", "/private/tmp/x", "/tmp", "/tmp/a/b", "/private/var/tmp", "/var/tmp/x", "/private/tmp/../tmp/y", "/"] {
            #expect(throws: DriveMountError.self, "\(base)") { try choose("Pixel", base: base) }
            #expect(DriveMountPoints.isForbidden(base), "\(base)")
        }
        #expect(!DriveMountPoints.isForbidden("/Volumes"))
        #expect(!DriveMountPoints.isForbidden("/private/tmpfoo"))
        #expect(!DriveMountPoints.isForbidden("/Users/me/Deckhand"))
    }

    @Test func theBaseFolderIsTheSettingsOneOrTheFallback() throws {
        let folders = FakeDriveFolders(log: log)
        #expect(try DriveMountPoints.baseFolder(for: DriveSettings(), folders: folders) == "/Volumes")
        folders.setCreatable([DriveSettings.fallbackBaseFolder])
        #expect(try DriveMountPoints.baseFolder(for: DriveSettings(), folders: folders) == DriveSettings.fallbackBaseFolder)
        folders.setCreatable(["/Users/me/Phones"])
        #expect(try DriveMountPoints.baseFolder(for: DriveSettings(baseFolder: "/Users/me/Phones"), folders: folders) == "/Users/me/Phones")
        folders.setCreatable([])
        #expect(throws: DriveMountError.self) { try DriveMountPoints.baseFolder(for: DriveSettings(), folders: folders) }
        folders.setCreatable(["/private/tmp/x", DriveSettings.fallbackBaseFolder])
        #expect(try DriveMountPoints.baseFolder(for: DriveSettings(baseFolder: "/private/tmp/x"), folders: folders) == DriveSettings.fallbackBaseFolder)
    }

    @Test func pathsAreComparedAsTheMacDoes() {
        #expect(DriveMountPoints.same("/Volumes/Pixel 8", "/volumes/pixel 8/"))
        #expect(DriveMountPoints.same("/Volumes/é", "/Volumes/e\u{301}"))
        #expect(!DriveMountPoints.same("/Volumes/Pixel 8", "/Volumes/Pixel 8 2"))
        #expect(DriveMountPoints.isInside("/Volumes/A/b", folder: "/Volumes/A"))
        #expect(!DriveMountPoints.isInside("/Volumes/AB", folder: "/Volumes/A"))
        #expect(DriveMountPoints.normalize("/a//b/./c/../d/") == "/a/b/d")
    }
}
