import SwiftUI
#if os(macOS)
    import AppKit
#elseif os(iOS)
    import UniformTypeIdentifiers
#endif

struct Reader: View {
    let row: ThreadSummary
    var focusedPane: FocusState<MailPane?>.Binding
    @Environment(Mailbox.self) private var box
    @Environment(MailNavigation.self) private var nav
    @State private var thread: MailThread?
    @State private var didOpen = false
    @State private var showHistory = false
    @State private var issue: String?

    private struct ReaderKey: Equatable {
        let version: String
        let pending: [UUID]
    }

    var body: some View {
        Group {
            if let thread, let latest = thread.messages.last {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 20) {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(row.subject)
                                    .font(.title2.bold())
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                                Label(row.id.account, systemImage: "person.crop.circle")
                                    .font(.callout).foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                                    .accessibilityLabel("Account \(row.id.account)")
                            }
                            if box.state.info.pinned.contains(row.id) {
                                OfflineFiles(thread: thread)
                            }
                            if let wake = row.wakeDate {
                                VStack(alignment: .leading, spacing: 8) {
                                    Label(
                                        "Snoozed until \(wake.formatted(date: .abbreviated, time: .shortened))",
                                        systemImage: "clock")
                                    ChangeButton(action: .unsnooze, row: row).buttonStyle(.borderless)
                                }
                                .font(.callout)
                            }
                            if thread.messages.count > 1 {
                                let count = thread.messages.count - 1
                                Button {
                                    withAnimation { showHistory.toggle() }
                                } label: {
                                    Label(
                                        count == 1 ? "1 earlier message" : "\(count) earlier messages",
                                        systemImage: showHistory ? "chevron.down" : "chevron.right"
                                    )
                                }
                                .buttonStyle(.plain).foregroundStyle(.secondary)
                                .help(showHistory ? "Hide Earlier Messages" : "Show Earlier Messages")
                                if showHistory {
                                    ForEach(thread.messages.dropLast()) { message in
                                        Divider()
                                        MessageView(id: thread.id, message: message, expanded: true).id(
                                            message.id)
                                    }
                                }
                            }
                            Divider()
                            MessageView(id: thread.id, message: latest, expanded: true).id(latest.id)
                            #if os(macOS)
                                HStack(spacing: 12) {
                                    ReplyButton(id: row.id, message: latest, mode: .reply)
                                    ReplyButton(id: row.id, message: latest, mode: .replyAll)
                                    ReplyButton(id: row.id, message: latest, mode: .forward)
                                }
                                .buttonStyle(.bordered)
                                .labelStyle(.titleOnly)
                            #endif
                        }
                        .frame(maxWidth: 760, alignment: .leading)
                        .padding(20)
                        .frame(maxWidth: .infinity)
                        #if os(macOS)
                            .background { PaneKeys(focusedPane: focusedPane, nav: nav) }
                        #endif
                    }
                    .focusable()
                    .focused(focusedPane, equals: .detail)
                    .onKeyPress(.leftArrow) {
                        focusedPane.wrappedValue = .list
                        return .handled
                    }
                    .toolbar { ReaderToolbar(row: row, latest: latest) }
                    #if os(iOS)
                        .scrollDismissesKeyboard(nav.inlineReplies[row.id] == nil ? .automatic : .never)
                        .toolbar(nav.inlineReplies[row.id] == nil ? .automatic : .hidden, for: .bottomBar)
                        .safeAreaInset(edge: .bottom, spacing: 0) {
                            if let mail = nav.inlineReplies[row.id] {
                                InlineReplyView(mail: mail, thread: row.id).id(mail.id)
                            }
                        }
                    #endif
                    .task(id: nav.sourceMessage) {
                        if let message = nav.sourceMessage {
                            if message != latest.id { showHistory = true }
                            await Task.yield()
                            guard !Task.isCancelled, nav.sourceMessage == message else { return }
                            proxy.scrollTo(message, anchor: .top)
                            nav.sourceMessage = nil
                        }
                    }
                }
            } else if let issue {
                ContentUnavailableView(
                    "Cannot Open Mail", systemImage: "envelope.badge", description: Text(issue))
            } else {
                ProgressView()
            }
        }
        .navigationTitle("")
        #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
        #endif
        .task(
            id: ReaderKey(
                version: row.version,
                pending: box.state.pending.filter { $0.change.thread == row.id }.map(\.id))
        ) {
            do {
                let saved = try await box.cache.thread(row.id)
                try Task.checkCancellation()
                guard let saved else { throw MailError.missingThread }
                thread = saved
                if !didOpen {
                    didOpen = true
                    showHistory =
                        nav.sourceMessage != nil || !nav.search.isEmpty
                        || saved.messages.dropLast().contains { $0.labels.contains("UNREAD") }
                    if row.unread
                        && box.state.info.accounts.contains(where: {
                            $0.email == row.id.account && $0.connected
                        })
                    {
                        await box.change(.markRead, thread: row.id)
                    }
                }
            } catch {
                if !Task.isCancelled { issue = error.localizedDescription }
            }
        }
    }
}

