import Foundation
import Testing
@testable import DeckhandCore

@MainActor
private func freshDefaults() -> UserDefaults {
    let suite = "HubWorkspaceTests-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defaults.removePersistentDomain(forName: suite)
    return defaults
}

@MainActor
@Test func showingADeviceReplacesTheStage() {
    let workspace = HubWorkspace()
    workspace.add("a")
    workspace.add("b")
    workspace.show("c")
    #expect(workspace.stage == ["c"])
    #expect(workspace.focus == "c")
}

@MainActor
@Test func addingPutsTheDeviceLastAndFocusesIt() {
    let workspace = HubWorkspace()
    workspace.show("a")
    workspace.add("b")
    #expect(workspace.stage == ["a", "b"])
    #expect(workspace.focus == "b")
    workspace.add("a")
    #expect(workspace.stage == ["a", "b"])
    #expect(workspace.focus == "a")
}

@MainActor
@Test func aFullStageLosesItsOldestPaneThatIsNotFocused() {
    let workspace = HubWorkspace()
    for id in ["a", "b", "c", "d"] { workspace.add(id) }
    #expect(workspace.isFull)
    workspace.focus("a")
    workspace.add("e")
    #expect(workspace.stage == ["a", "c", "d", "e"])
    #expect(workspace.focus == "e")
}

@MainActor
@Test func removingTheFocusedPaneFocusesItsNeighbour() {
    let workspace = HubWorkspace()
    for id in ["a", "b", "c"] { workspace.add(id) }
    workspace.focus("b")
    workspace.remove("b")
    #expect(workspace.stage == ["a", "c"])
    #expect(workspace.focus == "c")
    workspace.remove("c")
    #expect(workspace.focus == "a")
    workspace.remove("a")
    #expect(workspace.focus == nil)
}

@MainActor
@Test func removingAnotherPaneKeepsTheFocus() {
    let workspace = HubWorkspace()
    for id in ["a", "b"] { workspace.add(id) }
    workspace.remove("a")
    #expect(workspace.focus == "b")
}

@MainActor
@Test func onlyAPaneOnTheStageCanTakeTheFocus() {
    let workspace = HubWorkspace()
    workspace.show("a")
    workspace.focus("zzz")
    #expect(workspace.focus == "a")
}

@MainActor
@Test func movingAPaneByHandTurnsAutoOrderOff() {
    let workspace = HubWorkspace()
    for id in ["a", "b", "c"] { workspace.add(id) }
    #expect(workspace.autoOrder)
    workspace.move("c", to: 0)
    #expect(workspace.stage == ["c", "a", "b"])
    #expect(!workspace.autoOrder)
}

@MainActor
@Test func aDropTakesWhatIsShownAsTheOrderToKeep() {
    let workspace = HubWorkspace()
    for id in ["a", "b"] { workspace.add(id) }
    workspace.autoOrder = true
    // auto order may have shown another order than the one kept: dropping in place takes what is shown as the order
    workspace.arrange(order: ["b", "a"])
    #expect(workspace.stage == ["b", "a"])
    workspace.autoOrder = true
    workspace.arrange(order: ["b", "a"])
    #expect(!workspace.autoOrder)
}

@MainActor
@Test func anOrderOfOtherPanesIsRefused() {
    let workspace = HubWorkspace()
    for id in ["a", "b"] { workspace.add(id) }
    workspace.arrange(order: ["a", "x"])
    #expect(workspace.stage == ["a", "b"])
    #expect(workspace.autoOrder)
}

@MainActor
@Test func devicesThatAreGoneLeaveTheStage() {
    let workspace = HubWorkspace()
    for id in ["a", "b", "c"] { workspace.add(id) }
    workspace.prune(keeping: ["a", "c"])
    #expect(workspace.stage == ["a", "c"])
}

@MainActor
@Test func theWorkspaceIsRememberedBetweenLaunches() {
    let defaults = freshDefaults()
    let first = HubWorkspace(defaults: defaults)
    first.add("a")
    first.add("b")
    first.add("c")
    first.focus("b")
    first.arrangement = .grid
    first.move("c", to: 0)

    let second = HubWorkspace(defaults: defaults)
    #expect(second.stage == ["c", "a", "b"])
    #expect(second.focus == "b")
    #expect(second.arrangement == .grid)
    #expect(!second.autoOrder)
}

@MainActor
@Test func theSingleDeviceOfAnOlderVersionBecomesTheStage() {
    let defaults = freshDefaults()
    defaults.set("old-device", forKey: "hubSelection")
    let workspace = HubWorkspace(defaults: defaults)
    #expect(workspace.stage == ["old-device"])
    #expect(workspace.focus == "old-device")
}

@MainActor
@Test func aRememberedFocusThatIsNotOnTheStageFallsBackToTheFirstPane() {
    let defaults = freshDefaults()
    defaults.set(try? JSONEncoder().encode(["a", "b"]), forKey: "hubStage")
    defaults.set("gone", forKey: "hubFocus")
    #expect(HubWorkspace(defaults: defaults).focus == "a")
}

@MainActor
@Test func eachPaneKeepsItsColourWhileItIsOnTheStage() {
    let workspace = HubWorkspace()
    for id in ["a", "b", "c"] { workspace.add(id) }
    #expect(Set(workspace.stage.compactMap(workspace.tint(of:))).count == 3)
    let b = workspace.tint(of: "b")
    workspace.move("c", to: 0)
    workspace.remove("a")
    #expect(workspace.tint(of: "b") == b)
    #expect(workspace.tint(of: "a") == nil)
}

@MainActor
@Test func aNewPaneTakesTheColourThatIsFree() {
    let workspace = HubWorkspace()
    for id in ["a", "b", "c"] { workspace.add(id) }
    let freed = workspace.tint(of: "b")
    workspace.remove("b")
    workspace.add("d")
    #expect(workspace.tint(of: "d") == freed)
}

@MainActor
@Test func fourPanesUseFourDifferentColours() {
    let workspace = HubWorkspace()
    for id in ["a", "b", "c", "d"] { workspace.add(id) }
    #expect(Set(workspace.tints.values) == [0, 1, 2, 3])
}
