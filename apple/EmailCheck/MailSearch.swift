import SwiftUI

struct MailSearch<Content: View>: View {
    let focusedPane: FocusState<MailPane?>.Binding
    @ViewBuilder let content: (Bool) -> Content
    @Environment(Mailbox.self) private var box
    @Environment(MailNavigation.self) private var nav
    private var focused: Bool { focusedPane.wrappedValue == .search }
    @State private var suggestions: [SearchSuggestion] = []
    @State private var source: SearchSuggestionSource?
    @State private var selection = SearchSelection()
    @State private var dismissed = false

    private struct Scope: Equatable {
        let account: String?
        let version: String?
        let offline: Bool
    }

    private struct Lookup: Equatable {
        let text: String
        let source: ObjectIdentifier?
    }

    private var scope: Scope? {
        guard focused else { return nil }
        return Scope(account: nav.account, version: box.state.library?.version, offline: box.offline)
    }

    private var showing: Bool {
        focused && !dismissed && !suggestions.isEmpty && source?.account == nav.account
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                field
                #if os(iOS)
                    if focused {
                        Button("Cancel") { cancel() }
                    }
                #endif
            }
            .padding(.horizontal, 12).padding(.vertical, 9)
            Divider()
            content(showing)
                .scrollDismissesKeyboard(.immediately)
                .onChange(of: nav.selected) { _, id in
                    if focused && id != nil { focusedPane.wrappedValue = nil }
                }
                .overlay(alignment: .top) {
                    if showing {
                        SuggestionList(items: suggestions, active: selection.id, choose: choose)
                            .padding(.horizontal, 10).padding(.top, 3)
                    }
                }
        }
        .onChange(of: focused) {
            dismissed = false
            selection = SearchSelection()
        }
        .onChange(of: nav.search) {
            dismissed = false
            selection = SearchSelection()
            suggestions = []
        }
        .task(id: Lookup(text: nav.search, source: source.map(ObjectIdentifier.init))) {
            guard let source, source.account == nav.account else { return }
            let matches = await source.suggestions(for: nav.search)
            if !Task.isCancelled { suggestions = matches }
        }
        .onChange(of: nav.destination) {
            if focused { focusedPane.wrappedValue = nil }
        }
        .task(id: scope) {
            source = nil
            suggestions = []
            guard let scope else { return }
            // Show saved addresses first, even if a server is slow or unavailable.
            let local = try? await box.cache.suggestionSource(account: scope.account)
            guard !Task.isCancelled else { return }
            source = local
            guard !scope.offline,
                let domains = try? await box.searchDomains(account: scope.account),
                !Task.isCancelled,
                let full = try? await box.cache.suggestionSource(account: scope.account, domains: domains),
                !Task.isCancelled
            else { return }
            source = full
        }
    }

    private var field: some View {
        @Bindable var nav = nav
        return HStack(spacing: 7) {
            Button("Search Mail", systemImage: "magnifyingglass") {
                dismissed = false
                focusedPane.wrappedValue = .search
            }
            .keyboardShortcut("f", modifiers: .command)
            .help("Search Mail (⌘F)")
            .foregroundStyle(focused ? Color.accentColor : Color.secondary)
            TextField("Search mail", text: $nav.search)
                .accessibilityIdentifier("mailSearch")
                .textFieldStyle(.plain)
                .autocorrectionDisabled()
                .focused(focusedPane, equals: .search)
                .submitLabel(.search)
                .onSubmit { submit() }
                #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .onKeyPress(.upArrow) { move(-1) }
                    .onKeyPress(.downArrow) { move(1) }
                    .onKeyPress(.return) {
                        guard showing, selection.id != nil else { return .ignored }
                        submit()
                        return .handled
                    }
                    .onKeyPress(.escape) {
                        escape()
                        return .handled
                    }
                #else
                    .background {
                        if focused {
                            SearchKeys(move: move, submit: submit, escape: escape)
                        }
                    }
                #endif
            if !nav.search.isEmpty {
                Button("Clear Search", systemImage: "xmark.circle.fill") {
                    nav.search = ""
                    focusedPane.wrappedValue = .search
                }
                .foregroundStyle(.secondary)
                .help("Clear Search")
            }
        }
        .searchFieldStyle(focused: focused)
    }

    private func choose(_ suggestion: SearchSuggestion) {
        nav.search = suggestion.query
        focusedPane.wrappedValue = .search
    }

    private func move(_ direction: Int) -> KeyPress.Result {
        guard showing else { return .ignored }
        selection.move(by: direction, in: suggestions)
        return .handled
    }

    private func submit() {
        if showing, let item = suggestions.first(where: { $0.id == selection.id }) {
            choose(item)
        } else {
            focusedPane.wrappedValue = .list
        }
    }

    private func escape() {
        if showing { dismissed = true } else { cancel() }
    }

    private func cancel() {
        nav.search = ""
        focusedPane.wrappedValue = .list
    }
}

