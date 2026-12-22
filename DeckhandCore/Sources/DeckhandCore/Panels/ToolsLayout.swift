import Foundation

/// How the tools of a device are offered in the column: as a grid of tiles with the tool that is chosen under it, and when the column
/// is too short to show both, as less: tiles without their group captions, a single row of icons, or a menu. What fits is worked out
/// from the size of the tiles, so that it is the same wherever the column is (the popover, the window) and can be tested.
public enum ToolsPickerMode: Equatable, Sendable {
    /// Tiles in groups with the name of each group.
    case grid
    /// The same tiles, without the names of the groups.
    case plain
    /// One row of icons, with a menu at its end for the ones that do not fit.
    case strip
    /// One button that opens the list.
    case menu
}

public enum ToolsLayout {
    public static let tileHeight = 54.0
    public static let tileMinWidth = 72.0
    public static let spacing = 6.0
    public static let captionHeight = 16.0
    public static let groupSpacing = 8.0
    public static let stripHeight = 38.0
    public static let menuHeight = 30.0
    /// What the tool that is chosen is given at the least: a card of the tools is a few lines of controls.
    public static let minimumPanelHeight = 200.0
    /// What is given to a column that is so short that nothing else fits: the panel gets what is left of it.
    public static let minimumPanelHeightWithMenu = 120.0

    /// How many tiles go side by side in a column of this width.
    public static func columns(forWidth width: Double) -> Int {
        max(2, Int((width + spacing) / (tileMinWidth + spacing)))
    }

    /// The tiles of a group as rows of `columns`.
    public static func rows(of count: Int, columns: Int) -> Int { count <= 0 ? 0 : (count + columns - 1) / columns }

    /// The height of the tiles of every group together.
    public static func gridHeight(groupSizes: [Int], columns: Int, captions: Bool) -> Double {
        let sizes = groupSizes.filter { $0 > 0 }
        guard !sizes.isEmpty else { return 0 }
        var total = 0.0
        for size in sizes {
            let rows = Double(rows(of: size, columns: columns))
            total += rows * tileHeight + (rows - 1) * spacing
            if captions { total += captionHeight + spacing }
        }
        // between the groups: the space of a group, and with no captions the space of a row
        total += Double(sizes.count - 1) * (captions ? groupSpacing : spacing)
        return total
    }

    /// The most that fits: the grid with captions when the panel under it keeps its minimum, then without them, then one row of icons,
    /// then a menu. `width` and `availableHeight` are of the whole column, less its padding.
    public static func mode(availableHeight: Double, width: Double, groupSizes: [Int]) -> ToolsPickerMode {
        let columns = columns(forWidth: width)
        // the gap between the tiles and the panel under them
        let gap = spacing
        if availableHeight - gridHeight(groupSizes: groupSizes, columns: columns, captions: true) - gap >= minimumPanelHeight { return .grid }
        if availableHeight - gridHeight(groupSizes: groupSizes, columns: columns, captions: false) - gap >= minimumPanelHeight { return .plain }
        if availableHeight - stripHeight - gap >= minimumPanelHeight { return .strip }
        return .menu
    }
}
