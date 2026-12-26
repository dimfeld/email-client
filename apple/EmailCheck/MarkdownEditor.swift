import SwiftUI

struct MarkdownEditor: View {
    @Binding var text: String
    let label: String
    @State private var controls = MarkdownControls()
    @State private var address = ""
    @State private var addingLink = false
    @State private var preview = false
    @Environment(\.isEnabled) private var editable
    @FocusState private var linkFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(label).font(.headline)
                Spacer()
                if editable {
                    Button(preview ? "Edit" : "Preview", systemImage: preview ? "pencil" : "eye") {
                        preview.toggle()
                    }.buttonStyle(.borderless)
                }
            }
            if preview || !editable {
                MarkdownPreview(text: text)
            } else {
                ScrollView(.horizontal) {
                    HStack(spacing: 5) {
                        Menu {
                            Button("Paragraph") { controls.apply(.heading(0)) }
                            ForEach(1...3, id: \.self) { level in
                                Button("Heading \(level)") { controls.apply(.heading(level)) }
                            }
                        } label: {
                            Label("Paragraph style", systemImage: "textformat.size")
                        }
                        .menuStyle(.borderlessButton).fixedSize()
                        tool("Bold", "bold") { controls.apply(.bold) }
                            .keyboardShortcut("b", modifiers: .command)
                        tool("Italic", "italic") { controls.apply(.italic) }
                            .keyboardShortcut("i", modifiers: .command)
                        tool("Underline", "underline") { controls.apply(.underline) }
                            .keyboardShortcut("u", modifiers: .command)
                        Divider()
                        tool("Bullet List", "list.bullet") { controls.apply(.bullet) }
                        tool("Numbered List", "list.number") { controls.apply(.ordered) }
                        tool("Quote", "text.quote") { controls.apply(.quote) }
                        tool("Code", "chevron.left.forwardslash.chevron.right") { controls.apply(.code) }
                        tool("Insert Link", "link") {
                            address = ""
                            addingLink.toggle()
                            linkFocused = addingLink
                        }
                        Divider()
                        tool("Undo", "arrow.uturn.backward") { controls.undoManager?.undo() }
                        tool("Redo", "arrow.uturn.forward") { controls.undoManager?.redo() }
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .padding(.horizontal, 6)
                }
                .scrollIndicators(.hidden)
                #if os(iOS)
                    .frame(height: 44)
                #else
                    .frame(height: 34)
                #endif
                .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 8))
                if addingLink {
                    HStack {
                        TextField("https://example.com", text: $address)
                            .textFieldStyle(.roundedBorder)
                            .accessibilityLabel("Link URL")
                            .focused($linkFocused)
                            .autocorrectionDisabled()
                            #if os(iOS)
                                .keyboardType(.URL).textInputAutocapitalization(.never)
                            #endif
                            .onSubmit(insertLink)
                        Button("Apply", action: insertLink)
                            .disabled(!validAddress)
                        Button("Cancel") { addingLink = false }
                    }
                }
                MarkdownInput(text: $text, label: label, controls: controls)
                    .frame(minHeight: 220, maxHeight: .infinity)
                    .accessibilityLabel(label)
                Text("Type or paste Markdown. Select text to format it.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var validAddress: Bool {
        ["https", "http", "mailto"].contains(URL(string: address)?.scheme?.lowercased() ?? "")
    }

    private func insertLink() {
        guard validAddress else { return }
        controls.apply(.link(address))
        addingLink = false
    }

    private func tool(_ name: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(name, systemImage: symbol).frame(minWidth: 25, minHeight: 32).mailTapTarget()
        }
        .help(name)
    }
}

#if os(macOS)
    private typealias NativeEditor = NSTextView
    private typealias PlatformEditor = NSViewRepresentable
#else
    private typealias NativeEditor = UITextView
    private typealias PlatformEditor = UIViewRepresentable
#endif

@MainActor
private final class MarkdownControls: NSObject {
    weak var view: NativeEditor?
    var value: Binding<String>?
    var undoManager: UndoManager? { view?.undoManager }

    func apply(_ style: MarkdownEdit.Style) {
        guard let view else { return }
        #if os(macOS)
            guard let edit = MarkdownEdit.make(style, in: view.string, selection: view.selectedRange()) else {
                return
            }
            view.window?.makeFirstResponder(view)
            view.insertText(edit.replacement, replacementRange: edit.range)
            view.setSelectedRange(edit.selection)
            view.scrollRangeToVisible(edit.selection)
        #else
            guard let edit = MarkdownEdit.make(style, in: view.text, selection: view.selectedRange),
                let first = view.position(from: view.beginningOfDocument, offset: edit.range.location),
                let last = view.position(from: first, offset: edit.range.length),
                let range = view.textRange(from: first, to: last)
            else { return }
            view.becomeFirstResponder()
            view.replace(range, withText: edit.replacement)
            view.selectedRange = edit.selection
            view.scrollRangeToVisible(edit.selection)
            value?.wrappedValue = view.text
        #endif
    }
}

