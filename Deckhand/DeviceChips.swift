import AppKit
import DeckhandCore
import SwiftUI

/// A device of the stage as a panel lists it.
struct PanelDevice: Identifiable {
    let device: Device
    let tint: Color

    var id: String { device.id }
}

/// One chip for each device on the stage, above the log or the requests: click one to see that device alone (again to see
/// them all), ⌘-click to show or hide it and keep the others as they are. `accessory` is for what a panel adds to its chips.
/// The filter of a panel is the focused device's, so that device always shows: hiding it moves the focus to one that shows.
struct DeviceChips<Accessory: View>: View {
    let devices: [PanelDevice]
    @Binding var selection: DeviceSelection
    let focus: String?
    let onFocus: (String) -> Void
    @ViewBuilder var accessory: (PanelDevice) -> Accessory

    var body: some View {
        HStack(spacing: 5) {
            Text("Show").font(.system(size: 11)).foregroundStyle(.secondary)
            ForEach(devices) { chip($0) }
            Spacer(minLength: 0)
        }
    }

    private func chip(_ entry: PanelDevice) -> some View {
        let isShown = selection.shows(entry.id)
        return HStack(spacing: 5) {
            RoundedRectangle(cornerRadius: 3).fill(entry.tint).frame(width: 9, height: 9)
            PlatformBadge(device: entry.device, size: 11)
            Text(entry.device.name).font(.system(size: 11)).lineLimit(1)
            accessory(entry)
        }
        .padding(.leading, 6)
        .padding(.trailing, 8)
        .padding(.vertical, 2)
        .background(isShown && !selection.isAll ? Color.accentColor.opacity(0.18) : Color.clear, in: Capsule())
        .overlay(Capsule().strokeBorder(isShown && !selection.isAll ? Color.accentColor.opacity(0.6) : Color.secondary.opacity(0.3)))
        .opacity(isShown ? 1 : 0.45)
        .contentShape(Capsule())
        .onTapGesture { choose(entry) }
        .help("Click to see only \(entry.device.name), ⌘-click to show or hide it")
    }

    private func choose(_ entry: PanelDevice) {
        if NSApp.currentEvent?.modifierFlags.contains(.command) == true {
            selection.toggle(entry.id, among: devices.map(\.id))
        } else {
            selection.solo(entry.id)
        }
        if let focus, !selection.shows(focus), let next = devices.first(where: { selection.shows($0.id) }) { onFocus(next.id) }
    }
}

extension DeviceChips where Accessory == EmptyView {
    init(devices: [PanelDevice], selection: Binding<DeviceSelection>, focus: String?, onFocus: @escaping (String) -> Void) {
        self.init(devices: devices, selection: selection, focus: focus, onFocus: onFocus, accessory: { _ in EmptyView() })
    }
}
