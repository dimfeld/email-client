import SwiftUI
import WebKit

struct HTMLMessage: View {
    let thread: ThreadID
    let message: Message
    let html: String
    @Environment(Mailbox.self) private var box
    @AppStorage("remoteImageRules") private var savedRules = "[]"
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
            EmailWebView(document: EmailHTML.document(html, allowRemote: allowed, inline: inline), height: $height)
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
#else
private typealias PlatformWebView = UIViewRepresentable
#endif

private struct EmailWebView: PlatformWebView {
    let document: String
    @Binding var height: CGFloat
    @Environment(\.openURL) private var openURL

    func makeCoordinator() -> Coordinator { Coordinator(height: $height, openURL: openURL) }

    private func makeWebView(_ coordinator: Coordinator) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.userContentController.add(coordinator, name: "contentHeight")
        let view = WKWebView(frame: .zero, configuration: configuration)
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
            webView.evaluateJavaScript("""
                new ResizeObserver(() => window.webkit.messageHandlers.contentHeight.postMessage(document.body.scrollHeight)).observe(document.body)
                """)
            Task { @MainActor in
                for delay in [0.0, 0.5, 2.0, 5.0] {
                    if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
                    if let value = try? await webView.evaluateJavaScript("document.body.scrollHeight") as? NSNumber {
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
