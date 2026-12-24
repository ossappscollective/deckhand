import AppKit
import DeckhandCore
import SwiftUI

/// What to show when an operation on a device fails: the reason, and the report to read or to send us.
struct OperationFailureSheet: View {
    let failure: OperationFailure
    let retry: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var showsDetails = false
    @State private var copied = false

    private var report: String {
        failure.report(appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Could not \(failure.operation.lowercased()) \(failure.device)").font(.headline)
            Text(failure.message).fixedSize(horizontal: false, vertical: true)
            DisclosureGroup("Details", isExpanded: $showsDetails) {
                VStack(alignment: .leading, spacing: 6) {
                    ScrollView {
                        Text(report)
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(height: 130)
                    .padding(6)
                    .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
                    Button(copied ? "Copied" : "Copy report") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(report, forType: .string)
                        copied = true
                    }
                }
                .padding(.top, 4)
            }
            HStack {
                Spacer()
                Button("Try Again") { dismiss(); retry() }
                Button("Close") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 440)
    }
}
