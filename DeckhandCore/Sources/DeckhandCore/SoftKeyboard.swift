import Foundation

/// Making the on-screen keyboard of a device appear. An Android device hides it while it has a hardware keyboard (an emulator
/// has one) or while its input method is one that automation tools switch to and leave behind (it types for them and draws
/// nothing); an iOS simulator hides it while it is told a hardware keyboard is connected.
enum AndroidKeyboard {
    /// Parts of the name of an input method that has no keyboard on screen: the ones of UI test tools and of typing helpers.
    private static let invisible = ["imehelper", "agentdevice", "maestro", "adbkeyboard", "adb.keyboard", "appium", "unicodeime",
                                    "uiautomator", "nullkeyboard", "testinputmethod"]

    static func isInvisible(_ method: String) -> Bool {
        let name = method.lowercased()
        return invisible.contains { name.contains($0) }
    }

    /// The input method to put back when the current one draws no keyboard, or nil when it does. The one a tool says it replaced
    /// comes first (`remembered`), then the first of the enabled ones that has a keyboard (Gboard before the voice typing one).
    static func visibleMethod(current: String, remembered: String?, enabled: [String]) -> String? {
        guard current.isEmpty || isInvisible(current) else { return nil }
        let candidates = ([remembered].compactMap { $0 } + enabled).filter { !$0.isEmpty && !isInvisible($0) && $0 != "null" }
        return candidates.first { enabled.contains($0) && !$0.lowercased().contains("voiceime") }
            ?? candidates.first { enabled.contains($0) }
    }
}

enum SimulatorKeyboard {
    /// Tells a simulator whether a hardware keyboard is connected, which is what Simulator.app does for its
    /// Connect Hardware Keyboard menu item (CoreSimulator's `setHardwareKeyboardEnabled:keyboardType:error:`). With none, iOS draws
    /// its own keyboard when a field takes the focus; a field that has the focus already needs a tap to get it. Returns what went
    /// wrong, or nil.
    static func connectHardwareKeyboard(_ connected: Bool, udid: String) -> String? {
        if let problem = SimulatorFrameStream.loadFrameworks() { return problem }
        guard let device = SimulatorFrameStream.device(udid: udid) else { return "The simulator is not known to CoreSimulator" }
        let selector = NSSelectorFromString("setHardwareKeyboardEnabled:keyboardType:error:")
        guard device.responds(to: selector), let implementation = class_getMethodImplementation(type(of: device), selector) else {
            return "This Xcode has no way to connect or disconnect the keyboard of a simulator"
        }
        typealias Function = @convention(c) (AnyObject, Selector, Bool, UInt64, AutoreleasingUnsafeMutablePointer<NSError?>) -> Bool
        var error: NSError?
        // 33 is the US keyboard Simulator.app connects
        let done = unsafeBitCast(implementation, to: Function.self)(device, selector, connected, connected ? 33 : 0, &error)
        return done ? nil : (error?.localizedDescription ?? "CoreSimulator did not accept it")
    }
}
