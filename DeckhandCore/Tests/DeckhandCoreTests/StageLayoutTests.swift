import CoreGraphics
import Testing
@testable import DeckhandCore

private let portrait: CGFloat = 9 / 19.5
private let landscape: CGFloat = 4 / 3

private func item(_ id: String, _ aspect: CGFloat, bar: CGFloat = 36, minimumWidth: CGFloat = 0) -> StageItem {
    StageItem(id: id, aspect: aspect, bar: bar, minimumWidth: minimumWidth)
}

@Test func aSinglePaneIsCentredAndAsBigAsTheHeightAllows() {
    let layout = StageLayout.make(items: [item("a", portrait)], in: CGSize(width: 800, height: 600))
    let cell = layout.cells[0]
    #expect(abs(layout.pictureHeight - 538) < 0.001)
    #expect(abs(cell.picture.width - portrait * 538) < 0.001)
    #expect(abs(cell.frame.midX - 400) < 0.001)
    #expect(cell.frame.height == 600)
}

@Test func aSinglePaneInANarrowWindowIsLimitedByTheWidth() {
    let layout = StageLayout.make(items: [item("a", portrait)], in: CGSize(width: 200, height: 900))
    #expect(abs(layout.cells[0].picture.width - 200) < 0.001)
    // centred in the height that is left over
    #expect(abs(layout.cells[0].frame.midY - 450) < 0.001)
}

@Test func twoPhonesInAWideWindowStandSideBySide() {
    let layout = StageLayout.make(items: [item("a", portrait), item("b", portrait)], in: CGSize(width: 800, height: 600))
    #expect(layout.arrangement == .row)
    #expect(layout.order == ["a", "b"])
    #expect(layout.cells[0].picture.minY == layout.cells[1].picture.minY)
    #expect(layout.cells[0].picture.maxX < layout.cells[1].picture.minX + 0.001)
}

@Test func twoPhonesInATallNarrowWindowAreStacked() {
    let layout = StageLayout.make(items: [item("a", portrait), item("b", portrait)], in: CGSize(width: 300, height: 1000))
    #expect(layout.arrangement == .column)
    #expect(layout.cells[0].picture.minY < layout.cells[1].picture.minY)
    #expect(layout.cells[0].picture.minX == layout.cells[1].picture.minX)
}

@Test func everyPictureHasTheSameHeightAndItsOwnShape() {
    let layout = StageLayout.make(items: [item("a", portrait), item("b", landscape), item("c", portrait)],
                                  in: CGSize(width: 1000, height: 600))
    let heights = Set(layout.cells.map { ($0.picture.height * 1000).rounded() })
    #expect(heights.count == 1)
    for (cell, aspect) in zip(layout.cells, [portrait, landscape, portrait]) {
        #expect(abs(cell.picture.width / cell.picture.height - aspect) < 0.0001)
    }
}

@Test func nothingIsLargerThanTheAvailableSpace() {
    let size = CGSize(width: 640, height: 480)
    for shape in StageArrangement.allCases {
        let layout = StageLayout.make(items: [item("a", portrait), item("b", landscape), item("c", portrait), item("d", landscape)],
                                      in: size, arrangement: shape, autoOrder: true)
        for cell in layout.cells {
            #expect(cell.frame.minX >= -0.001 && cell.frame.maxX <= size.width + 0.001)
            #expect(cell.frame.minY >= -0.001 && cell.frame.maxY <= size.height + 0.001)
        }
    }
}

@Test func fourPanesAreTwoByTwoWhenAGridIsAsked() {
    let items = (0..<4).map { item("d\($0)", portrait) }
    let layout = StageLayout.make(items: items, in: CGSize(width: 900, height: 900), arrangement: .grid)
    #expect(layout.rows == [["d0", "d1"], ["d2", "d3"]])
    #expect(layout.cells[0].picture.minY == layout.cells[1].picture.minY)
    #expect(layout.cells[2].picture.minY > layout.cells[0].picture.maxY)
}

@Test func threePanesInAGridLeaveTheLastOneAlone() {
    let items = (0..<3).map { item("d\($0)", portrait) }
    let layout = StageLayout.make(items: items, in: CGSize(width: 900, height: 900), arrangement: .grid)
    #expect(layout.rows == [["d0", "d1"], ["d2"]])
    // the one on its own row is centred
    #expect(abs(layout.cells[2].frame.midX - 450) < 0.001)
}

@Test func anAskedArrangementIsKeptWhateverIsBigger() {
    let items = [item("a", portrait), item("b", portrait)]
    let layout = StageLayout.make(items: items, in: CGSize(width: 800, height: 600), arrangement: .column)
    #expect(layout.arrangement == .column)
    #expect(layout.rows == [["a"], ["b"]])
}

