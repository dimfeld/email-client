#if os(macOS)
    import Foundation
    import Testing
    import WebKit
    @testable import EmailCheckCore

    @MainActor
    private final class EditorSink: NSObject, WKScriptMessageHandler {
        var updates = 0
        func userContentController(
            _ userContentController: WKUserContentController, didReceive message: WKScriptMessage
        ) {
            if (message.body as? [String: Any])?["html"] is String { updates += 1 }
        }
    }

    @Test @MainActor
    func richDraftKeepsMarkupAndExportsReadableText() async throws {
        let sink = EditorSink()
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.userContentController.add(sink, contentWorld: .defaultClient, name: "draft")
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 410, height: 300), configuration: config)
        view.loadHTMLString(DraftHTML.document, baseURL: nil)
        try await waitForSync { !view.isLoading }
        func run(_ script: String, _ arguments: [String: Any] = [:]) async throws -> Any? {
            try await view.callAsyncJavaScript(
                script, arguments: arguments, in: nil, contentWorld: .defaultClient)
        }
        let html = "<p>Blue <em>cover</em></p><blockquote>Original</blockquote>"
        _ = try await run(DraftHTML.install, ["html": html, "text": "unused"])
        // Just opening and closing must leave both web fields untouched.
        let unchanged = try await run("return window.draft.content()")
        #expect(unchanged is NSNull || unchanged == nil)
        _ = try await run(
            """
            const node = document.querySelector('#message p').firstChild;
            window.draft.focus();
            getSelection().setBaseAndExtent(node, 0, node, 4);
            document.dispatchEvent(new Event('selectionchange'));
            window.draft.format('bold','');
            """)
        let result = try #require(try await run("return window.draft.content()") as? [String: String])
        let body = try #require(result["html"])
        #expect(body.contains("<b>Blue</b>") || body.contains("<strong>Blue</strong>"))
        #expect(body.contains("<em>cover</em>") && body.contains("<blockquote>Original</blockquote>"))
        #expect(result["text"]?.contains("Blue cover") == true)
        #expect(result["text"]?.contains("Original") == true)
        #expect(sink.updates > 0)
        _ = try await run(DraftHTML.install, ["html": "", "text": "Keep <this> & that\nNext line"])
        let fallback = try await run("return document.getElementById('message').innerText") as? String
        #expect(fallback == "Keep <this> & that\nNext line")
    }
#endif
