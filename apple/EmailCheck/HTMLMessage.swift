import SwiftUI
import WebKit

struct HTMLMessage: View {
    let thread: ThreadID
    let message: Message
    let html: String
    @Environment(\.colorScheme) private var colorScheme
    @Environment(Mailbox.self) private var box
    @AppStorage("remoteImageRules") private var savedRules = "[]"
    @ScaledMetric(relativeTo: .body) private var readerFontSize = 17.0
    @State private var readerMode = false
    @State private var loadOnce = false
    @State private var inline: [String: String] = [:]
    @State private var height: CGFloat = 100

    private var rules: [String] {
        (try? JSONDecoder().decode([String].self, from: Data(savedRules.utf8))) ?? []
    }
    private var allowed: Bool {
        !box.state.info.workOffline && (loadOnce || RemoteImageRules.allows(message.from, rules: rules))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                readerMode.toggle()
            } label: {
                Label(readerMode ? "Original Layout" : "Reader Mode", systemImage: "text.alignleft")
                    .mailTapTarget()
            }
            .buttonStyle(.borderless)
            .font(.callout)
            if RemoteImageRules.hasRemoteImages(html) && !allowed {
                HStack {
                    Button("Load Remote Images") { loadOnce = true }
                        .disabled(box.state.info.workOffline)
                    if let address = RemoteImageRules.address(message.from),
                        let domain = address.split(separator: "@").last
                    {
                        Menu("Remote Image Options") {
                            Button("Always Load from \(address)") { save("address:" + address) }
                            Button("Always Load from \(domain)") { save("domain:" + domain) }
                        }
                        .disabled(box.state.info.workOffline)
                    }
                }
                .font(.callout)
            }
            EmailWebView(
                document: EmailHTML.document(
                    html, allowRemote: allowed, inline: inline, darkMode: colorScheme == .dark,
                    readerMode: readerMode),
                minimumFontSize: readerMode ? readerFontSize : 0,
                height: $height
            )
            .id(readerMode ? readerFontSize : 0)
            .frame(height: height)
            .frame(maxWidth: .infinity)
        }
        .task(id: message.id) {
            var images: [String: String] = [:]
            for file in message.attachments {
                guard let cid = file.contentId,
                    ["image/png", "image/jpeg", "image/gif", "image/webp"].contains(file.mimeType.lowercased()),
                    html.range(of: "cid:" + cid, options: .caseInsensitive) != nil,
                    let data = try? await box.attachment(file, message: message.id, in: thread)
                else { continue }
                images[cid] = "data:\(file.mimeType);base64,\(data.base64EncodedString())"
            }
            if !Task.isCancelled { inline = images }
        }
    }

    private func save(_ rule: String) {
        let updated = Array(Set(rules + [rule])).sorted()
        if let data = try? JSONEncoder().encode(updated), let text = String(data: data, encoding: .utf8) {
            savedRules = text
        }
    }
}

#if os(macOS)
private typealias PlatformWebView = NSViewRepresentable

// The web view is as tall as its message, so the reader must do the vertical scrolling.
// WKWebView keeps all wheel events. Send it only the horizontal ones, for wide messages.
private final class MessageWebView: WKWebView {
    private var scrollsReader = true

    override func scrollWheel(with event: NSEvent) {
        // Keep one target for a full trackpad gesture and its momentum.
        if event.phase.contains(.began) || (event.phase.isEmpty && event.momentumPhase.isEmpty) {
            scrollsReader = abs(event.scrollingDeltaY) >= abs(event.scrollingDeltaX)
        }
        if scrollsReader {
            nextResponder?.scrollWheel(with: event)
        } else {
            super.scrollWheel(with: event)
        }
    }
}
#else
private typealias PlatformWebView = UIViewRepresentable
#endif

private struct EmailWebView: PlatformWebView {
    let document: String
    let minimumFontSize: CGFloat
    @Binding var height: CGFloat
    @Environment(\.openURL) private var openURL

    func makeCoordinator() -> Coordinator { Coordinator(height: $height, openURL: openURL) }

    private func makeWebView(_ coordinator: Coordinator) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.preferences.minimumFontSize = minimumFontSize
        configuration.userContentController.add(coordinator, name: "contentHeight")
        #if os(macOS)
            let view = MessageWebView(frame: .zero, configuration: configuration)
        #else
            let view = WKWebView(frame: .zero, configuration: configuration)
        #endif
        view.navigationDelegate = coordinator
        #if os(iOS)
            view.isOpaque = false
            view.backgroundColor = .clear
            view.scrollView.isScrollEnabled = false
        #else
            view.setValue(false, forKey: "drawsBackground")
        #endif
        return view
    }

    private func update(_ view: WKWebView, coordinator: Coordinator) {
        guard coordinator.document != document else { return }
        coordinator.document = document
        view.loadHTMLString(document, baseURL: nil)
    }

    #if os(macOS)
    func makeNSView(context: Context) -> WKWebView { makeWebView(context.coordinator) }
    func updateNSView(_ view: WKWebView, context: Context) { update(view, coordinator: context.coordinator) }
    #else
    func makeUIView(context: Context) -> WKWebView { makeWebView(context.coordinator) }
    func updateUIView(_ view: WKWebView, context: Context) { update(view, coordinator: context.coordinator) }
    #endif

    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        // iOS cannot scroll a message sideways, so scale a wide message to fit.
        #if os(iOS)
            private static let measureHeight = EmailHTML.fitToWidth
        #else
            private static let measureHeight = "() => document.body.scrollHeight"
        #endif
        var document = ""
        var height: Binding<CGFloat>
        let openURL: OpenURLAction
        init(height: Binding<CGFloat>, openURL: OpenURLAction) {
            self.height = height
            self.openURL = openURL
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let value = message.body as? NSNumber else { return }
            height.wrappedValue = max(40, CGFloat(truncating: value))
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            // Mail shortcuts also run while a form field has focus, so do not let mail fields take focus.
            webView.evaluateJavaScript("""
                document.querySelectorAll('input, textarea, select').forEach(field => field.inert = true)
                document.querySelectorAll('[contenteditable]').forEach(item => item.removeAttribute('contenteditable'))
                window.emailHeight = \(Self.measureHeight)
                const observer = new ResizeObserver(() => window.webkit.messageHandlers.contentHeight.postMessage(window.emailHeight()))
                observer.observe(document.body)
                // A fitted body has a fixed width. Watch the page for width changes, such as rotation.
                observer.observe(document.documentElement)
                """)
            Task { @MainActor in
                for delay in [0.0, 0.5, 2.0, 5.0] {
                    if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
                    if let value = try? await webView.evaluateJavaScript("window.emailHeight()") as? NSNumber {
                        height.wrappedValue = max(40, CGFloat(truncating: value))
                    }
                }
            }
        }

        func webView(
            _ webView: WKWebView, decidePolicyFor action: WKNavigationAction
        ) async -> WKNavigationActionPolicy {
            if action.navigationType == .linkActivated, let url = action.request.url,
                ["https", "http", "mailto"].contains(url.scheme?.lowercased() ?? "")
            {
                openURL(url)
            }
            return action.navigationType == .other && action.request.url?.absoluteString == "about:blank"
                ? .allow : .cancel
        }
    }
}
