import AppKit
import DeckhandCore
import SwiftUI

/// The Drives tab of Settings. What is set here is used from the next time a drive is mounted or a device is shown in Finder.
struct DriveSettingsForm: View {
    @Environment(DriveController.self) private var drive
    @State private var deviceFolder = ""

    var body: some View {
        @Bindable var model = drive.model
        locationSection(model)
        behaviourSection($model.settings)
        cacheSection($model.settings)
        deviceFolderSection(model)
        Section {
            Text(drive.mountedCount == 0
                 ? "A change is used from the next time a drive is mounted or a device is shown in Finder."
                 : "A change is used from the next time a drive is mounted or a device is shown in Finder: drives that are mounted now keep their settings until they are ejected.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: Where

    private func locationSection(_ model: DriveViewModel) -> some View {
        Section("Where drives appear") {
            HStack {
                Text("Folder")
                Spacer()
                Text(Self.shown(model.settings.baseFolder)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                Button("Choose…") {
                    FilePicker.chooseDirectory { model.settings.baseFolder = $0 }
                }
                Button("Use Default") { model.settings.baseFolder = DriveSettings.defaultBaseFolder }
                    .disabled(model.settings.baseFolder == DriveSettings.defaultBaseFolder)
            }
            Text(Self.explanation(of: model.settings))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    /// Which folder is in effect, and why: the one that is set, or the one in the home folder when this user cannot create folders there.
    private static func explanation(of settings: DriveSettings) -> String {
        let wanted = DriveMountPoints.normalize(settings.baseFolder)
        let fallback = DriveMountPoints.normalize(DriveSettings.fallbackBaseFolder)
        guard let effective = try? DriveMountPoints.baseFolder(for: settings, folders: SystemDriveFolders()) else {
            return "Drives cannot be mounted in \(shown(wanted)) or in \(shown(fallback)): this user cannot create folders in either. Choose another folder."
        }
        if effective == wanted {
            if wanted == DriveSettings.defaultBaseFolder {
                return "In effect: \(shown(effective)). Drives mounted there are listed under Locations in Finder's sidebar."
            }
            return "In effect: \(shown(effective)), the folder you chose. Each drive gets a folder of its own named after the device."
        }
        let reason = wanted == DriveSettings.defaultBaseFolder
            ? "This user cannot create folders in /Volumes (on a Mac it belongs to the system)"
            : "\(shown(wanted)) cannot be used (this user cannot create folders there, or it is a place a drive must not be mounted)"
        return "In effect: \(shown(effective)). \(reason), so drives appear in your home folder instead. Choose another folder to change that."
    }

    private static func shown(_ path: String) -> String {
        (path as NSString).abbreviatingWithTildeInPath
    }

    // MARK: How

    private func behaviourSection(_ settings: Binding<DriveSettings>) -> some View {
        Section("Drives") {
            Toggle("Read-only", isOn: settings.readOnly)
            Text("Nothing can be changed on the device through a drive or a Finder location: no saving, deleting or renaming.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Toggle("Show drives in Finder's sidebar", isOn: settings.browsable)
            Text("Off keeps a drive out of the sidebar and the desktop. Open it from Deckhand (Open in Finder) or by its folder.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Picker("Thumbnails", selection: settings.thumbnails) {
                Text("Make thumbnails").tag(DriveThumbnailPolicy.generate)
                Text("Skip thumbnails").tag(DriveThumbnailPolicy.skip)
            }
            Text("A thumbnail reads part of every file in a folder, which over adb is slow in a folder of photos and keeps Finder from showing the files that matter. Skipping them shows plain icons and opens folders faster.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func cacheSection(_ settings: Binding<DriveSettings>) -> some View {
        Section("Memory") {
            Picker("File cache for each device", selection: settings.fileCacheMegabytes) {
                ForEach(Self.options([16, 32, 64, 128, 256, 512], including: settings.wrappedValue.fileCacheMegabytes), id: \.self) {
                    Text("\($0) MB").tag($0)
                }
            }
            Picker("Read-ahead for each drive", selection: settings.readCacheMegabytes) {
                ForEach(Self.options([4, 8, 16, 32, 64], including: settings.wrappedValue.readCacheMegabytes), id: \.self) {
                    Text("\($0) MB").tag($0)
                }
            }
            Text("Content that was read or saved is kept in memory, so a file opened twice is fetched once. A bigger cache makes browsing and saving faster and uses more memory while the device is shown.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private static func options(_ presets: [Int], including current: Int) -> [Int] {
        Array(Set(presets + [current])).sorted()
    }

    // MARK: Which folder of the device

    private func deviceFolderSection(_ model: DriveViewModel) -> some View {
        Section("On the device") {
            HStack {
                TextField("Start at", text: $deviceFolder, prompt: Text(DriveSettings.defaultDeviceRoot))
                    .onSubmit { commitDeviceFolder(model) }
                Button("Use Default") {
                    model.settings.deviceRoot = DriveSettings.defaultDeviceRoot
                    deviceFolder = DriveSettings.defaultDeviceRoot
                }
                .disabled(model.settings.deviceRoot == DriveSettings.defaultDeviceRoot && deviceFolder == DriveSettings.defaultDeviceRoot)
            }
            .onAppear { deviceFolder = model.settings.deviceRoot }
            Text("The folder of the device that a drive and a Finder location start at, as a path that begins with /. The default is the shared storage, where Android keeps photos, downloads and documents. Press Return to apply it. Android keeps other folders from an app that is not root, so a path outside the shared storage may be empty.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func commitDeviceFolder(_ model: DriveViewModel) {
        let path = DriveMountPoints.normalize(deviceFolder.trimmingCharacters(in: .whitespaces))
        guard path.hasPrefix("/"), path != "/" else {
            deviceFolder = model.settings.deviceRoot
            return
        }
        model.settings.deviceRoot = path
        deviceFolder = path
    }
}
