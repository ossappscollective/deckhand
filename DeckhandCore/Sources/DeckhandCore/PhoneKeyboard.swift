import Foundation

/// The on-screen keyboard of a real iPhone, read from its accessibility tree: where each key is, in the pixels of the screenshot.
/// A phone takes touches and no keys, so typing is touching the keys; the keyboard is read once (two or three seconds) and then each
/// key is a touch of a few milliseconds.
public struct PhoneKeyboardLayout: Equatable, Sendable {
    public struct Key: Equatable, Sendable {
        public var x: Int
        public var y: Int
    }

    public var size: ScreenSize
    /// Letters by lower case letter, and on the other layer the digits and signs, by the character.
    public var characters: [String: Key]
    public var shift: Key?
    public var delete: Key?
    /// Switches between the letters and the numbers (and back).
    public var more: Key?
    public var space: Key?
    /// Return, Search, Go, Done, Send…
    public var action: Key?
    /// Whether the letters are drawn as capitals: the shift key is down.
    public var isUppercase: Bool
    public var hasLetters: Bool

    static let actionIdentifiers: Set<String> = ["return", "search", "go", "done", "send", "next", "join", "route", "continue", "call"]

    /// Nil when no keyboard is up: the keys are buttons in the lower part of the screen, with a single character for a label or an
    /// identifier that says what they are (`shift`, `delete`, `more`, `space`), which does not change with the language of the phone.
    public init?(tree: ScreenTree) {
        let lowerPart = Int(Double(tree.size.height) * 0.5)
        var characters: [String: Key] = [:]
        var letters = 0, capitals = 0
        var shift: Key?, delete: Key?, more: Key?, space: Key?, action: Key?
        for element in tree.elements where element.role == "Button" && element.centerY > lowerPart {
            let key = Key(x: element.centerX, y: element.centerY)
            switch element.identifier?.lowercased() {
            case "shift"?: shift = key
            case "delete"?: delete = key
            case "more"?: more = key
            case "space"?: space = key
            case let identifier? where Self.actionIdentifiers.contains(identifier): action = key
            default:
                guard let label = element.label, label.count == 1 else { continue }
                let character = label.first!
                if character.isLetter {
                    letters += 1
                    if character.isUppercase { capitals += 1 }
                    characters[label.lowercased()] = key
                } else {
                    characters[label] = key
                }
            }
        }
        // a keyboard has its space bar and a row of keys
        guard space != nil, characters.count >= 8 else { return nil }
        self.size = tree.size
        self.characters = characters
        self.shift = shift
        self.delete = delete
        self.more = more
        self.space = space
        self.action = action
        hasLetters = letters >= 10
        isUppercase = letters > 0 && capitals * 2 > letters
    }
}

/// What to touch for a text: pure, so that it can be tested without a phone.
public enum PhoneKeyboard {
    public struct Touch: Equatable, Sendable {
        public var name: String
        public var key: PhoneKeyboardLayout.Key
    }

    public enum Stop: Equatable, Sendable {
        case done
        /// The shift key may have been put down by the phone (after a sentence), so it has to be looked at again.
        case lookAgain
        /// This character is not on the layer that shows.
        case missing(Character)
    }

    public struct Plan: Equatable, Sendable {
        public var touches: [Touch] = []
        /// How many of the characters the touches type.
        public var consumed = 0
        public var stop = Stop.done
        /// Whether the shift key is down after the touches; nil when it cannot be known.
        public var shifted: Bool?
    }

    /// `\n` is the return key and `\u{8}` the delete key. `shifted` is the state of the shift key now, nil when it is not known.
    public static func plan(_ text: String, layout: PhoneKeyboardLayout, shifted: Bool?) -> Plan {
        var plan = Plan()
        var state = shifted
        for character in text {
            func touch(_ name: String, _ key: PhoneKeyboardLayout.Key?) -> Bool {
                guard let key else { return false }
                plan.touches.append(Touch(name: name, key: key))
                return true
            }
            switch character {
            case "\u{8}":
                guard touch("delete", layout.delete) else { plan.stop = .missing(character); plan.shifted = state; return plan }
            case "\n":
                guard touch("return", layout.action) else { plan.stop = .missing(character); plan.shifted = state; return plan }
                // a new line starts a sentence: the phone may put the shift key down
                state = nil
            case " ":
                guard touch("space", layout.space) else { plan.stop = .missing(character); plan.shifted = state; return plan }
                // after "." and "!" and "?" the space starts a sentence
                if plan.consumed > 0, ".!?".contains(text[text.index(text.startIndex, offsetBy: plan.consumed - 1)]) { state = nil }
            case _ where character.isLetter:
                guard layout.hasLetters, let key = layout.characters[String(character).lowercased()] else {
                    plan.stop = .missing(character); plan.shifted = state; return plan
                }
                let wantsCapital = character.isUppercase
                if layout.hasLetters, state != wantsCapital {
                    // the shift key's state is not known (or is the other one): its state is what the labels of the keys say, at the start
                    guard state != nil else { plan.stop = .lookAgain; plan.shifted = nil; return plan }
                    guard touch("shift", layout.shift) else { plan.stop = .missing(character); plan.shifted = state; return plan }
                }
                _ = touch(String(character), key)
                // one capital at a time: the shift key comes up
                state = false
            default:
                guard let key = layout.characters[String(character)] else {
                    plan.stop = .missing(character); plan.shifted = state; return plan
                }
                _ = touch(String(character), key)
            }
            plan.consumed += 1
        }
        plan.shifted = state
        return plan
    }
}