extension View {
    func searchFieldStyle(focused: Bool) -> some View {
        buttonStyle(.plain)
            .labelStyle(.iconOnly)
            .padding(.horizontal, 10).padding(.vertical, 8)
            .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 9))
            .overlay {
                if focused {
                    RoundedRectangle(cornerRadius: 9).strokeBorder(Color.accentColor, lineWidth: 1.5)
                        .allowsHitTesting(false)
                }
            }
    }
}

private struct SuggestionList: View {
    let items: [SearchSuggestion]
    let active: String?
    let choose: (SearchSuggestion) -> Void
    @State private var hovered: String?

    var body: some View {
        ViewThatFits(in: .vertical) {
            rows.fixedSize(horizontal: false, vertical: true)
            ScrollViewReader { proxy in
                ScrollView { rows }
                    .onChange(of: active) {
                        if let active { proxy.scrollTo(active) }
                    }
            }
        }
        .padding(4)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(.quaternary) }
        .shadow(color: .black.opacity(0.19), radius: 9, y: 4)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Search suggestions")
        .onChange(of: active) { hovered = nil }
    }

    private var rows: some View {
        VStack(spacing: 1) {
            ForEach(items) { item in
                let selected = (hovered ?? active) == item.id
                Button {
                    choose(item)
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: item.kind == .domain ? "globe" : "person.crop.circle")
                            .font(.title3).foregroundStyle(.tint).frame(width: 22)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.label).font(.body.weight(.medium))
                            if !item.detail.isEmpty {
                                Text(item.detail).font(.caption).foregroundStyle(.secondary)
                            }
                        }.lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 0)
                        Text(item.field + ":").font(.caption.monospaced())
                            .foregroundStyle(.secondary).fixedSize()
                    }
                    .padding(.horizontal, 9).padding(.vertical, 6)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                    .background(
                        selected ? Color.accentColor.opacity(0.16) : .clear,
                        in: RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
                .focusable(false)
                .accessibilityIdentifier("mailSuggestion")
                .accessibilityLabel((item.field == "to" ? "To " : "From ") + item.label)
                .accessibilityValue(item.detail)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .onHover { inside in
                    if inside { hovered = item.id } else if hovered == item.id { hovered = nil }
                }
            }
        }
    }
}

#if os(macOS)
    // The AppKit field editor consumes arrow keys before SwiftUI receives them.
    // Intercept only unmodified commands in this window while the field has focus.
    private struct SearchKeys: NSViewRepresentable {
        let move: (Int) -> KeyPress.Result
        let submit: () -> Void
        let escape: () -> Void

        func makeNSView(context: Context) -> KeyView { KeyView() }
        func updateNSView(_ view: KeyView, context: Context) { view.actions = self }

        final class KeyView: NSView {
            var actions: SearchKeys?
            private var monitor: Any?

            override func viewDidMoveToWindow() {
                super.viewDidMoveToWindow()
                if let monitor { NSEvent.removeMonitor(monitor) }
                monitor = nil
                guard window != nil else { return }
                monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                    let handled = MainActor.assumeIsolated { self?.handle(event) ?? false }
                    return handled ? nil : event
                }
            }

            private func handle(_ event: NSEvent) -> Bool {
                guard let actions, let window, event.window === window, window.attachedSheet == nil,
                    let editor = window.firstResponder as? NSTextView, !editor.hasMarkedText(),
                    event.modifierFlags.isDisjoint(with: [.command, .option, .control, .shift])
                else { return false }
                if event.specialKey == .upArrow { return actions.move(-1) == .handled }
                if event.specialKey == .downArrow { return actions.move(1) == .handled }
                switch event.charactersIgnoringModifiers {
                case "\r", "\u{3}": actions.submit()
                case "\u{1b}": actions.escape()
                default: return false
                }
                return true
            }
        }
    }
#endif
