import Testing
@testable import DeckhandCore

private let stage = ["a", "b", "c"]

@Test func nothingChosenShowsEveryDevice() {
    let selection = DeviceSelection()
    #expect(selection.isAll)
    #expect(stage.allSatisfy(selection.shows))
}

@Test func soloShowsOneDeviceAndTheSameAgainShowsAll() {
    var selection = DeviceSelection()
    selection.solo("b")
    #expect(selection.shows("b") && !selection.shows("a"))
    selection.solo("a")
    #expect(selection.shows("a") && !selection.shows("b"))
    selection.solo("a")
    #expect(selection.isAll)
}

@Test func hidingOneDeviceKeepsTheOthers() {
    var selection = DeviceSelection()
    selection.toggle("b", among: stage)
    #expect(selection.only == ["a", "c"])
    selection.toggle("b", among: stage)
    #expect(selection.isAll)   // everyone shows again
}

@Test func hidingTheLastDeviceThatShowsShowsEveryDeviceRatherThanNone() {
    var selection: DeviceSelection = ["a"]
    selection.toggle("a", among: stage)
    #expect(selection.isAll)
}

@Test func showingAnotherDeviceAddsItToTheOnesChosen() {
    var selection: DeviceSelection = ["a"]
    selection.toggle("c", among: stage)
    #expect(selection.only == ["a", "c"])
}

@Test func aDeviceThatLeavesTheStageIsForgotten() {
    var selection: DeviceSelection = ["a", "b"]
    selection.forget("a")
    #expect(selection.only == ["b"])
    selection.forget("b")
    #expect(selection.isAll)
}

@Test func revealingAHiddenDeviceAddsItAndLeavesTheOthers() {
    var selection: DeviceSelection = ["a"]
    selection.reveal("c", among: stage)
    #expect(selection.only == ["a", "c"])
    selection.reveal("a", among: stage)
    #expect(selection.only == ["a", "c"])
}
