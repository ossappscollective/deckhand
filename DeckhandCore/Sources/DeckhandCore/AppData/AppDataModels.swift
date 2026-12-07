import Foundation

/// A file or folder in an app's own storage. Paths are relative to the app's data folder, which is not the same place on the two
/// platforms (an iOS simulator's container, an Android app's `/data/data/<package>`).
public struct AppDataEntry: Identifiable, Equatable, Sendable {
    public let path: String
    public let isDirectory: Bool
    public let size: Int?
    public let modified: Date?

    public var id: String { path }
    public var name: String { (path as NSString).lastPathComponent }

    public init(path: String, isDirectory: Bool, size: Int? = nil, modified: Date? = nil) {
        self.path = path
        self.isDirectory = isDirectory
        self.size = size
        self.modified = modified
    }
}

/// One value of an app's preferences (`NSUserDefaults`, `SharedPreferences`).
public struct AppPreference: Identifiable, Equatable, Sendable {
    public enum Kind: String, Sendable { case string, int, float, bool, date, data, array, dictionary, set }

    public let key: String
    public let kind: Kind
    /// What a person reads: the text, the number, `true`, or a summary of what is too big to show.
    public let value: String
    /// Android: the file of preferences it is in.
    public let source: String?

    public var id: String { (source ?? "") + "|" + key }
    /// The kinds that can be changed here.
    public var isEditable: Bool { [.string, .int, .float, .bool].contains(kind) }

    public init(key: String, kind: Kind, value: String, source: String? = nil) {
        self.key = key
        self.kind = kind
        self.value = value
        self.source = source
    }
}

public struct DatabaseResult: Equatable, Sendable {
    public var columns: [String]
    public var rows: [[String]]
    /// There were more rows than were kept.
    public var isTruncated: Bool

    public init(columns: [String], rows: [[String]], isTruncated: Bool = false) {
        self.columns = columns
        self.rows = rows
        self.isTruncated = isTruncated
    }
}

public enum AppDataError: LocalizedError, Equatable, CustomStringConvertible, Sendable {
    case unsupported(String)
    case notDebuggable(String)
    case outside(String)
    case failed(String)

    public var description: String {
        switch self {
        case .unsupported(let reason), .failed(let reason): reason
        case .notDebuggable(let package):
            "\(package) is not a debuggable build, and Android only lets Deckhand into the storage of a debuggable app (a debug build of your own app)."
        case .outside(let path): "“\(path)” is outside the app's storage."
        }
    }

    public var errorDescription: String? { description }
}

enum CSV {
    /// Rows of RFC 4180 text: fields in double quotes may hold commas, quotes (doubled) and line breaks.
    static func parse(_ text: String) -> [[String]] {
        var rows: [[String]] = []
        var row: [String] = []
        var field = ""
        var quoted = false
        var pendingQuote = false
        func endField() { row.append(field); field = "" }
        func endRow() { endField(); rows.append(row); row = [] }
        for character in text {
            if pendingQuote {
                pendingQuote = false
                if character == "\"" { field.append("\""); continue }
                quoted = false
            }
            if quoted {
                if character == "\"" { pendingQuote = true } else { field.append(character) }
            } else {
                switch character {
                case "\"" where field.isEmpty: quoted = true
                case ",": endField()
                case "\n", "\r\n": endRow()
                default: field.append(character)
                }
            }
        }
        if quoted || !field.isEmpty || !row.isEmpty { endRow() }
        return rows
    }
}
