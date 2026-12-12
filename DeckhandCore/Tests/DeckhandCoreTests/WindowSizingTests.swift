import CoreGraphics
import Testing
@testable import DeckhandCore

private let chrome = CGSize(width: 0, height: 52)

@Test func onlyADragOfACornerChangesBothSides() {
    let current = CGSize(width: 300, height: 700)
    #expect(WindowSizing.isCornerDrag(proposed: CGSize(width: 340, height: 740), current: current))
    #expect(!WindowSizing.isCornerDrag(proposed: CGSize(width: 340, height: 700), current: current))
    #expect(!WindowSizing.isCornerDrag(proposed: CGSize(width: 300, height: 650), current: current))
}

@Test func aCornerDragStartsWithoutAJump() {
    let current = CGSize(width: 300, height: 700)
    let size = WindowSizing.scaled(proposed: CGSize(width: 301, height: 701), current: current, chrome: chrome, bar: 36,
                                   minimum: CGSize(width: 200, height: 300))
    #expect(abs(size.width - 301) < 2 && abs(size.height - 701) < 2)
}

@Test func aCornerDragKeepsTheShapeOfThePictureItStartedWith() {
    let current = CGSize(width: 300, height: 52 + 36 + 600)   // the picture is 300 x 600
    let size = WindowSizing.scaled(proposed: CGSize(width: 450, height: 700), current: current, chrome: chrome, bar: 36,
                                   minimum: CGSize(width: 100, height: 100))
    let picture = CGSize(width: size.width - chrome.width, height: size.height - chrome.height - 36)
    #expect(abs(picture.width / picture.height - 0.5) < 0.0001)
}

@Test func aSizeBelowTheMinimumKeepsTheShape() {
    let current = CGSize(width: 300, height: 52 + 36 + 600)
    let size = WindowSizing.scaled(proposed: CGSize(width: 100, height: 200), current: current, chrome: chrome, bar: 36,
                                   minimum: CGSize(width: 220, height: 360))
    #expect(size.width >= 220 - 0.001 && size.height >= 360 - 0.001)
    #expect(abs(size.width / (size.height - 52 - 36) - 0.5) < 0.0001)
}

@Test func theWindowWidthForAPictureWithoutTheToolsColumnIsThePicturesWidth() {
    #expect(WindowSizing.detailWidth(pictureHeight: 800, aspect: 0.5, showsInspector: false,
                                     inspectorWidth: 400, inspectorMinimum: 340) == 400)
}

@Test func withTheToolsColumnTheWindowAddsItsWidthToThePicture() {
    #expect(WindowSizing.detailWidth(pictureHeight: 800, aspect: 0.5, showsInspector: true,
                                     inspectorWidth: 400, inspectorMinimum: 340) == 800)
    #expect(WindowSizing.detailWidth(pictureHeight: 800, aspect: 0.5, showsInspector: true,
                                     inspectorWidth: 400, inspectorMinimum: 640) == 1040)
}

@Test func aGrowingWindowGivesTheExtraToTheToolsColumn() {
    let small = WindowSizing.split(total: 800, preferredMirror: 400, mirrorMinimum: 220, inspectorMinimum: 340)
    let big = WindowSizing.split(total: 1000, preferredMirror: 400, mirrorMinimum: 220, inspectorMinimum: 340)
    #expect(small.mirror == 400 && small.inspector == 400)
    #expect(big.mirror == 400 && big.inspector == 600)
}

@Test func aShrinkingWindowTakesFromTheToolsColumnBeforeThePicture() {
    let column = WindowSizing.split(total: 740, preferredMirror: 400, mirrorMinimum: 220, inspectorMinimum: 340)
    #expect(column.mirror == 400 && column.inspector == 340)
    let picture = WindowSizing.split(total: 600, preferredMirror: 400, mirrorMinimum: 220, inspectorMinimum: 340)
    #expect(picture.mirror == 260 && picture.inspector == 340)
    let least = WindowSizing.split(total: 500, preferredMirror: 400, mirrorMinimum: 220, inspectorMinimum: 340)
    #expect(least.mirror == 220)
}
