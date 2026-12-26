import Foundation

// The text views on both platforms report UTF-16 offsets.
struct MarkdownEdit: Equatable {
    let range: NSRange
    let replacement: String
    let selection: NSRange

    enum Style {
        case bold, italic, underline, code, quote, bullet, ordered
        case heading(Int)
        case link(String)
    }

    static func make(_ style: Style, in text: String, selection: NSRange) -> MarkdownEdit? {
        let original = text as NSString
        guard Range(selection, in: text) != nil else { return nil }
        func selectedLines() -> NSRange {
            var lines = original.lineRange(for: selection)
            while lines.length > 0 && [10, 13].contains(original.character(at: NSMaxRange(lines) - 1)) {
                lines.length -= 1
            }
            return lines
        }
        func surround(_ range: NSRange, _ prefix: String, _ suffix: String, placeholder: String = "text")
            -> MarkdownEdit
        {
            let selected = original.substring(with: range)
            let left = range.location - prefix.utf16.count
            let right = NSMaxRange(range)
            if left >= 0, right + suffix.utf16.count <= original.length,
                original.substring(with: NSRange(location: left, length: prefix.utf16.count)) == prefix,
                original.substring(with: NSRange(location: right, length: suffix.utf16.count)) == suffix
            {
                return MarkdownEdit(
                    range: NSRange(location: left, length: right - left + suffix.utf16.count),
                    replacement: selected, selection: NSRange(location: left, length: range.length))
            }
            let inner = selected.isEmpty ? placeholder : selected
            return MarkdownEdit(
                range: range, replacement: prefix + inner + suffix,
                selection: NSRange(
                    location: range.location + prefix.utf16.count, length: inner.utf16.count))
        }

        switch style {
        case .bold: return surround(selection, "**", "**")
        case .italic: return surround(selection, "_", "_")
        case .underline: return surround(selection, "++", "++")
        case .code:
            let fence = String(repeating: "\u{60}", count: 3)
            return surround(selectedLines(), fence + "\n", "\n" + fence, placeholder: "code")
        case .link(let address):
            guard let url = URL(string: address),
                ["https", "http", "mailto"].contains(url.scheme?.lowercased() ?? "")
            else { return nil }
            let escaped = url.absoluteString.replacingOccurrences(of: ")", with: "%29")
            return surround(selection, "[", "](" + escaped + ")", placeholder: address)
        case .heading, .quote, .bullet, .ordered:
            let lines = selectedLines()
            let input = original.substring(with: lines).components(separatedBy: "\n")
            let prefixes = input.indices.map { index -> String in
                switch style {
                case .heading(let level): return level == 0 ? "" : String(repeating: "#", count: level) + " "
                case .quote: return "> "
                case .bullet: return "- "
                case .ordered: return "\(index + 1). "
                default: return ""
                }
            }
            let clear = input.indices.allSatisfy { input[$0].hasPrefix(prefixes[$0]) }
            let output = input.indices.map { index in
                let plain = input[index].replacing(/^(?:#{1,6}\s+|>\s?|[-*+]\s+|\d+[.)]\s+)/, with: "")
                return (clear ? "" : prefixes[index]) + plain
            }.joined(separator: "\n")
            let length = output.utf16.count
            let after =
                selection.length > 0
                ? NSRange(location: lines.location, length: length)
                : NSRange(
                    location: max(lines.location, selection.location + length - lines.length), length: 0)
            return MarkdownEdit(range: lines, replacement: output, selection: after)
        }
    }
}