private struct OfflineFiles: View {
    let thread: MailThread
    @Environment(Mailbox.self) private var box
    @State private var downloading = false
    @State private var issue: String?

    var body: some View {
        let missing = box.state.missingFiles(in: thread)
        let total = thread.messages.reduce(0) { $0 + $1.attachments.count }
        VStack(alignment: .leading, spacing: 6) {
            if missing.isEmpty {
                Label(
                    total == 0 ? "Pinned for offline use" : "Pinned · All files saved offline",
                    systemImage: "pin.fill"
                )
                .foregroundStyle(.secondary)
            } else {
                Label(
                    total == 1
                        ? "Pinned · File not saved"
                        : "Pinned · \(total - missing.count) of \(total) files saved",
                    systemImage: "pin.fill"
                )
                .foregroundStyle(.secondary)
                if downloading {
                    HStack {
                        ProgressView().controlSize(.small)
                        Button {
                            downloading = false
                        } label: {
                            Text("Cancel Download").mailTapTarget()
                        }
                    }
                } else if box.state.info.workOffline {
                    Text("Turn off Work Offline to download files.").foregroundStyle(.secondary)
                } else {
                    let bytes = missing.reduce(Int64(0)) { $0 + Int64($1.file.size) }
                    let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
                    Button {
                        downloading = true
                    } label: {
                        Label("Save All Files · \(size)", systemImage: "arrow.down.circle").mailTapTarget()
                    }
                    .accessibilityIdentifier("saveFiles")
                }
            }
        }
        .font(.callout)
        .buttonStyle(.borderless)
        .task(id: downloading) {
            guard downloading else { return }
            do {
                try await box.saveAttachments(in: thread)
            } catch {
                if !Task.isCancelled { issue = error.localizedDescription }
            }
            if !Task.isCancelled { downloading = false }
        }
        .issueAlert($issue)
    }
}

private struct ReaderToolbar: ToolbarContent {
    let row: ThreadSummary
    let latest: Message
    @Environment(Mailbox.self) private var box
    @Environment(MailNavigation.self) private var nav

