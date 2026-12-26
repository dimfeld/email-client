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
    static func document(_ html: String, allowRemote: Bool, inline: [String: String]) -> String {
        var content = html
        for (id, dataURL) in inline {
            let encoded = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
            for value in Set([id, encoded]) {
                let pattern = "cid:" + NSRegularExpression.escapedPattern(for: value) + #"(?=["'\s)>]|$)"#
                content = content.replacingOccurrences(
                    of: pattern, with: dataURL, options: [.regularExpression, .caseInsensitive])
            }
        }
        let sources = allowRemote ? "data: https: http:" : "data:"
        let head = """
            <meta charset="utf-8"><meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; img-src \(sources); font-src 'none'; media-src 'none'; object-src 'none'; frame-src 'none'; form-action 'none'; base-uri 'none'"><meta name="referrer" content="no-referrer"><style>html,body{margin:0;min-width:0}html{color-scheme:light dark}body{font-family:system-ui;overflow-wrap:anywhere}img,table{max-width:100%!important}img{height:auto!important}pre{white-space:pre-wrap}</style>
            """
        return "<!doctype html><html><head>\(head)</head><body>\(content)</body></html>"
    }
}
