import AppKit
import DeckhandCore
import SwiftUI

/// The tools of a device, each a tile of the grid with its panel under it.
enum ToolSection: String, CaseIterable, Hashable {
    case apps, install, url, share, library, drive
    case location, display, accessibility, network, notifications, permissions, camera, hardware
    case capture, design
    case tools, device

    enum Group: CaseIterable {
        case run, conditions, look, device

        var title: String {
            switch self {
            case .run: "Run"
            case .conditions: "Conditions"
            case .look: "Look & capture"
            case .device: "Device"
            }
        }
    }

    var group: Group {
        switch self {
        case .apps, .install, .url, .share, .library, .drive: .run
        case .location, .display, .accessibility, .network, .notifications, .permissions, .camera, .hardware: .conditions
        case .capture, .design: .look
        case .tools, .device: .device
        }
    }

    var symbol: String {
        switch self {
        case .apps: "square.grid.2x2"
        case .install: "square.and.arrow.down"
        case .url: "link"
        case .share: "square.and.arrow.up"
        case .library: "shippingbox"
        case .drive: "externaldrive"
        case .location: "location"
        case .display: "paintbrush"
        case .accessibility: "accessibility"
        case .network: "gauge.with.dots.needle.33percent"
        case .notifications: "bell"
        case .permissions: "hand.raised"
        case .camera: "video"
        case .hardware: "cpu"
        case .capture: "camera"
        case .design: "ruler"
        case .tools: "terminal"
        case .device: "iphone"
        }
    }

    /// The name on the panel.
    func title(for device: Device) -> String {
        switch self {
        case .apps: "Apps"
        case .install: "Install App"
        case .url: "Open URL"
        case .share: "Share"
        case .library: "APK Library"
        case .drive: "Drive"
        case .location: "Location"
        case .display: "Display & Developer"
        case .accessibility: "Accessibility"
        case .network: "Network"
        case .notifications: "Notifications"
        case .permissions: "Permissions & Language"
        case .camera: "Camera"
        case .hardware: device.platform == .ios ? "Face ID & Touch ID" : "Emulator"
        case .capture: "Capture"
        case .design: "Design"
        case .tools: "Tools"
        case .device: "Device"
        }
    }

    /// The name under a tile, which has room for about ten letters.
    func shortTitle(for device: Device) -> String {
        switch self {
        case .install: "Install"
        case .library: "Library"
        case .notifications: "Notify"
        case .permissions: "Permissions"
        case .hardware: device.platform == .ios ? "Face ID" : "Emulator"
        case .display: "Display"
        case .accessibility: "Access"
        default: title(for: device)
        }
    }

    /// The one platform that has this tool, which its tile says with the platform's logo; nil for a tool both have.
    var onlyPlatform: Platform? {
        switch self {
        case .share, .library, .drive: .android
        default: nil
        }
    }

    /// Whether the tool lives on the screen and does not work on the device that is chosen, and so is not dimmed with the others
    /// when the device is not running.
    var worksWithoutDevice: Bool { self == .library || self == .device }
}

/// Something of a tool is on, which a tile says with a dot: a recording, a capture, a mock-up over the screen.
enum ToolBadge {
    case recording
    case active
}

extension ToolSection {
    /// The glyph of the tile: the drive's own while it is mounted, with a link line under it.
    func symbol(badge: ToolBadge?) -> String {
        self == .drive && badge == .active ? "externaldrive.connected.to.line.below" : symbol
    }
}

/// The grid of tools, or what takes its place when the column is too short for it and the panel of the tool under it.
struct ToolsPicker: View {
    let mode: ToolsPickerMode
    let groups: [(group: ToolSection.Group, sections: [ToolSection])]
    let width: CGFloat
    let device: Device
    let selected: ToolSection?
    let pinned: ToolSection?
    let badge: (ToolSection) -> ToolBadge?
    /// A tile was clicked: with ⌥ it asks for a second panel.
    let choose: (ToolSection, Bool) -> Void

    var body: some View {
        switch mode {
        case .grid, .plain: grid
        case .strip: strip
        case .menu: menu
        }
    }

    // MARK: Tiles

