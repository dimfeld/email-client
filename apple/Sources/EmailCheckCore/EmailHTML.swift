import Foundation

struct RemoteImageRules {
    static func address(_ from: String) -> String? {
        let pattern = #"[A-Z0-9._%+\-]+@[A-Z0-9.\-]+\.[A-Z]{2,}"#
        guard let range = from.range(of: pattern, options: .regularExpression.union(.caseInsensitive)) else {
            return nil
        }
        return String(from[range]).lowercased()
    }

    static func allows(_ from: String, rules: [String]) -> Bool {
        guard let address = address(from), let domain = address.split(separator: "@").last else { return false }
        return rules.contains("address:" + address) || rules.contains("domain:" + domain)
    }

    static func hasRemoteImages(_ html: String) -> Bool {
        let pattern = #"(?:\bsrc\s*=\s*["']?https?:|\bsrcset\s*=\s*["'][^"']*https?:|url\(\s*["']?https?:)"#
        return html.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }
}

struct EmailHTML {
    // A JavaScript function that scales a message that is too wide to fit the web view.
    // It returns the visible height of the message. It is safe to call more than once.
    static let fitToWidth = #"""
        (() => {
            const page = document.documentElement, body = document.body
            // The email can put its own styles on the body element. Keep them.
            const style = body.getAttribute('style') ?? ''
            const set = (name, value) => body.style.setProperty(name, value, 'important')
            return () => {
                body.setAttribute('style', style)
                const available = page.clientWidth
                let width = page.scrollWidth
                if (!available || width <= available) return body.scrollHeight
                set('box-sizing', 'border-box')
                set('display', 'flow-root')
                set('margin', '0')
                set('min-width', '0')
                set('max-width', 'none')
                set('height', 'auto')
                set('min-height', '0')
                set('width', width + 'px')
                // Content with a relative width can grow with the body. Measure again for the scale.
                width = Math.max(width, body.scrollWidth)
                set('transform-origin', 'top left')
                set('transform', `scale(${available / width})`)
                return Math.ceil(body.scrollHeight * available / width)
            }
        })()
        """#

    static func document(
        _ html: String, allowRemote: Bool, inline: [String: String], darkMode: Bool = false,
        readerMode: Bool = false
    ) -> String {
        let hasDarkStyles = html.range(
            of: #"@media[^{]*prefers-color-scheme\s*:\s*dark"#,
            options: [.regularExpression, .caseInsensitive]) != nil
        let invert = darkMode && !hasDarkStyles
        let canvasScheme = darkMode && hasDarkStyles ? "dark" : "light"

        // Use the app appearance for email styles and picture sources.
        let activeQuery = "(min-width: 0px)"
        let inactiveQuery = "(max-width: 0px) and (min-width: 1px)"
        let queryOptions: String.CompareOptions = [.regularExpression, .caseInsensitive]
        var content = html.replacingOccurrences(
            of: #"\(\s*prefers-color-scheme\s*:\s*dark\s*\)"#,
            with: darkMode ? activeQuery : inactiveQuery, options: queryOptions
        ).replacingOccurrences(
            of: #"\(\s*prefers-color-scheme\s*:\s*light\s*\)"#,
            with: darkMode ? inactiveQuery : activeQuery, options: queryOptions)
        // A sender's viewport width must not replace the app's viewport.
        content = content.replacingOccurrences(
            of: #"<meta\b[^>]*\bname\s*=\s*["']?viewport\b[^>]*>"#, with: "", options: queryOptions)

        for (id, dataURL) in inline {
            let encoded = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
            for value in Set([id, encoded]) {
                let pattern = "cid:" + NSRegularExpression.escapedPattern(for: value) + #"(?=["'\s)>]|$)"#
                content = content.replacingOccurrences(
                    of: pattern, with: dataURL, options: [.regularExpression, .caseInsensitive])
            }
        }
        let sources = allowRemote ? "data: https: http:" : "data:"
        // Invert light email text and backgrounds together. Reverse the filter for media.
        let inversionStyles = invert ? """
            html{background:#1a1a1a}
            body{filter:invert(0.9) hue-rotate(180deg)}
            img,video,canvas,[background],[style*="url("]{filter:invert(1) hue-rotate(180deg)}
            :is([background],[style*="url("]) :is(img,video,canvas,[background],[style*="url("]){filter:none}
            """ : ""
        let head = """
            <meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; img-src \(sources); font-src 'none'; media-src 'none'; object-src 'none'; frame-src 'none'; form-action 'none'; base-uri 'none'"><meta name="referrer" content="no-referrer"><style>html,body{margin:0;min-width:0}html{color-scheme:\(canvasScheme)}body{background:Canvas;color:CanvasText;font-family:system-ui;overflow-wrap:anywhere}img,table{max-width:100%!important}img{height:auto!important}pre{white-space:pre-wrap}\(inversionStyles)</style>
            """
        let readerStyles = readerMode ? """
            <style>
            body,p,div,span,font,li,td,th,blockquote,a{line-height:1.4!important;overflow-wrap:anywhere!important}
            table,td,th{min-width:0!important}
            </style>
            """ : ""
        return "<!doctype html><html><head>\(head)\(readerStyles)</head><body>\(content)</body></html>"
    }
}
