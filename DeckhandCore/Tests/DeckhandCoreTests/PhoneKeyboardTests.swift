import Foundation
import Testing
@testable import DeckhandCore

@Suite struct PhoneKeyboardTests {
    /// The letters keyboard of a French iPhone as `describe-ui` gave it (labels of the keys, identifiers of the others), in pixels.
    private func keyboard(capitals: Bool = false, extra: [ScreenElement] = []) -> ScreenTree {
        var elements = extra
        func key(_ label: String, _ x: Int, _ y: Int, id: String? = nil) {
            elements.append(ScreenElement(role: "Button", label: label, identifier: id, x: x, y: y, width: 100, height: 160, interactive: true))
        }
        for (row, letters) in ["azertyuiop", "qsdfghjklm", "wxcvbn"].enumerated() {
            for (index, letter) in letters.enumerated() {
                key(capitals ? letter.uppercased() : String(letter), 10 + index * 110, 1700 + row * 160)
            }
        }
        key("majuscule", 10, 2020, id: "shift")
        key("supprimer", 1000, 2020, id: "delete")
        key("nombres", 10, 2180, id: "more")
        key("espace", 300, 2180, id: "space")
        key("rechercher", 900, 2180, id: "Search")
        key("Emoji", 10, 2340)
        // what is on the page above the keyboard is not a key
        elements.append(ScreenElement(role: "Button", label: "A", x: 10, y: 400, width: 100, height: 100, interactive: true))
        return ScreenTree(size: ScreenSize(width: 1170, height: 2532), app: "Réglages", elements: elements)
    }

    private func layout(capitals: Bool = false) throws -> PhoneKeyboardLayout {
        try #require(PhoneKeyboardLayout(tree: keyboard(capitals: capitals)))
    }

    @Test func theKeysAreReadByWhatTheyAreNotByTheLanguage() throws {
        let layout = try layout()
        #expect(layout.hasLetters && !layout.isUppercase)
        #expect(layout.shift != nil && layout.delete != nil && layout.more != nil && layout.space != nil && layout.action != nil)
        // the letter A of the page, over the keyboard, is not the key
        #expect(layout.characters["a"] == .init(x: 60, y: 1780))
        #expect(try self.layout(capitals: true).isUppercase)
    }

    @Test func noKeyboardMeansNoLayout() {
        let page = ScreenTree(size: ScreenSize(width: 1170, height: 2532), app: nil,
                              elements: [ScreenElement(role: "Button", label: "A", x: 0, y: 2000, width: 50, height: 50, interactive: true)])
        #expect(PhoneKeyboardLayout(tree: page) == nil)
    }

    @Test func lowerCaseLettersAndSpacesAreTouchesOfTheirKeys() throws {
        let layout = try layout()
        let plan = PhoneKeyboard.plan("ab a", layout: layout, shifted: false)
        #expect(plan.touches.map(\.name) == ["a", "b", "space", "a"])
        #expect(plan.consumed == 4 && plan.stop == .done && plan.shifted == false)
    }

    @Test func aCapitalTouchesShiftFirstAndOnlyThatOnce() throws {
        let layout = try layout()
        let plan = PhoneKeyboard.plan("Hi", layout: layout, shifted: false)
        #expect(plan.touches.map(\.name) == ["shift", "H", "i"])
        // the keyboard starts with the shift key down (after a sentence): no touch, and it comes up
        let down = PhoneKeyboard.plan("ab", layout: try self.layout(capitals: true), shifted: true)
        #expect(down.touches.map(\.name) == ["shift", "a", "b"])
        let capital = PhoneKeyboard.plan("Ab", layout: try self.layout(capitals: true), shifted: true)
        #expect(capital.touches.map(\.name) == ["A", "b"])
    }

    @Test func aSentencesEndMakesThePhoneLookAtItsShiftAgain() throws {
        let layout = try layout()
        // a full stop is not on the letters layer: the plan stops there, with the letters before it typed
        let plan = PhoneKeyboard.plan("ok. yes", layout: layout, shifted: false)
        #expect(plan.touches.map(\.name) == ["o", "k"] && plan.stop == .missing("."))
        // after a new line the shift state is unknown: the next letter asks for a new look
        let after = PhoneKeyboard.plan("ab\n", layout: layout, shifted: false)
        #expect(after.touches.map(\.name) == ["a", "b", "return"] && after.shifted == nil)
        let next = PhoneKeyboard.plan("c", layout: layout, shifted: nil)
        #expect(next.stop == .lookAgain && next.consumed == 0)
    }

    @Test func returnAndDeleteAreTheirKeys() throws {
        let layout = try layout()
        #expect(PhoneKeyboard.plan("\u{8}", layout: layout, shifted: false).touches.map(\.name) == ["delete"])
        #expect(PhoneKeyboard.plan("\n", layout: layout, shifted: false).touches.map(\.name) == ["return"])
    }

    @Test func aCharacterOfAnotherLayerStopsThePlanWhereItIs() throws {
        let layout = try layout()
        let plan = PhoneKeyboard.plan("ab5cd", layout: layout, shifted: false)
        #expect(plan.touches.map(\.name) == ["a", "b"] && plan.consumed == 2 && plan.stop == .missing("5"))
    }
}

@Test func theAutomaticPhoneKeyboardFollowsTheRegionOfTheMac() {
    #expect(PhoneKeyboardSetting.automatic.resolved(region: "FR") == .frenchAzerty)
    #expect(PhoneKeyboardSetting.automatic.resolved(region: "US") == .us)
    #expect(PhoneKeyboardSetting.automatic.resolved(region: nil) == .us)
    // a layout that was chosen is not second-guessed
    #expect(PhoneKeyboardSetting.us.resolved(region: "FR") == .us)
    #expect(PhoneKeyboardSetting.frenchAzerty.resolved(region: "US") == .frenchAzerty)
}

@Test func aShortcutUsesTheKeyThatTypesTheLetterOnThePhonesLayout() {
    #expect(PhoneKeyboardSetting.us.keyCode(forLetter: "a", region: "FR") == "KeyA")
    #expect(PhoneKeyboardSetting.frenchAzerty.keyCode(forLetter: "a", region: "US") == "KeyQ")
    #expect(PhoneKeyboardSetting.frenchAzerty.keyCode(forLetter: "z", region: nil) == "KeyW")
    #expect(PhoneKeyboardSetting.frenchAzerty.keyCode(forLetter: "c", region: nil) == "KeyC")
    #expect(PhoneKeyboardSetting.automatic.keyCode(forLetter: "A", region: "FR") == "KeyQ")
    #expect(PhoneKeyboardSetting.us.keyCode(forLetter: "1", region: nil) == nil)
}
