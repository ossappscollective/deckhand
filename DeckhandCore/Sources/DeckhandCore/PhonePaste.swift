import Foundation

/// Text on a real iPhone, which takes touches and no keys (Baguette's input is the phone's touchscreen only): the text is put on the
/// phone's pasteboard, the focused field is pressed until its menu shows, and the menu's Paste is tapped. What it needs is a field
/// that has the focus (its keyboard is up), and it reads the phone's accessibility tree three times, a couple of seconds each.
public enum PhonePaste {
    /// What the item of the menu is called in the languages of iOS; the phone's own language decides, so a list.
    static let pasteLabels: Set<String> = [
        "paste", "coller", "einfügen", "einsetzen", "pegar", "incolla", "colar", "plakken", "klistra in", "indsæt", "lim inn", "liitä",
        "wklej", "vložit", "vložiť", "beillesztés", "lipește", "вставить", "вставити", "yapıştır", "επικόλληση", "הדבק", "لصق",
        "粘贴", "貼上", "貼り付け", "ペースト", "붙여넣기", "วาง", "dán", "tempel"
    ]

    /// The button of the prompt iOS 16 and later shows when an app reads what another app or device copied.
    static let allowLabels: Set<String> = [
        "allow paste", "autoriser le collage", "einfügen erlauben", "permitir pegar", "consenti incolla", "permitir colar",
        "plakken toestaan", "tillad indsæt", "tillat lim inn", "tillåt inklistring", "salli liittäminen", "zezwól na wklejanie",
        "разрешить вставку", "yapıştırmaya izin ver", "允许粘贴", "允許貼上", "ペーストを許可", "붙여넣기 허용"
    ]

    static let textRoles: Set<String> = ["TextField", "SecureTextField", "TextArea", "SearchField", "TextView"]

    static func isPaste(_ label: String?) -> Bool { label.map { pasteLabels.contains($0.lowercased()) } ?? false }
    static func isAllowPaste(_ label: String?) -> Bool { label.map { allowLabels.contains($0.lowercased()) } ?? false }

    /// The field that has the focus; failing that, the only text field on the screen.
    static func field(in tree: ScreenTree) -> ScreenElement? {
        let fields = tree.elements.filter { textRoles.contains($0.role) }
        return fields.first { $0.traits.contains("focused") } ?? (fields.count == 1 ? fields[0] : nil)
    }

    /// The Paste of the menu: iOS lists it as a button or, in the newer pill, as plain text, so what tells it from a word on the page is
    /// that it is next to the field (the menu opens just over it, or under it).
    static func pasteItem(in tree: ScreenTree, near field: ScreenElement) -> ScreenElement? {
        tree.elements.first { isPaste($0.label) && abs($0.centerY - field.centerY) <= 450 }
    }

    /// About five seconds: the phone's accessibility tree costs two each time it is read, so it is read twice (the field, then the menu)
    /// and the pasteboard is set while the first is read. The prompt that may follow is looked for after the call has returned.
    public static func paste(_ text: String, on device: Device, session: SimulatorInputSession, screen: DeviceScreen,
                             runner: any ShellRunner, baguette: String) async throws {
        guard !text.isEmpty else { return }
        async let stored = runner.run(baguette, ["paste", "--udid", device.id, "--text", text, "--no-press"])
        let before = try await screen.tree(device)
        _ = try await stored
        guard let field = field(in: before) else {
            throw MCPToolError("No text field has the focus on \(device.name): tap one first, so that its keyboard is up. "
                + "The text is on the phone's pasteboard, so a long press in a field and Paste puts it there.")
        }
        let size = before.size
        func touch(_ element: ScreenElement, hold: Duration) async throws {
            let (x, y) = (Double(element.centerX), Double(element.centerY))
            session.touch(.down, x: x, y: y, width: Double(size.width), height: Double(size.height))
            try await Task.sleep(for: hold)
            session.touch(.up, x: x, y: y, width: Double(size.width), height: Double(size.height))
        }
        // pressing the field and holding shows the menu of the text (Select, Select All, Paste, …); reading the tree takes longer than
        // the menu needs to open, so one read finds it
        try await touch(field, hold: .milliseconds(650))
        var item: ScreenElement?
        for attempt in 0..<2 where item == nil {
            if attempt > 0 { try await Task.sleep(for: .milliseconds(300)) }
            item = pasteItem(in: try await screen.tree(device), near: field)
        }
        guard let item else {
            throw MCPToolError("The menu of \(device.name) shows no Paste. Its pasteboard has the text: "
                + "a field that is empty or unfocused shows it only after a tap on the caret.")
        }
        try await touch(item, hold: .milliseconds(60))
        // an app that reads what came from another device may ask leave first: that is answered in the background, which costs the
        // caller nothing (the prompt would stop the next thing it does anyway)
        Task.detached {
            try? await Task.sleep(for: .milliseconds(500))
            guard let tree = try? await screen.tree(device), let allow = tree.elements.first(where: { isAllowPaste($0.label) }) else { return }
            session.touch(.down, x: Double(allow.centerX), y: Double(allow.centerY), width: Double(tree.size.width), height: Double(tree.size.height))
            try? await Task.sleep(for: .milliseconds(60))
            session.touch(.up, x: Double(allow.centerX), y: Double(allow.centerY), width: Double(tree.size.width), height: Double(tree.size.height))
        }
    }
}
