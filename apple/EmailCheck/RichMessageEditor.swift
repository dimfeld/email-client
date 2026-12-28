import SwiftUI
import UniformTypeIdentifiers
import WebKit

@MainActor @Observable
final class MessageEditor: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    private(set) var ready = false
    private(set) var active = Set<String>()
    var issue: String?
    @ObservationIgnored private weak var view: WKWebView?
    @ObservationIgnored private var mail: Binding<OutgoingMail>?

    func makeView(mail: Binding<OutgoingMail>) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.userContentController.add(self, contentWorld: .defaultClient, name: "draft")
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = self
        #if os(iOS)
            view.isOpaque = false
            view.backgroundColor = .clear
            view.accessibilityIdentifier = "messageText"
        #else
            view.setValue(false, forKey: "drawsBackground")
            view.setAccessibilityIdentifier("messageText")
        #endif
        self.view = view
        self.mail = mail
        view.loadHTMLString(DraftHTML.document, baseURL: nil)
        return view
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async
        -> WKNavigationActionPolicy
    {
        action.navigationType == .other && action.request.url?.absoluteString == "about:blank"
            ? .allow : .cancel
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard let mail = mail?.wrappedValue, view === webView else { return }
        Task {
            do {
                _ = try await webView.callAsyncJavaScript(
                    DraftHTML.install,
                    arguments: ["html": mail.html ?? "", "text": mail.text], in: nil,
                    contentWorld: .defaultClient)
                ready = true
            } catch { issue = "Cannot open the editor. Close the draft and try again." }
        }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        ready = false
        issue = "The editor stopped. Close the draft and reopen the saved copy."
    }

    func userContentController(
        _ userContentController: WKUserContentController, didReceive message: WKScriptMessage
    ) {
        guard message.webView === view, message.frameInfo.isMainFrame else { return }
        apply(message.body)
    }

    private func apply(_ result: Any?) {
        guard let data = result as? [String: Any] else { return }
        if let active = data["active"] as? [String] { self.active = Set(active) }
        if let html = data["html"] as? String, let text = data["text"] as? String,
            var current = mail?.wrappedValue, current.html != html || current.text != text
        {
            current.html = html
            current.text = text
            mail?.wrappedValue = current
        }
    }

    func focus() {
        guard ready, let view else { return }
        #if os(macOS)
            view.window?.makeFirstResponder(view)
        #endif
        view.evaluateJavaScript("window.draft.focus()", in: nil, in: .defaultClient)
    }

    func format(_ command: String, _ value: String = "") {
        guard ready, let view else { return }
        #if os(macOS)
            view.window?.makeFirstResponder(view)
        #endif
        Task {
            do {
                _ = try await view.callAsyncJavaScript(
                    "window.draft.format(command, value)",
                    arguments: ["command": command, "value": value], in: nil, contentWorld: .defaultClient)
            } catch { issue = error.localizedDescription }
        }
    }

    // The last keystroke can still be in the WebKit process when Send is pressed.
    func flush() async throws {
        guard ready, let view else { return }
        apply(
            try await view.callAsyncJavaScript(
                "return window.draft.content()",
                arguments: [:], in: nil, contentWorld: .defaultClient))
    }
}

#if os(macOS)
    private typealias EditorRepresentable = NSViewRepresentable
#else
    private typealias EditorRepresentable = UIViewRepresentable
#endif

private struct DraftWebView: EditorRepresentable {
    let editor: MessageEditor
    @Binding var mail: OutgoingMail

    #if os(macOS)
        func makeNSView(context: Context) -> WKWebView { editor.makeView(mail: $mail) }
        func updateNSView(_ view: WKWebView, context: Context) {}
    #else
        func makeUIView(context: Context) -> WKWebView { editor.makeView(mail: $mail) }
        func updateUIView(_ view: WKWebView, context: Context) {}
    #endif
}

