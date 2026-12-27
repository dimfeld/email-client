import SwiftUI

#if os(macOS)
    private struct ToggleChatKey: FocusedValueKey {
        typealias Value = @MainActor () -> Void
    }

    extension FocusedValues {
        var toggleChat: (@MainActor () -> Void)? {
            get { self[ToggleChatKey.self] }
            set { self[ToggleChatKey.self] = newValue }
        }
    }

    struct ChatCommands: Commands {
        @FocusedValue(\.toggleChat) private var toggleChat

        var body: some Commands {
            CommandGroup(after: .sidebar) {
                Button("Toggle Chat") { toggleChat?() }
                    .keyboardShortcut("\\", modifiers: .control)
                    .disabled(toggleChat == nil)
            }
        }
    }
#endif

struct ChatButton: View {
    var context: ChatContext?
    @Environment(Mailbox.self) private var box
    @Environment(MailNavigation.self) private var nav

    private var title: LocalizedStringKey {
        if context != nil { return "Ask About This Message" }
        #if os(macOS)
            if nav.showChatSidebar { return "Hide Chat" }
        #endif
        return "Chat with Email"
    }

    var body: some View {
        Button(title, systemImage: "bubble.left.and.text.bubble.right") {
            nav.activateChat(context: context, in: box)
        }
        .help(title)
        .accessibilityIdentifier("emailChat")
    }
}

extension MailNavigation {
    func activateChat(context: ChatContext? = nil, in box: Mailbox) {
        guard panel == nil, !schedulePresentation.sheet, box.alert == nil else { return }
        #if os(macOS)
            if context == nil && (showChatSidebar || !chat.turns.isEmpty || !chat.question.isEmpty) {
                showChatSidebar.toggle()
                return
            }
        #endif
        Task {
            do {
                let selected: ChatContext?
                if let context { selected = context }
                else { selected = try await selectedChatContext(in: box) }
                guard panel == nil else { return }
                if chat.turns.isEmpty || (selected != nil && chat.context != selected) {
                    chat.reset(account: account, context: selected)
                }
                #if os(macOS)
                    chatInitialContext = selected
                    showChatSidebar = true
                #else
                    panel = .chat(selected)
                #endif
            } catch { box.alert = error.localizedDescription }
        }
    }

    private func selectedChatContext(in box: Mailbox) async throws -> ChatContext? {
        if organizer == .notes,
            let item = box.state.library?.notes.first(where: { $0.id == notes.selected })
        {
            return .item(ChatItem(kind: .note, id: item.id), title: item.title)
        }
        if organizer == .todos,
            let item = box.state.library?.todos.first(where: { $0.id == todos.selected })
        {
            return .item(ChatItem(kind: .todo, id: item.id), title: item.title)
        }
        guard folder != nil, let id = selected,
            let message = try await box.cache.thread(id)?.messages.last, id == selected
        else { return nil }
        return .email(
            TodoSource(account: id.account, key: id.key, message: message.id), title: message.subject)
    }
}

struct ChatPanel: View {
    let initial: ChatContext?
    @Bindable var chat: EmailChat
    @Environment(Mailbox.self) private var box
    @Environment(MailNavigation.self) private var nav
    #if os(iOS)
        @Environment(\.dismiss) private var dismiss
    #endif
    @State private var draft: OutgoingMail?
    @State private var loading = false
    @State private var issue: String?
    @FocusState private var typing: Bool

