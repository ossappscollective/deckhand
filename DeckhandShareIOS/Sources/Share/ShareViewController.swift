import UIKit
import UniformTypeIdentifiers

/// Deckhand in the share sheet of every app of a simulator: what is shared goes to the Mac, where Deckhand copies text to the
/// clipboard and saves files in its folder.
final class ShareViewController: UIViewController {
    private let label = UILabel()
    private let spinner = UIActivityIndicatorView(style: .medium)

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        label.text = "Sending to Deckhand…"
        label.numberOfLines = 0
        label.textAlignment = .center
        label.font = .preferredFont(forTextStyle: .body)
        spinner.startAnimating()
        let stack = UIStackView(arrangedSubviews: [spinner, label])
        stack.axis = .vertical
        stack.spacing = 12
        stack.alignment = .center
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 24),
        ])
        let items = (extensionContext?.inputItems as? [NSExtensionItem]) ?? []
        let providers = items.flatMap { $0.attachments ?? [] }
        Task.detached { [weak self] in
            let message: String
            var failed = false
            do { message = try await Self.send(providers) } catch {
                message = "Not sent: \(error.localizedDescription)"
                failed = true
            }
            await self?.finish(message, failed: failed)
        }
    }

    private func finish(_ message: String, failed: Bool) async {
        spinner.stopAnimating()
        label.text = message
        try? await Task.sleep(nanoseconds: failed ? 2_500_000_000 : 900_000_000)
        if failed {
            extensionContext?.cancelRequest(withError: LinkError(message))
        } else {
            extensionContext?.completeRequest(returningItems: nil)
        }
    }

    private static func send(_ providers: [NSItemProvider]) async throws -> String {
        var last = "Nothing to send to the Mac"
        var count = 0
        let link = try Link()
        for provider in providers {
            if let message = try await send(provider, over: link) {
                last = message
                count += 1
            }
        }
        return count > 1 ? "Sent \(count) items to the Mac" : last
    }

    /// One attachment: a file goes as a file, a web address and text as text. The first kind it has decides.
    private static func send(_ provider: NSItemProvider, over link: Link) async throws -> String? {
        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            let item = try await provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier)
            if let url = item as? URL ?? (item as? Data).flatMap({ URL(dataRepresentation: $0, relativeTo: nil) }) {
                return try link.sendFile(url, named: url.lastPathComponent)
            }
        }
        if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
            let item = try await provider.loadItem(forTypeIdentifier: UTType.url.identifier)
            if let url = item as? URL { return try link.sendText(url.absoluteString) }
        }
        if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
            let item = try await provider.loadItem(forTypeIdentifier: UTType.plainText.identifier)
            if let text = item as? String { return try link.sendText(text) }
            if let url = item as? URL { return try link.sendFile(url, named: url.lastPathComponent) }
        }
        if let type = provider.registeredTypeIdentifiers.first(where: { UTType($0)?.conforms(to: .data) == true || UTType($0)?.conforms(to: .image) == true }) {
            let (url, name) = try await provider.copy(of: type)
            defer { try? FileManager.default.removeItem(at: url) }
            return try link.sendFile(url, named: name)
        }
        return nil
    }
}

private extension NSItemProvider {
    func loadItem(forTypeIdentifier identifier: String) async throws -> NSSecureCoding? {
        try await withCheckedThrowingContinuation { continuation in
            loadItem(forTypeIdentifier: identifier, options: nil) { item, error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume(returning: item) }
            }
        }
    }

    /// The data of the attachment as a file of our own, with the name it was given or one from its type.
    func copy(of identifier: String) async throws -> (URL, String) {
        let suggested = suggestedName
        return try await withCheckedThrowingContinuation { continuation in
            _ = loadFileRepresentation(forTypeIdentifier: identifier) { url, error in
                guard let url else { return continuation.resume(throwing: error ?? LinkError("Cannot read what is shared")) }
                // the system removes the file when this returns: keep a copy
                let copy = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "-" + url.lastPathComponent)
                do {
                    try FileManager.default.copyItem(at: url, to: copy)
                    var name = suggested ?? url.lastPathComponent
                    if (name as NSString).pathExtension.isEmpty, let ext = UTType(identifier)?.preferredFilenameExtension { name += "." + ext }
                    continuation.resume(returning: (copy, name))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}
