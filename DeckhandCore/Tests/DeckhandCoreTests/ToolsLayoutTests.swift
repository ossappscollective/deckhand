import Testing
@testable import DeckhandCore

@Suite("Tools column layout")
struct ToolsLayoutTests {
    /// The groups of an Android emulator: Run (4), Conditions (6), Look and capture (3), Device (2).
    private let emulator = [4, 6, 3, 2]

    @Test("tiles go side by side as many as the width has room for, and never fewer than two")
    func columns() {
        #expect(ToolsLayout.columns(forWidth: 320) == 4)
        #expect(ToolsLayout.columns(forWidth: 400) == 5)
        #expect(ToolsLayout.columns(forWidth: 600) == 7)
        #expect(ToolsLayout.columns(forWidth: 100) == 2)
        #expect(ToolsLayout.columns(forWidth: 0) == 2)
        #expect(ToolsLayout.rows(of: 0, columns: 4) == 0)
        #expect(ToolsLayout.rows(of: 4, columns: 4) == 1)
        #expect(ToolsLayout.rows(of: 5, columns: 4) == 2)
        #expect(ToolsLayout.rows(of: 9, columns: 4) == 3)
    }

    @Test("the height of the tiles is their rows, the gaps between them, and with captions the name of each group")
    func heights() {
        let tile: Double = ToolsLayout.tileHeight
        let gap: Double = ToolsLayout.spacing
        let caption: Double = ToolsLayout.captionHeight
        // one group of four in a row: a tile
        let oneRow = ToolsLayout.gridHeight(groupSizes: [4], columns: 4, captions: false)
        #expect(oneRow == tile)
        // the same with its caption and the gap under it
        let withCaption = ToolsLayout.gridHeight(groupSizes: [4], columns: 4, captions: true)
        let expectedWithCaption: Double = tile + caption + gap
        #expect(withCaption == expectedWithCaption)
        // five tiles are two rows
        let twoRows = ToolsLayout.gridHeight(groupSizes: [5], columns: 4, captions: false)
        let expectedTwoRows: Double = tile * 2 + gap
        #expect(twoRows == expectedTwoRows)
        // the emulator without captions: five rows of tiles, one gap between the two rows of a group, three between the groups
        let all = ToolsLayout.gridHeight(groupSizes: emulator, columns: 4, captions: false)
        let expectedAll: Double = tile * 5 + gap * 4
        #expect(all == expectedAll)
        // groups with nothing in them are not there
        let withEmpty = ToolsLayout.gridHeight(groupSizes: [4, 0, 3], columns: 4, captions: false)
        let without = ToolsLayout.gridHeight(groupSizes: [4, 3], columns: 4, captions: false)
        #expect(withEmpty == without)
        #expect(ToolsLayout.gridHeight(groupSizes: [], columns: 4, captions: true) == 0)
    }

    @Test("a tall column has the grid with its captions, and a shorter one gives them up first")
    func modes() {
        let full = ToolsLayout.gridHeight(groupSizes: emulator, columns: 4, captions: true)
        let plain = ToolsLayout.gridHeight(groupSizes: emulator, columns: 4, captions: false)
        #expect(full > plain)
        let panel = ToolsLayout.minimumPanelHeight + ToolsLayout.spacing
        #expect(ToolsLayout.mode(availableHeight: 900, width: 320, groupSizes: emulator) == .grid)
        #expect(ToolsLayout.mode(availableHeight: full + panel, width: 320, groupSizes: emulator) == .grid)
        #expect(ToolsLayout.mode(availableHeight: full + panel - 1, width: 320, groupSizes: emulator) == .plain)
        #expect(ToolsLayout.mode(availableHeight: plain + panel, width: 320, groupSizes: emulator) == .plain)
        #expect(ToolsLayout.mode(availableHeight: plain + panel - 1, width: 320, groupSizes: emulator) == .strip)
        #expect(ToolsLayout.mode(availableHeight: ToolsLayout.stripHeight + panel, width: 320, groupSizes: emulator) == .strip)
        #expect(ToolsLayout.mode(availableHeight: ToolsLayout.stripHeight + panel - 1, width: 320, groupSizes: emulator) == .menu)
        #expect(ToolsLayout.mode(availableHeight: 0, width: 320, groupSizes: emulator) == .menu)
    }

    @Test("a wider column has fewer rows, so the grid fits in less height")
    func wider() {
        let narrow = ToolsLayout.gridHeight(groupSizes: [4, 6, 3, 2], columns: ToolsLayout.columns(forWidth: 320), captions: true)
        let wide = ToolsLayout.gridHeight(groupSizes: [4, 6, 3, 2], columns: ToolsLayout.columns(forWidth: 640), captions: true)
        #expect(wide < narrow)
        // a height the narrow column cannot have the grid in is one the wide one can
        let middle: Double = (narrow + wide) / 2
        let panel: Double = ToolsLayout.minimumPanelHeight + ToolsLayout.spacing
        let between: Double = middle + panel
        #expect(ToolsLayout.mode(availableHeight: between, width: 320, groupSizes: [4, 6, 3, 2]) != .grid)
        #expect(ToolsLayout.mode(availableHeight: between, width: 640, groupSizes: [4, 6, 3, 2]) == .grid)
    }

    @Test("a device with few tools keeps the grid in a short column")
    func fewTools() {
        // a physical phone: a handful of tools in two groups
        #expect(ToolsLayout.mode(availableHeight: 420, width: 320, groupSizes: [3, 2]) == .grid)
        #expect(ToolsLayout.mode(availableHeight: 420, width: 320, groupSizes: [4, 6, 3, 2]) != .grid)
    }
}
