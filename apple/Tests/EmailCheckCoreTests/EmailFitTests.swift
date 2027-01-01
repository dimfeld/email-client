#if os(macOS)
    import Foundation
    import Testing
    import WebKit
    @testable import EmailCheckCore

    // Fit a message in a web view that is 400 points wide. Return the measured layout.
    @MainActor
    private func fit(_ html: String) async throws -> [String: Double] {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 400, height: 300), configuration: config)
        view.loadHTMLString(
            EmailHTML.document(html, allowRemote: false, inline: [:]), baseURL: nil)
        try await waitForSync { !view.isLoading }
        let result = try await view.callAsyncJavaScript(
            """
            const fit = \(EmailHTML.fitToWidth);
            const first = fit(), height = fit();
            const box = document.body.getBoundingClientRect();
            return {
                first, height, width: box.width, visibleHeight: box.height,
                layoutWidth: document.body.offsetWidth, layoutHeight: document.body.scrollHeight
            };
            """, arguments: [:], in: nil, contentWorld: .defaultClient)
        return try #require(result as? [String: Double])
    }

    @Test @MainActor
    func wideMessageIsScaledToFitTheWebView() async throws {
        for html in [
            "<table width='800'><tr><td style='width:800px;height:200px'>Wide</td></tr></table>",
            "<div style='white-space:nowrap'>\(String(repeating: "wide text ", count: 30))</div>",
        ] {
            let layout = try await fit(html)
            let layoutWidth = try #require(layout["layoutWidth"])
            let layoutHeight = try #require(layout["layoutHeight"])
            let height = try #require(layout["height"])
            let width = try #require(layout["width"])
            let visibleHeight = try #require(layout["visibleHeight"])
            #expect(layoutWidth > 400)
            #expect(abs(width - 400) < 1)
            #expect(abs(height - layoutHeight * 400 / layoutWidth) <= 1)
            #expect(abs(height - visibleHeight) <= 1)
            #expect(layout["first"] == height)
        }
    }

    @Test @MainActor
    func narrowMessageKeepsItsSize() async throws {
        let layout = try await fit("<p>Short</p>")
        #expect(layout["layoutWidth"] == 400)
        #expect(layout["width"] == 400)
        #expect(layout["height"] == layout["layoutHeight"])
    }
#endif