struct RichMessageEditor: View {
    @Bindable var editor: MessageEditor
    @Binding var mail: OutgoingMail
    var compact = false
    var showsFormatting = true
    @State private var link = ""
    @State private var askingForLink = false
    @State private var insertingImage = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if showsFormatting {
                formattingBar
            }
            DraftWebView(editor: editor, mail: $mail)
                #if os(iOS)
                    .frame(height: compact ? 84 : 260)
                #else
                    .frame(minHeight: 130, maxHeight: .infinity)
                #endif
                .overlay { if !editor.ready { ProgressView("Opening editor") } }
        }
        .alert("Insert Link", isPresented: $askingForLink) {
            TextField("https://example.org", text: $link)
                .autocorrectionDisabled()
                #if os(iOS)
                    .keyboardType(.URL).textInputAutocapitalization(.never)
                #endif
            Button("Apply") {
                let url = link.trimmingCharacters(in: .whitespacesAndNewlines)
                guard let scheme = URL(string: url)?.scheme?.lowercased(),
                    ["http", "https", "mailto"].contains(scheme)
                else {
                    editor.issue = "Use an HTTP, HTTPS or mailto link."
                    return
                }
                editor.format("createLink", url)
            }
            Button("Remove Link") { editor.format("unlink") }
            Button("Cancel", role: .cancel) {}
        }
        .fileImporter(isPresented: $insertingImage, allowedContentTypes: [.png, .jpeg, .gif]) { result in
            Task {
                do {
                    let dataURL = try await Self.imageURL(result.get())
                    editor.format("insertImage", dataURL)
                } catch { editor.issue = error.localizedDescription }
            }
        }
        .issueAlert($editor.issue)
    }

    private var formattingBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                format("Bold", "bold", "bold")
                format("Italic", "italic", "italic")
                format("Underline", "underline", "underline")
                format("Strikethrough", "strikethrough", "strikeThrough")
                Divider()
                Menu {
                    Button("Paragraph") { editor.format("formatBlock", "p") }
                    Button("Heading 1") { editor.format("formatBlock", "h1") }
                    Button("Heading 2") { editor.format("formatBlock", "h2") }
                    Button("Heading 3") { editor.format("formatBlock", "h3") }
                    Button("Quote") { editor.format("formatBlock", "blockquote") }
                    Button("Code") { editor.format("formatBlock", "pre") }
                    Divider()
                    Button("Align Left") { editor.format("justifyLeft") }
                    Button("Center") { editor.format("justifyCenter") }
                    Button("Align Right") { editor.format("justifyRight") }
                    Button("Clear Formatting") { editor.format("removeFormat") }
                } label: {
                    Image(systemName: "textformat").editorToolTarget()
                }
                .menuStyle(.borderlessButton).fixedSize().accessibilityLabel("Paragraph Style")
                .help("Paragraph Style")
                format("Bulleted List", "list.bullet", "insertUnorderedList")
                format("Numbered List", "list.number", "insertOrderedList")
                Button {
                    link = ""
                    askingForLink = true
                } label: {
                    Image(systemName: "link").editorToolTarget()
                }
                .help("Insert Link").accessibilityLabel("Insert Link")
                Button {
                    insertingImage = true
                } label: {
                    Image(systemName: "photo").editorToolTarget()
                }
                .help("Insert Image").accessibilityLabel("Insert Image")
                Divider()
                format("Undo", "arrow.uturn.backward", "undo")
                format("Redo", "arrow.uturn.forward", "redo")
            }
            .buttonStyle(.borderless)
            .disabled(!editor.ready)
            #if os(macOS)
                .padding(.vertical, 3).padding(.horizontal, 6)
            #endif
        }
        .fixedSize(horizontal: false, vertical: true)
        #if os(macOS)
            .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 8))
        #endif
    }

    private func format(_ label: String, _ symbol: String, _ command: String) -> some View {
        Button {
            editor.format(command)
        } label: {
            Image(systemName: symbol).editorToolTarget()
                .background(
                    editor.active.contains(command) ? Color.accentColor.opacity(0.16) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 6))
        }
        .accessibilityLabel(label).help(label)
        .accessibilityAddTraits(editor.active.contains(command) ? .isSelected : [])
    }

    private nonisolated static func imageURL(_ url: URL) async throws -> String {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let metadata = try url.resourceValues(forKeys: [.fileSizeKey, .contentTypeKey])
        guard let type = metadata.contentType?.preferredMIMEType,
            ["image/png", "image/jpeg", "image/gif"].contains(type)
        else { throw MailError.unavailableFile }
        guard let size = metadata.fileSize, size <= OutgoingFile.byteLimit else {
            throw MailError.attachmentLimit
        }
        return try "data:\(type);base64," + Data(contentsOf: url).base64EncodedString()
    }
}
