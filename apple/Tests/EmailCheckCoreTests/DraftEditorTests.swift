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

    @MainActor
    private func editorPage(_ sink: EditorSink) async throws -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.userContentController.add(sink, contentWorld: .defaultClient, name: "draft")
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 410, height: 300), configuration: config)
        view.loadHTMLString(DraftHTML.document, baseURL: nil)
        try await waitForSync { !view.isLoading }
        return view
    }

    @Test @MainActor
    func emptyDraftKeepsItsPlaceholderOutOfTheMessage() async throws {
        let sink = EditorSink()
        let view = try await editorPage(sink)
        _ = try await view.callAsyncJavaScript(
            DraftHTML.install, arguments: ["html": "", "text": ""], in: nil, contentWorld: .defaultClient)
        let empty = try await view.callAsyncJavaScript(
            """
            window.draft.focus();
            const message = document.getElementById('message');
            return message.innerText === '' && message.innerHTML === '' && window.draft.content() === null;
            """, arguments: [:], in: nil, contentWorld: .defaultClient)
        #expect(empty as? Bool == true)
        #expect(sink.updates == 0)
        let result = try await view.callAsyncJavaScript(
            """
            document.execCommand('insertText', false, 'Hello');
            return window.draft.content();
            """, arguments: [:], in: nil, contentWorld: .defaultClient)
        let content = try #require(result as? [String: String])
        #expect(content["text"] == "Hello")
        #expect(content["html"]?.contains("Write your message") == false)
    }

    @Test @MainActor
    func richDraftKeepsMarkupAndExportsReadableText() async throws {
        let sink = EditorSink()
        let view = try await editorPage(sink)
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
        let aligned =
            try await run(
                """
                window.draft.focus();
                window.draft.format('justifyRight');
                return window.draft.content();
                """) as? [String: String]
        let alignedHTML = try #require(aligned?["html"])
        #expect(alignedHTML.contains("text-align: right"))
        #expect(alignedHTML.contains("&lt;this&gt; &amp; that"))
    }

    @Test @MainActor
    func richDraftExportsWebFormatting() async throws {
        let view = try await editorPage(EditorSink())
        let html = "<p>Title</p><p>Center</p><p>Remove</p><p>Guide</p><p>First</p>"
        _ = try await view.callAsyncJavaScript(
            DraftHTML.install, arguments: ["html": html, "text": ""], in: nil, contentWorld: .defaultClient)
        let result = try await view.callAsyncJavaScript(
            """
            window.draft.focus();
            function format(index, command, value = '') {
              const node = document.getElementById('message').children[index].firstChild;
              getSelection().setBaseAndExtent(node, 0, node, node.length);
              document.dispatchEvent(new Event('selectionchange'));
              window.draft.format(command, value);
            }
            format(0, 'formatBlock', 'h2');
            format(1, 'justifyCenter');
            format(2, 'strikeThrough');
            format(3, 'createLink', 'https://example.org/guide');
            format(4, 'insertOrderedList');
            return window.draft.content();
            """, arguments: [:], in: nil, contentWorld: .defaultClient)
        let content = try #require(result as? [String: String])
        let body = try #require(content["html"])
        #expect(body.contains("<h2>Title</h2>"))
        #expect(body.contains("text-align: center"))
        #expect(body.contains("<s>Remove</s>"))
        #expect(body.contains("href=\"https://example.org/guide\""))
        #expect(body.contains("<ol>") && body.contains("<li>"))
        #expect(content["text"]?.contains("First") == true)
    }
#endif
