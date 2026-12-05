import Foundation

public struct AuditIssue: Identifiable, Equatable, Sendable {
    public enum Rule: String, CaseIterable, Sendable {
        /// Something to touch that a screen reader has nothing to say about.
        case missingLabel
        /// Something to touch that is smaller than the platform's minimum.
        case smallTarget

        public var title: String {
            switch self {
            case .missingLabel: "Missing label"
            case .smallTarget: "Small touch target"
            }
        }
    }

    public enum Severity: String, Comparable, Sendable {
        case warning, error

        public static func < (lhs: Severity, rhs: Severity) -> Bool { lhs == .warning && rhs == .error }
    }

    public let nodeId: String
    public let rule: Rule
    public let severity: Severity
    public let message: String

    public var id: String { "\(nodeId)|\(rule.rawValue)" }
}

/// Checks the views of a screen for what makes an app hard to use with a screen reader or a thumb. It reads the tree only:
/// what it cannot tell from a tree (contrast, the size of the text) is left to the app's own tests.
public enum AccessibilityAudit {
    /// Apple asks for 44 points, Android for 48 dp.
    public static func minimumTarget(for platform: Platform) -> Double { platform == .ios ? 44 : 48 }

    public static func run(_ tree: ViewTree, platform: Platform) -> [AuditIssue] {
        var issues: [AuditIssue] = []
        let unit = platform == .ios ? "pt" : "dp"
        let minimum = minimumTarget(for: platform)
        // a tree from a device dump has no text: a missing label cannot be told from one that is not there to read
        let hasText = tree.source == .accessibility || tree.roots.first?.ref != nil
        // `unlabeledAbove`: a view that can be touched and has no label is inside another that is the same; naming the outer one
        // names the whole control, so the inner one is not another finding
        func walk(_ node: ViewNode, unlabeledAbove: Bool) {
            guard node.isShown else { return }
            var unlabeled = unlabeledAbove
            if node.isInteractive, node.width >= 4, node.height >= 4 {
                if hasText, !hasLabel(node) {
                    unlabeled = true
                    if !unlabeledAbove { issues.append(AuditIssue(nodeId: node.id, rule: .missingLabel, severity: .error,
                                             message: "\(node.shortName) can be touched but has no label: a screen reader says nothing for it")) }
                }
                if let scale = tree.scale, scale > 0 {
                    let width = Double(node.width) / scale, height = Double(node.height) / scale
                    let smallest = min(width, height)
                    if smallest < minimum {
                        issues.append(AuditIssue(
                            nodeId: node.id, rule: .smallTarget, severity: smallest < minimum / 2 ? .error : .warning,
                            message: "\(node.shortName) is \(format(width)) × \(format(height)) \(unit), under the \(Int(minimum)) \(unit) minimum for a touch"))
                    }
                }
            }
            for child in node.children { walk(child, unlabeledAbove: unlabeled) }
        }
        for root in tree.roots { walk(root, unlabeledAbove: false) }
        return issues
    }

    /// A control is labelled by its own text, or by text in it: a screen reader reads a row by what is inside.
    private static func hasLabel(_ node: ViewNode) -> Bool {
        if node.label?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false { return true }
        return node.children.contains { $0.isShown && hasLabel($0) }
    }

    /// 33.3, or 44: the same on every Mac (a locale with a decimal comma would change what a test, or an AI, reads).
    private static func format(_ value: Double) -> String {
        let rounded = (value * 10).rounded() / 10
        return rounded == rounded.rounded() ? String(Int(rounded)) : String(format: "%.1f", rounded)
    }
}
