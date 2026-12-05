import Foundation
import Observation

@MainActor
@Observable
public final class ApkLibraryViewModel {
    public private(set) var entries: [ApkLibraryEntry] = []
    /// How many builds are being read and copied in.
    public private(set) var adding = 0
    /// What the last add said, for the screen that has no better place for it.
    public private(set) var message: DeviceToolsViewModel.Message?
    /// What a device has, by package name, for the device `installedDeviceId` names. Nil until it answers.
    public private(set) var installed: [String: Int]?
    public private(set) var installedDeviceId: String?

    private let runner: any ShellRunner
    private let locateSDK: @Sendable () -> AndroidSDK?
    private let directory: String
    private let temporaryDirectory: String

    public init(runner: any ShellRunner = ProcessShellRunner(), directory: String = ApkLibrary.defaultDirectory,
                temporaryDirectory: String = NSTemporaryDirectory(), locateSDK: @escaping @Sendable () -> AndroidSDK?) {
        self.runner = runner
        self.directory = directory
        self.temporaryDirectory = temporaryDirectory
        self.locateSDK = locateSDK
        reload()
    }

    private var library: ApkLibrary {
        let locate = locateSDK
        return ApkLibrary(directory: directory, runner: runner, locateAapt2: { locate()?.aapt2Path() },
                          temporaryDirectory: temporaryDirectory)
    }

    public func reload() {
        entries = library.entries()
    }

    public func filePath(of entry: ApkLibraryEntry) -> String { library.filePath(of: entry) }

    public func iconPath(of entry: ApkLibraryEntry) -> String? { library.iconPath(of: entry) }

    /// Whether some build was kept under its file name because `aapt2` was not there to read it.
    public var hasUnreadBuilds: Bool { entries.contains { $0.packageName == nil } }

    /// Puts the builds in the library, one after the other: what is not a build the library takes is named in the message.
    public func add(paths: [String]) async {
        guard !paths.isEmpty else { return }
        adding += 1
        defer { adding -= 1 }
        var added = 0
        var failures: [String] = []
        for path in paths {
            do {
                try await library.add(path: path)
                added += 1
            } catch {
                failures.append(ErrorMessage.friendly(error))
            }
            reload()
        }
        if let failure = failures.first {
            message = DeviceToolsViewModel.Message(
                text: failures.count > 1 ? "\(failure) (+\(failures.count - 1) more)" : failure, isError: true)
        } else {
            message = DeviceToolsViewModel.Message(text: added == 1 ? "Added to the library" : "Added \(added) apps to the library",
                                                   isError: false)
        }
    }

    public func remove(_ entry: ApkLibraryEntry) {
        library.remove(entry)
        reload()
    }

    public func dismissMessage() { message = nil }

    /// Asks a device what it has installed. Nothing is known until it answers, and a device that does not (it is stopped, or
    /// is not an Android one) leaves every app's status unknown.
    public func loadInstalled(for device: Device) async {
        if installedDeviceId != device.id {
            installed = nil
            installedDeviceId = device.id
        }
        guard device.platform == .android, device.state == .running, let sdk = locateSDK() else {
            installed = nil
            return
        }
        let versions = try? await EmulatorTools(runner: runner, sdk: sdk).installedVersions(device)
        // another device may have been asked for meanwhile
        guard installedDeviceId == device.id else { return }
        installed = versions
    }

    public func status(of entry: ApkLibraryEntry) -> ApkInstallStatus {
        ApkInstallStatus.of(entry, installed: installed)
    }
}