#if os(macOS)
    extension MarkdownControls: NSTextViewDelegate {
        func textDidChange(_ notification: Notification) {
            if let view { value?.wrappedValue = view.string }
        }
    }
#else
    extension MarkdownControls: UITextViewDelegate {
        func textViewDidChange(_ textView: UITextView) { value?.wrappedValue = textView.text }
    }
#endif

private struct MarkdownInput: PlatformEditor {
    @Binding var text: String
    let label: String
    let controls: MarkdownControls

    #if os(macOS)
        func makeNSView(context: Context) -> NSScrollView {
            let scroll = NSTextView.scrollableTextView()
            scroll.drawsBackground = false
            scroll.borderType = .noBorder
            let view = scroll.documentView as! NSTextView
            view.drawsBackground = false
            view.isRichText = false
            view.allowsUndo = true
            view.font = .systemFont(ofSize: NSFont.systemFontSize + 1)
            view.textColor = .textColor
            view.isAutomaticQuoteSubstitutionEnabled = false
            view.isAutomaticDashSubstitutionEnabled = false
            view.string = text
            view.setAccessibilityLabel(label)
            view.delegate = controls
            controls.view = view
            controls.value = $text
            return scroll
        }

        func updateNSView(_ scroll: NSScrollView, context: Context) {
            guard let view = scroll.documentView as? NSTextView else { return }
            controls.value = $text
            if view.string != text && !view.hasMarkedText() { view.string = text }
        }
    #else
        func makeUIView(context: Context) -> UITextView {
            let view = UITextView()
            view.backgroundColor = .clear
            view.font = .preferredFont(forTextStyle: .body)
            view.adjustsFontForContentSizeCategory = true
            view.smartQuotesType = .no
            view.smartDashesType = .no
            view.text = text
            view.accessibilityLabel = label
            view.delegate = controls
            controls.view = view
            controls.value = $text
            return view
        }

        func updateUIView(_ view: UITextView, context: Context) {
            controls.value = $text
            if view.text != text && view.markedTextRange == nil { view.text = text }
        }
    #endif
}

private struct MarkdownPreview: View {
    let text: String

    private struct Line: Identifiable {
        let id: Int
        let content: String
        let code: Bool
    }

    private var lines: [Line] {
        var code = false
        return text.components(separatedBy: "\n").enumerated().compactMap { index, line in
            if line.hasPrefix(String(repeating: "\u{60}", count: 3)) {
                code.toggle()
                return nil
            }
            return Line(id: index, content: line, code: code)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(lines) { line in
                if line.code {
                    Text(verbatim: line.content).font(.system(.body, design: .monospaced))
                        .padding(.horizontal, 6).frame(maxWidth: .infinity, alignment: .leading)
                        .background(.quaternary)
                } else if let heading = line.content.firstMatch(of: /^(#{1,6})\s+(.*)$/) {
                    inline(String(heading.2)).font(
                        heading.1.count == 1 ? .title : heading.1.count == 2 ? .title2 : .headline
                    ).bold()
                } else if line.content.hasPrefix("> ") {
                    inline(String(line.content.dropFirst(2))).italic()
                        .padding(.leading, 12).overlay(alignment: .leading) {
                            Rectangle().fill(.tint).frame(width: 3)
                        }
                } else {
                    inline(line.content.replacing(/^\s*[-*+]\s+/, with: "•  "))
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .textSelection(.enabled)
        .environment(
            \.openURL,
            OpenURLAction { url in
                ["https", "http", "mailto"].contains(url.scheme?.lowercased() ?? "")
                    ? .systemAction : .discarded
            })
    }

    private func inline(_ line: String) -> Text {
        func formatted(_ part: Substring) -> AttributedString {
            (try? AttributedString(
                markdown: String(part),
                options: .init(
                    interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(String(part))
        }
        var start = line.startIndex
        var result = AttributedString()
        // The web editor uses paired ++ markers for underline.
        for match in line.matches(of: /\+\+(.+?)\+\+/) {
            result.append(formatted(line[start..<match.range.lowerBound]))
            var value = formatted(match.1)
            value.underlineStyle = .single
            result.append(value)
            start = match.range.upperBound
        }
        result.append(formatted(line[start...]))
        return Text(result)
    }
}