    var body: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            neighbor(-1)
                .keyboardShortcut(.upArrow, modifiers: .command)
            neighbor(1)
                .keyboardShortcut(.downArrow, modifiers: .command)
            #if os(macOS)
                let pending = nav.visibleSelection != row.id
                star.disabled(pending)
                archive.disabled(pending)
                ChangeButton(action: .delete, row: row).disabled(pending)
                reply
            #else
                if !nav.schedulePresentation.wide { MailScheduleButton() }
            #endif
            Menu {
                ChatButton()
                #if os(macOS)
                    MailScheduleButton()
                #endif
                ConversationActions(row: row)
                    #if os(macOS)
                        .disabled(pending)
                    #endif
            } label: {
                Label("More Actions", systemImage: "ellipsis.circle")
            }
            .menuIndicator(.hidden)
            .help("More Actions")
        }
        #if os(iOS)
            ToolbarItemGroup(placement: .bottomBar) {
                star
                Spacer()
                if row.inbox || row.canReturnToInbox {
                    archive
                    Spacer()
                }
                ChangeButton(action: .delete, row: row)
                Spacer()
                reply
            }
        #endif
    }

    private func neighbor(_ step: Int) -> some View {
        let destination = nav.neighbor(step)
        let title = step < 0 ? "Previous Conversation" : "Next Conversation"
        return Button(title, systemImage: step < 0 ? "chevron.up" : "chevron.down") {
            if let destination { nav.selected = destination }
        }
        .disabled(destination == nil)
        .help(step < 0 ? "Previous Conversation (⌘↑)" : "Next Conversation (⌘↓)")
    }

    private var star: some View {
        Button {
            nav.perform(row.starred ? .unstar : .star, on: row, in: box)
        } label: {
            Label(row.starred ? "Remove Star" : "Star", systemImage: row.starred ? "star.fill" : "star")
                .foregroundStyle(row.starred ? Color.orange : Color.accentColor)
        }
        .help(row.starred ? "Remove Star (⇧⌘S)" : "Star (⇧⌘S)")
        .keyboardShortcut("s", modifiers: [.command, .shift])
    }

    @ViewBuilder private var archive: some View {
        if row.inbox || row.canReturnToInbox {
            ChangeButton(action: row.inbox ? .archive : .unarchive, row: row)
                .keyboardShortcut("e", modifiers: .command)
        }
    }

    private var reply: some View {
        Menu {
            ReplyButton(id: row.id, message: latest, mode: .reply)
            ReplyButton(id: row.id, message: latest, mode: .replyAll)
            ReplyButton(id: row.id, message: latest, mode: .forward)
        } label: {
            Label("Reply or Forward", systemImage: "arrowshape.turn.up.left")
        }
        .help("Reply or Forward")
    }
}

private struct ReplyButton: View {
    let id: ThreadID
    let message: Message
    let mode: ComposeMode
    @Environment(MailNavigation.self) private var nav

    var body: some View {
        Button {
            nav.reply(to: message, in: id, mode: mode)
        } label: {
            switch mode {
            case .replyAll: Label("Reply All", systemImage: "arrowshape.turn.up.left.2")
            case .forward: Label("Forward", systemImage: "arrowshape.turn.up.right")
            default: Label("Reply", systemImage: "arrowshape.turn.up.left")
            }
        }
    }
}

private struct MessageView: View {
    let id: ThreadID
    let message: Message
    @State private var expanded: Bool
    @State private var showAddresses = false
    @Environment(MailNavigation.self) private var nav