@Test func autoPicksTheArrangementWithTheBiggestPictures() {
    let items = [item("a", portrait), item("b", landscape), item("c", portrait), item("d", landscape)]
    for size in [CGSize(width: 700, height: 700), CGSize(width: 1400, height: 500), CGSize(width: 400, height: 1200)] {
        let auto = StageLayout.make(items: items, in: size)
        for shape in [StageArrangement.row, .column, .grid] {
            #expect(auto.pictureArea >= StageLayout.make(items: items, in: size, arrangement: shape).pictureArea - 0.5)
        }
    }
}

@Test func theOrderGivenIsKeptUnlessAnotherOneIsBetter() {
    let items = [item("a", portrait), item("b", landscape), item("c", portrait), item("d", landscape)]
    // two by two, each row a phone and a tablet: no other order beats it
    let layout = StageLayout.make(items: items, in: CGSize(width: 700, height: 700), autoOrder: true)
    #expect(layout.order == ["a", "b", "c", "d"])
}

@Test func autoOrderGroupsShapesToMakeThePicturesBigger() {
    // two phones then two tablets, in a tall window: a phone and a tablet on each row is bigger than phones on top
    let items = [item("p1", portrait), item("p2", portrait), item("t1", landscape), item("t2", landscape)]
    let size = CGSize(width: 600, height: 900)
    let kept = StageLayout.make(items: items, in: size, arrangement: .grid, autoOrder: false)
    let ordered = StageLayout.make(items: items, in: size, arrangement: .grid, autoOrder: true)
    #expect(ordered.pictureArea > kept.pictureArea * 1.5)
    #expect(kept.order == ["p1", "p2", "t1", "t2"])
    #expect(Set(ordered.rows[0].map { $0.hasPrefix("p") }).count == 2)
}

@Test func autoOrderLeavesThePanesAloneForAGainTooSmallToSee() {
    // another order makes the pictures about 4% bigger: not worth moving panes about
    let items = [item("a", 0.8), item("b", 0.79), item("c", 0.4), item("d", 0.48)]
    let size = CGSize(width: 450, height: 700)
    let kept = StageLayout.make(items: items, in: size, arrangement: .grid, autoOrder: false)
    let layout = StageLayout.make(items: items, in: size, arrangement: .grid, autoOrder: true)
    #expect(layout.order == ["a", "b", "c", "d"])
    #expect(layout.pictureArea == kept.pictureArea)
}

@Test func withoutAutoOrderThePanesNeverChangePlaces() {
    let items = [item("a", portrait), item("b", landscape), item("c", portrait)]
    let layout = StageLayout.make(items: items, in: CGSize(width: 600, height: 800), autoOrder: false)
    #expect(layout.order == ["a", "b", "c"])
}

@Test func theCellNearestToAPointTellsWhereADraggedPaneWouldLand() {
    let items = [item("a", portrait), item("b", portrait)]
    let layout = StageLayout.make(items: items, in: CGSize(width: 800, height: 600), arrangement: .row)
    #expect(layout.nearestCell(to: CGPoint(x: 10, y: 300))?.id == "a")
    #expect(layout.nearestCell(to: CGPoint(x: 790, y: 300))?.id == "b")
    #expect(layout.cell(at: CGPoint(x: 5, y: 5)) == nil)
}

@Test func moreThanFourPanesAreLeftOut() {
    let items = (0..<6).map { item("d\($0)", portrait) }
    #expect(StageLayout.make(items: items, in: CGSize(width: 900, height: 900)).cells.count == 4)
}

@Test func noPanesIsNoLayout() {
    let layout = StageLayout.make(items: [], in: CGSize(width: 900, height: 900))
    #expect(layout.cells.isEmpty)
}

@Test func aWindowTooSmallForTheChromeGivesPicturesOfNoSize() {
    let layout = StageLayout.make(items: [item("a", portrait)], in: CGSize(width: 300, height: 40))
    #expect(layout.pictureHeight == 0)
}

@Test func aPaneIsAsWideAsItsButtonsNeedAndItsPictureIsCentred() {
    let items = [item("a", portrait, minimumWidth: 200), item("b", portrait, minimumWidth: 200)]
    let layout = StageLayout.make(items: items, in: CGSize(width: 500, height: 400), arrangement: .row)
    for cell in layout.cells {
        #expect(abs(cell.frame.width - 200) < 0.001)
        #expect(abs(cell.picture.midX - cell.frame.midX) < 0.001)
        #expect(cell.picture.width < cell.frame.width)
    }
    #expect(layout.cells[0].frame.maxX < layout.cells[1].frame.minX + 0.001)
}

