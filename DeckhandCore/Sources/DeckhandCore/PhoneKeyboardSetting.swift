import Foundation

/// How a real iPhone reads the keys Deckhand types on it. A phone turns the key codes of a hardware keyboard into characters with
/// the layout of its hardware keyboard setting (Settings, General, Keyboard, Hardware Keyboard), which follows its region until
/// changed: a French phone reads `w` as `z`. Baguette types through the keys of the layout it is told.
public enum PhoneKeyboardSetting: String, CaseIterable, Identifiable, Sendable {
    /// Follows the Mac's region: the phone of a person in France is a French one.
    case automatic
    case us
    case frenchAzerty

    public var id: String { rawValue }

    public static let defaultsKey = "phoneKeyboardLayout"

    public var title: String {
        switch self {
        case .automatic: "Automatic"
        case .us: "US (QWERTY)"
        case .frenchAzerty: "French (AZERTY)"
        }
    }

    public static var current: PhoneKeyboardSetting {
        get { UserDefaults.standard.string(forKey: defaultsKey).flatMap(Self.init(rawValue:)) ?? .automatic }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: defaultsKey) }
    }

    /// The layout Baguette is told (`BAGUETTE_PHONE_KEYBOARD`).
    public var baguetteName: String {
        resolved(region: Locale.current.region?.identifier) == .frenchAzerty ? "azerty" : "us"
    }

    /// `automatic` settled for a Mac in `region`.
    func resolved(region: String?) -> PhoneKeyboardSetting {
        guard self == .automatic else { return self }
        return region == "FR" ? .frenchAzerty : .us
    }
}