    private var grid: some View {
        let columns = ToolsLayout.columns(forWidth: Double(width))
        let spacing = CGFloat(ToolsLayout.spacing)
        let tile = (width - spacing * CGFloat(columns - 1)) / CGFloat(columns)
        return VStack(alignment: .leading, spacing: CGFloat(mode == .grid ? ToolsLayout.groupSpacing : ToolsLayout.spacing)) {
            ForEach(groups.filter { !$0.sections.isEmpty }, id: \.group) { entry in
                VStack(alignment: .leading, spacing: spacing) {
                    if mode == .grid {
                        Text(entry.group.title.uppercased())
                            .font(.system(size: 9.5, weight: .semibold))
                            .tracking(0.6)
                            .foregroundStyle(.secondary)
                            .frame(height: CGFloat(ToolsLayout.captionHeight) - spacing, alignment: .bottom)
                    }
                    ForEach(Array(stride(from: 0, to: entry.sections.count, by: columns)), id: \.self) { start in
                        HStack(spacing: spacing) {
                            ForEach(entry.sections[start..<min(start + columns, entry.sections.count)], id: \.self) { section in
                                ToolTile(section: section, title: section.shortTitle(for: device), help: section.title(for: device), isSelected: section == selected,
                                         isPinned: section == pinned, badge: badge(section)) { choose(section, NSEvent.modifierFlags.contains(.option)) }
                                    .frame(width: tile, height: CGFloat(ToolsLayout.tileHeight))
                            }
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Less

    private var all: [ToolSection] { groups.flatMap(\.sections) }

    /// One row of icons. What does not fit goes in a menu at its end: the row used to scroll sideways, which a mouse cannot do, and the
    /// tools past the edge could not be reached.
    private var strip: some View {
        let tile: CGFloat = 34
        let spacing: CGFloat = 4
        let capacity = max(1, Int((width + spacing) / (tile + spacing)))
        let overflows = all.count > capacity
        var shown = Array(all.prefix(overflows ? capacity - 1 : capacity))
        // the tool that is chosen stays in sight
        if overflows, let selected, !shown.contains(selected), !shown.isEmpty { shown[shown.count - 1] = selected }
        let hidden = all.filter { !shown.contains($0) }
        return HStack(spacing: spacing) {
            ForEach(shown, id: \.self) { section in
                ToolTile(section: section, title: nil, help: section.title(for: device), isSelected: section == selected, isPinned: section == pinned,
                         badge: badge(section)) { choose(section, NSEvent.modifierFlags.contains(.option)) }
                    .frame(width: tile, height: CGFloat(ToolsLayout.stripHeight) - 6)
                    .help(section.title(for: device))
            }
            if !hidden.isEmpty {
                Menu {
                    ForEach(hidden, id: \.self) { section in
                        Button { choose(section, false) } label: { Label(section.title(for: device), systemImage: section.symbol) }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 14))
                        .frame(width: tile, height: CGFloat(ToolsLayout.stripHeight) - 6)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .frame(width: tile)
                .help("More tools")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: CGFloat(ToolsLayout.stripHeight))
    }

    private var menu: some View {
        Menu {
            ForEach(groups.filter { !$0.sections.isEmpty }, id: \.group) { entry in
                Section(entry.group.title) {
                    ForEach(entry.sections, id: \.self) { section in
                        Button { choose(section, false) } label: {
                            Label(section.title(for: device) + (section == selected ? "  ✓" : ""), systemImage: section.symbol)
                        }
                    }
                }
            }
        } label: {
            Label(selected.map { $0.title(for: device) } ?? "Tools", systemImage: selected?.symbol ?? "wrench.and.screwdriver")
                .font(.system(size: 12, weight: .medium))
        }
        .menuStyle(.borderlessButton)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: CGFloat(ToolsLayout.menuHeight))
        .help("Choose a tool")
    }
}

struct ToolTile: View {
    let section: ToolSection
    /// Nil for a tile of icon alone.
    let title: String?
    let help: String
    let isSelected: Bool
    let isPinned: Bool
    let badge: ToolBadge?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: section.symbol(badge: badge))
                    .font(.system(size: title == nil ? 14 : 17))
                    .frame(height: 20)
                if let title {
                    Text(title)
                        .font(.system(size: 10.5))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .foregroundStyle(isSelected ? Color.accentColor : Color.primary.opacity(0.85))
            .background(RoundedRectangle(cornerRadius: 8).fill(isSelected ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.05)))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(isSelected ? Color.accentColor : (isPinned ? Color.accentColor.opacity(0.5) : Color(nsColor: .separatorColor)),
                                                                    style: StrokeStyle(lineWidth: isSelected ? 1.5 : 1, dash: isPinned && !isSelected ? [3, 2] : [])))
            .overlay(alignment: .topLeading) {
                if let only = section.onlyPlatform {
                    PlatformMark(platform: only, size: title == nil ? 8 : 10).padding(3)
                }
            }
            .overlay(alignment: .topTrailing) {
                if let badge {
                    Circle()
                        .fill(badge == .recording ? Color.red : Color.green)
                        .frame(width: 7, height: 7)
                        .padding(5)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .help(help + (section.onlyPlatform.map { $0 == .ios ? " (iOS only)" : " (Android only)" } ?? "") + (isPinned ? " (kept open)" : ""))
        .accessibilityLabel(title ?? help)
        .accessibilityValue(badge == .recording ? "Recording" : (badge == .active ? "On" : ""))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
