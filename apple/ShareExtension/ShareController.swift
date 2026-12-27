import SwiftUI
import UniformTypeIdentifiers

final class ShareController: UIViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        let screen = UIHostingController(rootView: ShareDestination(context: extensionContext))
        addChild(screen)
        screen.view.frame = view.bounds
        screen.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(screen.view)
        screen.didMove(toParent: self)
    }
}

private struct ShareDestination: View {
    let context: NSExtensionContext?
    @State private var working = false
    @State private var issue: String?
    @State private var staged = false

    var body: some View {
        NavigationStack {
            List {
                if staged {
                    Text("Open Email Check to finish importing this item.")
                } else {
                    ForEach(SharedDrop.Destination.allCases) { destination in
                        Button(destination.rawValue) { stage(destination) }.disabled(working)
                    }
                    if working { ProgressView("Saving shared item") }
                    if let issue { Text(issue).foregroundStyle(.secondary) }
                }
            }
            .navigationTitle("Share to Email Check")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(staged ? "Done" : "Cancel") {
                        context?.completeRequest(returningItems: nil)
                    }
                    .disabled(working)
                }
            }
            .interactiveDismissDisabled(working)
        }
    }

    private func stage(_ destination: SharedDrop.Destination) {
        guard let context else { return }
        working = true
        issue = nil
        Task {
            defer { working = false }
            do {
                let items = context.inputItems.compactMap { $0 as? NSExtensionItem }
                let providers = items.flatMap { $0.attachments ?? [] }
                guard providers.count <= SharedDrop.itemLimit else { throw ShareError.limit }
                var lines: [String] = []
                var files: [SharedDrop.File] = []
                var remaining = SharedDrop.byteLimit
                for provider in providers {
                    switch try await ShareInput.load(provider, remaining: remaining) {
                    case .text(let line): lines.append(line)
                    case .file(let file):
                        remaining -= file.data.count
                        files.append(file)
                    }
                }
                if lines.isEmpty {
                    lines = items.compactMap { $0.attributedContentText?.string }
                }
                let text = lines.filter { !$0.isEmpty }.joined(separator: "\n\n")
                guard text.utf8.count <= remaining else { throw ShareError.limit }
                guard !text.isEmpty || !files.isEmpty else { throw ShareError.empty }
                try SharedDrop(destination: destination, text: text, files: files).stage()
                staged = true
            } catch { issue = error.localizedDescription }
        }
    }
}

private enum ShareError: LocalizedError {
    case empty, limit, unreadable

    var errorDescription: String? {
        switch self {
        case .empty: "This share has no link, text, photo or file."
        case .limit: "Share up to 20 items with a total size of 25 MiB or less."
        case .unreadable: "Cannot read one of the shared items."
        }
    }
}

private enum ShareInput: Sendable {
    case text(String)
    case file(SharedDrop.File)

    @MainActor
    static func load(_ provider: NSItemProvider, remaining: Int) async throws -> ShareInput {
        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            return try await withCheckedThrowingContinuation { continuation in
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier) { item, error in
                    do {
                        if let error { throw error }
                        guard let url = item as? URL, url.isFileURL else { throw ShareError.unreadable }
                        let type = UTType(filenameExtension: url.pathExtension) ?? .data
                        continuation.resume(
                            returning: try read(url, type: type, name: nil, remaining: remaining))
                    } catch { continuation.resume(throwing: error) }
                }
            }
        }
        if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
            return try await withCheckedThrowingContinuation { continuation in
                provider.loadItem(forTypeIdentifier: UTType.url.identifier) { item, error in
                    do {
                        if let error { throw error }
                        guard let url = item as? URL else { throw ShareError.unreadable }
                        if url.isFileURL {
                            let type = UTType(filenameExtension: url.pathExtension) ?? .data
                            continuation.resume(
                                returning: try read(url, type: type, name: nil, remaining: remaining))
                        } else if ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
                            continuation.resume(returning: .text(url.absoluteString))
                        } else {
                            throw ShareError.unreadable
                        }
                    } catch { continuation.resume(throwing: error) }
                }
            }
        }
        let types = provider.registeredTypeIdentifiers.compactMap { UTType($0) }
        if let type = types.first(where: { $0.conforms(to: .image) })
            ?? types.first(where: { $0.conforms(to: .data) && !$0.conforms(to: .text) })
        {
            let name = provider.suggestedName
            return try await withCheckedThrowingContinuation { continuation in
                provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, error in
                    do {
                        if let error { throw error }
                        guard let url else { throw ShareError.unreadable }
                        continuation.resume(
                            returning: try read(url, type: type, name: name, remaining: remaining))
                    } catch { continuation.resume(throwing: error) }
                }
            }
        }
        return try await withCheckedThrowingContinuation { continuation in
            provider.loadItem(forTypeIdentifier: UTType.plainText.identifier) { item, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let text = item as? String {
                    continuation.resume(returning: .text(text))
                } else {
                    continuation.resume(throwing: ShareError.unreadable)
                }
            }
        }
    }

    private static func read(_ url: URL, type: UTType, name: String?, remaining: Int) throws -> ShareInput {
        let protected = url.startAccessingSecurityScopedResource()
        defer { if protected { url.stopAccessingSecurityScopedResource() } }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, let size = values.fileSize else { throw ShareError.unreadable }
        guard size <= remaining else { throw ShareError.limit }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let data = try file.read(upToCount: remaining + 1) ?? Data()
        guard data.count <= remaining else { throw ShareError.limit }
        let proposed = name.map { ($0 as NSString).lastPathComponent } ?? url.lastPathComponent
        let separators = CharacterSet(charactersIn: "/\\").union(.newlines)
        var filename = String(
            decoding: proposed.components(separatedBy: separators)
                .joined(separator: "_").utf16.prefix(240), as: UTF16.self)
        if filename.isEmpty { filename = "Shared File" }
        if (filename as NSString).pathExtension.isEmpty, let suffix = type.preferredFilenameExtension {
            filename += "." + suffix
        }
        return .file(
            SharedDrop.File(
                name: filename, mimeType: type.preferredMIMEType ?? "application/octet-stream",
                data: data))
    }
}