@Test func aPaneNeverOverlapsItsNeighbourWhateverTheButtonsNeed() {
    let items = [item("a", portrait, minimumWidth: 200), item("b", landscape, minimumWidth: 200), item("c", portrait, minimumWidth: 200)]
    for width in [300.0, 450, 700, 1000] {
        let layout = StageLayout.make(items: items, in: CGSize(width: width, height: 500), arrangement: .row)
        for (left, right) in zip(layout.cells, layout.cells.dropFirst()) {
            #expect(left.frame.maxX <= right.frame.minX + 0.001)
        }
    }
}

@Test func aWidePictureIsNotMadeNarrowerByButtonsThatFit() {
    let wide = [item("a", landscape, minimumWidth: 100)]
    let plain = [item("a", landscape)]
    let size = CGSize(width: 600, height: 500)
    #expect(StageLayout.make(items: wide, in: size).pictureHeight == StageLayout.make(items: plain, in: size).pictureHeight)
}

@Test func buttonsThatCannotAllFitLeaveThePicturesTheirShape() {
    let items = [item("a", portrait, minimumWidth: 300), item("b", portrait, minimumWidth: 300)]
    let layout = StageLayout.make(items: items, in: CGSize(width: 400, height: 600), arrangement: .row)
    #expect(layout.pictureHeight > 0)
    for cell in layout.cells { #expect(abs(cell.picture.width / cell.picture.height - portrait) < 0.0001) }
}

// MARK: Sizing the stage

@Test func theNaturalSizeOfARowIsItsPicturesSideBySide() {
    let size = StageLayout.naturalSize(of: [item("a", portrait), item("b", landscape)], shape: .row, pictureHeight: 600)
    #expect(size.width == (portrait * 600 + landscape * 600 + 1).rounded(.up))
    #expect(size.height == CGFloat(26 + 600 + 36))
}

@Test func theNaturalSizeOfAColumnStacksTheHeaders() {
    let size = StageLayout.naturalSize(of: [item("a", portrait), item("b", portrait)], shape: .column, pictureHeight: 500)
    #expect(size.height == CGFloat(2 * (26 + 500 + 36) + 1))
    #expect(size.width == (portrait * 500).rounded(.up))
}

@Test func theNaturalSizeKeepsTheWidthOfAPaneThatNeedsItsButtons() {
    let size = StageLayout.naturalSize(of: [item("a", portrait, minimumWidth: 300)], shape: .row, pictureHeight: 200, header: 0)
    #expect(size.width == 300)
}

@Test func aStageOfTheNaturalSizeKeepsThePictureHeight() {
    let items = [item("a", portrait), item("b", portrait), item("c", landscape)]
    for shape in [StageArrangement.row, .grid, .column] {
        let size = StageLayout.naturalSize(of: items, shape: shape, pictureHeight: 480)
        let layout = StageLayout.make(items: items, in: size, arrangement: shape)
        #expect(layout.pictureHeight >= 479.9)
    }
}

@Test func fitKeepsThePictureHeightWhenTheScreenHasRoom() {
    let items = [item("a", portrait), item("b", portrait)]
    let fit = StageLayout.fit(items: items, arrangement: .auto, pictureHeight: 600, mayShrink: false) { $0.width <= 3000 && $0.height <= 2000 }
    #expect(fit?.pictureHeight == 600)
    #expect(fit?.shape == .row)
}

@Test func fitGivesNothingWhenThePicturesWouldNotFitAndMayNotShrink() {
    let items = [item("a", portrait), item("b", portrait)]
    #expect(StageLayout.fit(items: items, arrangement: .auto, pictureHeight: 900, mayShrink: false) { $0.height <= 800 } == nil)
}

@Test func fitShrinksThePicturesToTheScreenWhenAllowed() {
    let items = [item("a", portrait), item("b", portrait)]
    let fit = StageLayout.fit(items: items, arrangement: .row, pictureHeight: 900, mayShrink: true) { $0.height <= 800 && $0.width <= 3000 }
    #expect(fit != nil)
    #expect(fit!.size.height <= 800)
    #expect(fit!.pictureHeight > 700)
}

@Test func fitPicksAnotherShapeWhenOnlyThatOneFits() {
    let items = [item("a", portrait), item("b", portrait)]
    // too narrow for two side by side at this height, tall enough for two stacked
    let fit = StageLayout.fit(items: items, arrangement: .auto, pictureHeight: 400, mayShrink: false) { $0.width <= 200 && $0.height <= 1400 }
    #expect(fit?.shape == .column)
}

@Test func fitHonoursAChosenArrangement() {
    let items = [item("a", portrait), item("b", portrait)]
    let fit = StageLayout.fit(items: items, arrangement: .column, pictureHeight: 300, mayShrink: false) { _ in true }
    #expect(fit?.shape == .column)
}