    var body: some View {
        #if os(macOS)
            content
        #else
            NavigationStack {
                content
                    .navigationTitle("Chat with Email")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Close") {
                                chat.stop()
                                dismiss()
                            }.keyboardShortcut(.cancelAction)
                        }
                        ToolbarItem(placement: .primaryAction) { newChat }
                    }
            }
        #endif
    }

    private var content: some View {
        VStack(spacing: 0) {
            #if os(macOS)
                HStack(spacing: 12) {
                    Text("Chat with Email").font(.headline).accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 0)
                    newChat.help("New Chat")
                    Button("Hide Chat", systemImage: "xmark.circle.fill") {
                        nav.showChatSidebar = false
                    }.help("Hide Chat")
                }
                .labelStyle(.iconOnly).buttonStyle(.borderless)
                .padding(.horizontal).padding(.top, 10)
            #endif
            scope.padding(.horizontal).padding(.vertical, 10)
            Divider()
            conversation
            Divider()
            prompt.padding()
        }
        .sheet(item: $draft) { mail in ComposerView(mail: mail) }
        .issueAlert($issue)
        #if os(iOS)
            .onAppear { typing = !box.offline }
        #endif
        .onChange(of: box.offline) { _, offline in if offline { chat.stop() } }
        .onDisappear { chat.stop() }
    }

    private var newChat: some View {
        Button("New Chat", systemImage: "square.and.pencil") {
            chat.reset(account: chat.account, context: initial)
            typing = true
        }.disabled(chat.busy)
    }

    private var scope: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker(
                "Search",
                selection: Binding(
                    get: { chat.account },
                    set: { account in
                        chat.reset(account: account, context: initial)
                    })
            ) {
                Text("All Accounts").tag(String?.none)
                ForEach(box.state.info.accounts) { account in
                    Text(account.email).tag(Optional(account.email))
                }
            }
            .pickerStyle(.menu).disabled(chat.busy)
            if let context = chat.context {
                HStack {
                    Label(context.title.isEmpty ? "Untitled" : context.title, systemImage: symbol(context))
                        .lineLimit(1).foregroundStyle(.secondary)
                    Spacer()
                    if chat.turns.isEmpty && !chat.busy {
                        Button("Remove Context", systemImage: "xmark.circle.fill") {
                            let question = chat.question
                            chat.reset(account: chat.account)
                            chat.question = question
                        }.labelStyle(.iconOnly).buttonStyle(.borderless)
                    }
                }.font(.callout)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func symbol(_ context: ChatContext) -> String {
        switch context {
        case .email: "envelope"
        case .item(let item, _): item.kind == .note ? "note.text" : "checklist"
        }
    }

    private var conversation: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if chat.turns.isEmpty && !chat.busy {
                        Text(
                            "Ask about downloaded mail, notes and to-dos. OpenAI and, if configured, Jev receive relevant content. Requested changes take effect immediately. You review and send drafts yourself."
                        )
                        .foregroundStyle(.secondary)
                        Button("Triage Inbox", systemImage: "tray.full") {
                            chat.question =
                                "Summarize recent inbox mail that needs attention. Do not change messages or create drafts."
                            chat.ask(in: box)
                        }
                        .buttonStyle(.bordered).disabled(box.offline)
                    }
                    ForEach(chat.turns) { turn in
                        question(turn.question)
                        if !turn.progress.isEmpty {
                            DisclosureGroup("Activity") { steps(turn.progress) }.font(.callout)
                        }
                        answer(turn.result)
                    }
                    if let pending = chat.pendingQuestion {
                        question(pending)
                        HStack {
                            ProgressView().controlSize(.small)
                            Text("Working…").foregroundStyle(.secondary)
                        }
                        steps(chat.progress)
                        if !chat.partial.isEmpty { Text(chat.partial).textSelection(.enabled) }
                    }
                    if let error = chat.issue {
                        Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.orange)
                    }
                    Color.clear.frame(height: 1).id("end")
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding()
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: chat.partial) { proxy.scrollTo("end", anchor: .bottom) }
            .onChange(of: chat.progress.last?.text) { proxy.scrollTo("end", anchor: .bottom) }
            .onChange(of: chat.pendingQuestion, initial: true) { proxy.scrollTo("end", anchor: .bottom) }
        }
    }

    private func steps(_ updates: [ChatProgress]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(updates) { step in
                Label(
                    step.text,
                    systemImage: !step.done
                        ? "ellipsis.circle"
                        : step.text.hasSuffix(" failed.") ? "exclamationmark.triangle" : "checkmark.circle")
            }
        }.font(.callout).foregroundStyle(.secondary)
    }

    private func question(_ text: String) -> some View {
        Text(text).textSelection(.enabled).padding(12)
            .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 14))
            .frame(maxWidth: .infinity, alignment: .trailing)
    }

    private func answer(_ value: ChatAnswer) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(linked(value)).textSelection(.enabled)
                .environment(
                    \.openURL,
                    OpenURLAction { url in
                        guard url.scheme == "email-check-source", let id = Int(url.lastPathComponent),
                            let target = value.target(id, account: chat.account)
                        else { return .discarded }
                        open(target)
                        return .handled
                    })
            ForEach(value.sources) { source in
                if let target = value.target(source.id, account: chat.account),
                    source.account == target.account
                {
                    Button {
                        open(target)
                    } label: {
                        VStack(alignment: .leading) {
                            Label("[\(source.id)] \(source.subject)", systemImage: "envelope").lineLimit(2)
                            Text(source.from).font(.caption).lineLimit(1).foregroundStyle(.secondary)
                        }
                    }.buttonStyle(.borderless)
                }
            }
            ForEach(value.actions.indices, id: \.self) { index in
                action(value.actions[index], in: value)
            }
        }.disabled(loading || chat.busy)
    }

    private func linked(_ value: ChatAnswer) -> AttributedString {
        var result = AttributedString(value.answer)
        for match in value.answer.matches(of: /\[([0-9]+)\]/) {
            guard let id = Int(match.1), value.target(id, account: chat.account) != nil,
                let range = Range(match.range, in: result)
            else { continue }
            result[range].link = URL(string: "email-check-source:///message/\(id)")
        }
        return result
    }

    @ViewBuilder private func action(_ item: ChatAction, in value: ChatAnswer) -> some View {
        if let id = item.draftID {
            Button(item.label, systemImage: "doc.text") {
                perform { draft = try await box.openSharedDraft(id, account: chat.account) }
            }.buttonStyle(.borderedProminent).disabled(box.offline)
        } else if let id = item.itemID, item.kind == .note || item.kind == .todo {
            Button(item.label, systemImage: item.kind == .note ? "note.text" : "checklist") {
                perform {
                    if !box.offline { try await box.refreshLibrary() }
                    if item.kind == .note, let note = box.state.library?.notes.first(where: { $0.id == id })
                    {
                        nav.open(note)
                    } else if item.kind == .todo,
                        let todo = box.state.library?.todos.first(where: { $0.id == id })
                    {
                        nav.open(todo)
                    } else {
                        throw MailError.server(404, "The item is no longer available.")
                    }
                    #if os(iOS)
                        dismiss()
                    #endif
                }
            }.buttonStyle(.bordered)
        } else if let id = item.itemID, let target = value.target(id, account: chat.account) {
            Button(item.label, systemImage: "checkmark.circle") { open(target) }.buttonStyle(.bordered)
        } else {
            Label(item.label, systemImage: "checkmark.circle")
        }
    }

    private func open(_ target: TodoSource) {
        perform {
            try await box.openSource(target)
            nav.open(target)
            #if os(iOS)
                dismiss()
            #endif
        }
    }

    private func perform(_ work: @escaping @MainActor () async throws -> Void) {
        guard !loading else { return }
        loading = true
        Task {
            defer { loading = false }
            do { try await work() } catch { issue = error.localizedDescription }
        }
    }

    private var prompt: some View {
        VStack(alignment: .leading, spacing: 8) {
            if box.offline {
                Label("Chat needs a server connection.", systemImage: "wifi.slash")
                    .font(.callout).foregroundStyle(.secondary)
            }
            HStack(alignment: .bottom) {
                TextField("Ask a question", text: $chat.question, axis: .vertical)
                    .lineLimit(1...6).textFieldStyle(.roundedBorder).focused($typing)
                    .disabled(chat.busy || box.offline)
                    #if os(macOS)
                        .background {
                            if nav.showChatSidebar {
                                ChatPromptFocus {
                                    guard nav.showChatSidebar, !chat.busy, !box.offline else { return }
                                    typing = true
                                }
                            }
                        }
                    #endif
                if chat.busy {
                    Button("Stop", systemImage: "stop.fill") { chat.stop() }
                        .buttonStyle(.bordered)
                } else {
                    Button("Ask", systemImage: "arrow.up") { chat.ask(in: box) }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.return, modifiers: .command)
                        .disabled(
                            box.offline || loading
                                || chat.question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                if loading { ProgressView().controlSize(.small) }
            }
        }
    }
}

#if os(macOS)
    private struct ChatPromptFocus: NSViewRepresentable {
        let focus: () -> Void

        func makeNSView(context: Context) -> Attachment { Attachment() }
        func updateNSView(_ view: Attachment, context: Context) { view.focus = focus }

        final class Attachment: NSView {
            var focus: (() -> Void)?

            override func viewDidMoveToWindow() {
                super.viewDidMoveToWindow()
                guard let window else { return }
                // The inspector can appear before AppKit attaches the prompt to the window.
                DispatchQueue.main.async { [weak self] in
                    guard self?.window === window else { return }
                    self?.focus?()
                }
            }
        }
    }
#endif