    init(id: ThreadID, message: Message, expanded: Bool) {
        self.id = id
        self.message = message
        self._expanded = State(initialValue: expanded)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack(alignment: .top, spacing: 10) {
                Button {
                    withAnimation { expanded.toggle() }
                } label: {
                    HStack(alignment: .center, spacing: 10) {
                        SenderAvatar(name: message.sender,
                            source: AvatarSource(account: id.account, header: message.from))
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(message.isSent ? "You" : message.sender).font(.headline).lineLimit(2)
                                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            let date = message.date.formatted(date: .abbreviated, time: .shortened)
                            ViewThatFits(in: .horizontal) {
                                Text(date).fixedSize()
                                Text(message.date.formatted(date: .numeric, time: .shortened))
                            }
                            .font(.callout).foregroundStyle(.secondary)
                            .accessibilityLabel(date)
                        }
                        Spacer(minLength: 4)
                    }.contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("\(message.from)\n\(message.date.formatted(date: .complete, time: .shortened))")
                .accessibilityHint(expanded ? "Collapse Message" : "Expand Message")
                #if os(macOS)
                    if expanded {
                        Button(showAddresses ? "Hide Details" : "Details") { showAddresses.toggle() }
                            .font(.callout)
                            .buttonStyle(.link)
                            .fixedSize()
                            .help(showAddresses ? "Hide Addresses" : "Show Addresses")
                    }
                #endif
                Menu {
                    Button(
                        expanded && showAddresses ? "Hide Addresses" : "Show Addresses",
                        systemImage: "person.crop.circle"
                    ) {
                        showAddresses = !expanded || !showAddresses
                        expanded = true
                    }
                    ReplyButton(id: id, message: message, mode: .reply)
                    ReplyButton(id: id, message: message, mode: .replyAll)
                    ReplyButton(id: id, message: message, mode: .forward)
                    let source = TodoSource(account: id.account, key: id.key, message: message.id)
                    ChatButton(context: .email(source, title: message.subject))
                    if !message.isSent {
                        Button("Importance Rules", systemImage: "exclamationmark.circle") {
                            nav.panel = .importance(source)
                        }
                    }
                } label: {
                    Label("Message Actions", systemImage: "ellipsis.circle").mailTapTarget()
                }
                .labelStyle(.iconOnly)
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .help("Message Actions")
                .fixedSize()
            }
            if expanded {
                if showAddresses {
                    Grid(alignment: .topLeading, horizontalSpacing: 12, verticalSpacing: 6) {
                        address("From", message.from)
                        address("To", message.to)
                        address("Cc", message.cc)
                    }
                    .font(.callout)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
                }
                if !message.isSent {
                    ClassificationDetails(message: message)
                }
                if !message.actionItems.isEmpty || !message.reminders.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        extracted(message.actionItems, symbol: "checkmark.circle")
                        extracted(message.reminders, symbol: "bell")
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                }
                if let html = message.bodyHtml, !html.isEmpty {
                    HTMLMessage(thread: id, message: message, html: html)
                } else if !message.body.isEmpty {
                    MessageText(text: message.body)
                } else if !message.snippet.isEmpty {
                    Text(message.snippet).textSelection(.enabled)
                } else if message.attachments.isEmpty {
                    Text("This message has no text.").foregroundStyle(.secondary)
                }
                if message.truncated {
                    Text("The server saved only part of this message.").foregroundStyle(.secondary)
                }
                if message.bodyHtml?.isEmpty != false && !message.quote.isEmpty {
                    DisclosureGroup("Quoted Text") {
                        MessageText(text: message.quote).foregroundStyle(.secondary).padding(.top, 8)
                    }
                    .font(.callout)
                }
                ForEach(message.attachments) { file in
                    AttachmentView(thread: id, message: message.id, file: file)
                }
            } else {
                Text(message.snippet.isEmpty ? message.body : message.snippet)
                    .lineLimit(1).foregroundStyle(.secondary).font(.callout)
            }
        }
    }

    @ViewBuilder private func address(_ label: String, _ value: String) -> some View {
        if !value.isEmpty {
            GridRow {
                Text(label).foregroundStyle(.secondary).fixedSize()
                Text(value).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder private func extracted(_ items: [ExtractedItem], symbol: String) -> some View {
        ForEach(items.indices, id: \.self) { index in
            let item = items[index]
            Label {
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.title).fontWeight(.medium)
                    if let details = item.details { Text(details).font(.callout) }
                    if let due = item.dueAt ?? item.remindAt {
                        Text(due).font(.caption).foregroundStyle(.secondary)
                    }
                    let source = TodoSource(account: id.account, key: id.key, message: message.id)
                    ExtractedTodoButton(item: item, source: source)
                    #if os(iOS)
                        let todo = Todo.extracted(item, source: source)
                        if let day = todo.dueDate, let date = LocalDay.date(day, time: todo.dueTime) {
                            CalendarExports(todo: todo, date: date)
                        }
                    #endif
                }
            } icon: {
                Image(systemName: symbol).foregroundStyle(Color.accentColor)
            }
        }
    }
}

private struct MessageText: View {
    let text: String
    @State private var linked: AttributedString?

    var body: some View {
        Text(linked ?? AttributedString(text))
            .font(.body)
            .lineSpacing(4)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .task(id: text) {
                linked = nil
                let formatted = await Self.linkedText(text)
                if !Task.isCancelled { linked = formatted }
            }
    }

