import AppKit
import DeckhandCore
import SwiftUI

enum Clipboard {
    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

/// The name, identifier and properties of a device, each with a button that copies it: a name to paste into `emulator -avd`, a serial
/// into `adb -s`, a UDID into `simctl`. What the list of devices knows shows at once; what the running device says follows.
struct DeviceInfoView: View {
    let device: Device
    @State private var info: DeviceInfo?
    @State private var copied: String?

    private var entries: [DeviceInfo.Entry] { info?.entries ?? DeviceInfoReader.basics(of: device) }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                ToolButton(title: "Copy Name", systemImage: "doc.on.doc") { copy(device.name, as: "Name") }
                ToolButton(title: "Copy All", systemImage: "doc.on.doc") { copy(DeviceInfo(entries: entries).text, as: "All") }
                if let copied { Text("Copied \(copied)").font(.system(size: 11)).foregroundStyle(.secondary) }
                Spacer(minLength: 0)
            }
            ForEach(entries) { entry in row(entry) }
        }
        .task(id: "\(device.id)|\(device.state)") {
            info = nil
            info = await DeviceInfoReader(locateSDK: { Preferences.locateSDK() }).read(device)
        }
    }

    private func row(_ entry: DeviceInfo.Entry) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(entry.label).font(.system(size: 11)).foregroundStyle(.secondary).frame(width: 78, alignment: .leading)
            Text(entry.value).font(.system(size: 11)).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button { copy(entry.value, as: entry.label) } label: { Image(systemName: "doc.on.doc").font(.system(size: 10)) }
                .buttonStyle(.plain).foregroundStyle(.secondary).help("Copy \(entry.label)")
        }
    }

    private func copy(_ text: String, as label: String) {
        Clipboard.copy(text)
        copied = label
        Task {
            try? await Task.sleep(for: .seconds(2))
            if copied == label { copied = nil }
        }
    }
}