    // Only offer explicit web and mail links in plain text.
    private nonisolated static func linkedText(_ text: String) async -> AttributedString {
        var result = AttributedString(text)
        if let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) {
            for match in detector.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                guard let url = match.url,
                    ["https", "http", "mailto"].contains(url.scheme?.lowercased() ?? ""),
                    let range = Range(match.range, in: text),
                    let converted = Range(range, in: result)
                else { continue }
                result[converted].link = url
            }
        }
        return result
    }
}

private struct AttachmentView: View {
    let thread: ThreadID
    let message: String
    let file: Attachment
    @Environment(Mailbox.self) private var box
    #if os(iOS)
        @State private var export: AttachmentDocument?
        @State private var showingExporter = false
    #endif
    @State private var loading = false
    @State private var issue: String?

    var body: some View {
        let name = file.filename.isEmpty ? "Attachment" : file.filename
        let saved = box.state.files.contains(
            FileRequest(account: thread.account, message: message, id: file.id))
        Button {
            loading = true
            Task {
                defer { loading = false }
                do {
                    let data = try await box.attachment(file, message: message, in: thread)
                    #if os(macOS)
                        let destination = try AppSession.saveToDownloads(data, filename: file.filename)
                        NSWorkspace.shared.activateFileViewerSelecting([destination])
                    #else
                        export = AttachmentDocument(data: data)
                        showingExporter = true
                    #endif
                } catch { issue = error.localizedDescription }
            }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "doc").font(.title2)
                VStack(alignment: .leading, spacing: 4) {
                    Text(name)
                        .fontWeight(.medium).lineLimit(2).truncationMode(.middle)
                    Text(
                        ByteCountFormatter.string(fromByteCount: Int64(file.size), countStyle: .file)
                            + (saved ? " · Saved offline" : " · Download")
                    )
                    .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if loading {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "arrow.down.circle")
                }
            }
            .padding(12)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .help("Download \(name)")
        .disabled(loading)
        #if os(iOS)
            .fileExporter(
                isPresented: $showingExporter, document: export, contentType: .data,
                defaultFilename: AppSession.attachmentFilename(file.filename)
            ) { result in
                if case .failure(let error) = result { issue = error.localizedDescription }
            }
            .onChange(of: showingExporter) { _, showing in
                if !showing { export = nil }
            }
        #endif
        .alert(
            "Cannot Save Attachment",
            isPresented: Binding(get: { issue != nil }, set: { if !$0 { issue = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(issue ?? "")
        }
    }
}

#if os(iOS)
    private struct AttachmentDocument: FileDocument {
        static let readableContentTypes: [UTType] = [.data]
        let data: Data

        init(data: Data) { self.data = data }

        init(configuration: ReadConfiguration) throws {
            guard let data = configuration.file.regularFileContents else {
                throw CocoaError(.fileReadCorruptFile)
            }
            self.data = data
        }

        func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
            FileWrapper(regularFileWithContents: data)
        }
    }
#endif

private struct ExtractedTodoButton: View {
    let item: ExtractedItem
    let source: TodoSource
    @Environment(Mailbox.self) private var box
    @Environment(MailNavigation.self) private var nav
    @State private var saving = false
    @State private var requestID = UUID()

    var body: some View {
        let todo = Todo.extracted(item, source: source)
        if let existing = box.state.library?.todos.first(where: {
            $0.source == source && $0.title == todo.title.trimmingCharacters(in: .whitespacesAndNewlines)
        }) {
            Button("Open To-do", systemImage: "checkmark.circle") { nav.open(existing) }
                .buttonStyle(.borderless)
        } else {
            Button(todo.dueDate == nil ? "Add To-do" : "Add Reminder", systemImage: "plus.circle") {
                saving = true
                Task {
                    defer { saving = false }
                    do {
                        try await box.editOrganizer(.createTodo(todo), id: requestID)
                        requestID = UUID()
                    } catch { box.alert = error.localizedDescription }
                }
            }
            .buttonStyle(.borderless)
            .disabled(saving || box.state.library == nil || box.state.info.workOffline)
        }
    }
}
