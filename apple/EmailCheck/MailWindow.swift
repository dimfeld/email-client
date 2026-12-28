import SwiftUI
#if os(iOS)
    import UIKit
#endif

enum Organizer: String, CaseIterable, Identifiable {
    case todos = "To-dos"
    case notes = "Notes"
    case calendar = "Calendar"
    case contacts = "Contacts"
    var id: Self { self }
    var destination: Destination { .organizer(self) }
    var symbol: String {
        switch self {
        case .calendar: "calendar"
        case .contacts: "person.2"
        case .todos: "checklist"
        case .notes: "note.text"
        }
    }
}

enum Destination: Hashable {
    case mail(MailFolder)
    case organizer(Organizer)
}

enum Panel: Identifiable {
    case settings, drafts, changes
    case importance(TodoSource)
    #if os(iOS)
        case chat(ChatContext?)
        case shared
    #endif
    case compose(OutgoingMail)
    case snooze(ThreadSummary)

    var id: String {
        switch self {
        case .settings: "settings"
        case .drafts: "drafts"
        case .changes: "changes"
        case .importance(let source): "importance" + source.thread.storageKey + "/" + source.message
        #if os(iOS)
            case .chat: "chat"
            case .shared: "shared"
        #endif
        case .compose(let mail): mail.id.uuidString
        case .snooze(let row): "snooze" + row.id.storageKey
        }
    }
}

enum MailPane: Hashable {
    case search, list, detail
}

@MainActor @Observable
final class MailNavigation {
    var account: String? {
        didSet {
            guard account != oldValue else { return }
            selection.clear()
            #if os(macOS)
                // The open sidebar has its own account picker.
                if !showChatSidebar { chat.reset(account: account) }
            #else
                chat.reset(account: account)
            #endif
            selected = nil
            search = ""
            contactID = nil
            calendar.selected = nil
            schedule.selected = nil
            schedule.showingInvitations = false
        }
    }
    var destination: Destination? = .mail(.inbox) {
        didSet {
            guard destination != oldValue else { return }
            selection.clear()
            keepReaderFocus = false
            if folder == nil { schedulePresentation.sheet = false }
            if let folder, folder != lastFolder {
                selected = nil
                search = ""
                filter = .all
                lastFolder = folder
            }
        }
    }
    private var lastFolder: MailFolder = .inbox
    var folder: MailFolder? {
        if case .mail(let folder) = destination { return folder }
        return nil
    }
    var organizer: Organizer? {
        if case .organizer(let organizer) = destination { return organizer }
        return nil
    }
    var compactColumn = NavigationSplitViewColumn.content
    let notes = ItemBrowser<Note>()
    let todos = ItemBrowser<Todo>()
    let calendar = CalendarNavigation()
    let schedule = CalendarNavigation()
    var schedulePresentation = MailSchedulePresentation()
    let chat = EmailChat()
    #if os(macOS)
        var showChatSidebar = false
        var chatInitialContext: ChatContext?
    #endif
    var contactID: String?
    var contactSearch = ""

    func open(_ item: Note) {
        notes.open(item.id)
        destination = .organizer(.notes)
        compactColumn = .detail
    }

    func open(_ item: Todo) {
        todos.open(item.id)
        todos.showCompleted = item.completed
        destination = .organizer(.todos)
        compactColumn = .detail
    }

    func open(_ source: TodoSource) {
        selection.clear()
        schedulePresentation.sheet = false
        if account != nil { account = source.account }
        destination = .mail(.all)
        search = ""
        filter = .all
        selected = source.thread
        sourceMessage = source.message
        compactColumn = .detail
    }

    var sourceMessage: String?
    #if os(iOS)
        var inlineReplies: [ThreadID: OutgoingMail] = [:]
    #endif

    func reply(to message: Message, in thread: ThreadID, mode: ComposeMode) {
        let mail = OutgoingMail(account: thread.account, message: message, mode: mode)
        #if os(iOS)
            if selected == thread && (mode == .reply || mode == .replyAll) {
                if let existing = inlineReplies[thread], existing.source == message.id, existing.mode == mode {
                    return
                }
                inlineReplies[thread] = mail
                return
            }
        #endif
        panel = .compose(mail)
    }

    var selected: ThreadID? {
        didSet { if oldValue != selected { sourceMessage = nil } }
    }
    var order: [ThreadID] = []
    // The next conversation gets a new reader, which must take focus from the old one.
    var keepReaderFocus = false

    func neighbor(_ step: Int) -> ThreadID? {
        guard let selected, let index = order.firstIndex(of: selected), order.indices.contains(index + step)
        else { return nil }
        return order[index + step]
    }
    var panel: Panel?
    var undoableChange: ChangeGroup?
    var filter = QuickFilter.all
    var search = "" {
        didSet { if search != oldValue { selection.clear() } }
    }
    var selection = MailSelection()

    var listQuery: ListQuery {
        ListQuery(account: account, folder: folder ?? .inbox, search: search)
    }

    var visibleSelection: ThreadID? {
        guard let selected, order.contains(selected) else { return nil }
        return selected
    }

    var initialCursor: ThreadID? { visibleSelection ?? order.first }

    func performBulk(_ action: MailAction, in box: Mailbox) {
        guard folder != nil, selection.active else { return }
        let targets = selection.targets(action, query: listQuery, visible: order)
        guard !targets.isEmpty else { return }
        if targets.contains(where: { $0.thread == selected }) { selected = nil }
        selection.clear()
        Task {
            if let group = await box.undoableChanges(action, targets: targets) {
                undoableChange = group
                mailActionFeedback(action)
            }
        }
    }

    func composeAccount(in box: Mailbox) -> String? {
        let available = box.state.info.accounts
        return account ?? available.first(where: \.connected)?.email ?? available.first?.email
    }

    func compose(in box: Mailbox) {
        guard let sender = composeAccount(in: box) else { return }
        panel = .compose(OutgoingMail(account: sender))
    }

    func perform(_ action: MailAction, on row: ThreadSummary, in box: Mailbox, until: Date? = nil) {
        if action == .snooze && until == nil {
            panel = .snooze(row)
            return
        }
        if action == .delete || action == .archive {
            let wasSelected = selected == row.id
            let destination = wasSelected ? (neighbor(1) ?? neighbor(-1)) : nil
            if wasSelected { selected = destination }
            Task {
                if let item = await box.undoableChange(action, thread: row.id) {
                    undoableChange = ChangeGroup([item])
                    mailActionFeedback(action)
                } else if wasSelected && selected == destination {
                    selected = row.id
                }
            }
            return
        }
        Task {
            guard await box.change(action, thread: row.id, until: until) else { return }
            mailActionFeedback(action)
            if selected == row.id, search.isEmpty,
                let updated = box.state.rows[row.id],
                folder?.includes(updated, pinned: box.state.info.pinned) == false
            {
                selected = nil
            }
        }
    }

    private func mailActionFeedback(_ action: MailAction) {
        #if os(iOS)
            if action == .archive || action == .delete || action == .snooze {
                UINotificationFeedbackGenerator().notificationOccurred(.success)
            }
        #endif
    }
}

extension MailFolder {
    var destination: Destination { .mail(self) }

    func title(in info: CacheInfo) -> String {
        switch self {
        case .inbox: "Inbox"
        case .important: "All Important"
        case .useful: "Useful Now"
        case .pending: "Needs Classification"
        case .starred: "Starred"
        case .snoozed: "Snoozed"
        case .pinned: "Pinned"
        case .sent: "Sent"
        case .all: "All Mail"
        case .category(let id): info.categories.first { $0.id == id }?.name ?? "Category"
        }
    }

    var symbol: String {
        switch self {
        case .inbox: "tray"
        case .important: "exclamationmark.circle"
        case .useful: "sparkles"
        case .pending: "questionmark.folder"
        case .starred: "star"
        case .snoozed: "clock"
        case .pinned: "pin"
        case .sent: "paperplane"
        case .all: "tray.full"
        case .category: "tag"
        }
    }
}

struct MailWindow: View {
    @Environment(AppSession.self) private var session
    #if os(iOS)
        @Environment(\.scenePhase) private var scenePhase
    #endif
    @Environment(Mailbox.self) private var box
    #if os(iOS)
        @Environment(\.horizontalSizeClass) private var sizeClass
        @State private var narrowWindow = false
        @State private var readerVisible = false
        private var compact: Bool { sizeClass == .compact }
    #else
        static let minimumWidth: CGFloat = 840
        private let compact = false
    #endif
    @State private var navigation = MailNavigation()
    @State private var notificationIssue: String?
    @State private var columns = NavigationSplitViewVisibility.all
    @FocusState private var focusedPane: MailPane?

    private var mailColumns: some View {
        @Bindable var nav = navigation
        return NavigationSplitView(columnVisibility: $columns, preferredCompactColumn: $nav.compactColumn) {
            Sidebar()
                .navigationSplitViewColumnWidth(min: 198, ideal: 238, max: 320)
        } content: {
            if let kind = navigation.organizer {
                OrganizerList(kind: kind, compact: compact)
                    .navigationSplitViewColumnWidth(min: 285, ideal: 335, max: 480)
            } else {
                ScrollViewReader { reader in
                    let target = nav.selection.active ? nav.selection.cursor : nav.visibleSelection
                    ConversationList(focusedPane: $focusedPane)
                        #if os(iOS)
                            .onKeyPress(.rightArrow) {
                                guard focusedPane == .list, !navigation.selection.active,
                                    navigation.selected != nil else {
                                    return .ignored
                                }
                                focusedPane = .detail
                                return .handled
                            }
                        #endif
                        .onChange(of: navigation.selected) { _, id in
                            navigation.keepReaderFocus = id != nil && focusedPane == .detail
                        }
                        .task(id: target) {
                            // Let AppKit finish updating its rows before scrolling to a new selection.
                            guard let target else { return }
                            await Task.yield()
                            if !Task.isCancelled { reader.scrollTo(target) }
                        }
                }
                .navigationSplitViewColumnWidth(min: 300, ideal: 365, max: 500)
            }
        } detail: {
            detail
                #if os(macOS)
                    .frame(minWidth: 330)
                #endif
        }
        .navigationSplitViewStyle(.balanced)
        .task(id: ApplePush.shared.destination) {
            guard let destination = ApplePush.shared.destination else { return }
            defer {
                if ApplePush.shared.destination == destination { ApplePush.shared.destination = nil }
            }
            guard destination.serverId == box.state.info.serverId else { return }
            notificationIssue = nil
            do {
                try await box.openSource(destination.source)
                try Task.checkCancellation()
                navigation.open(destination.source)
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                notificationIssue = error.localizedDescription
            }
        }
        .task(id: session.route?.id) {
            guard let route = session.route else { return }
            defer { if session.route?.id == route.id { session.route = nil } }
            switch route.destination {
            case .important:
                navigation.panel = nil
                navigation.account = nil
                navigation.destination = .mail(.important)
                navigation.search = ""
                navigation.filter = .all
                navigation.compactColumn = .content
            case .compose(let draft):
                if box.state.info.accounts.isEmpty { await box.refresh() }
                guard let account = navigation.composeAccount(in: box) else {
                    box.alert = "Connect a mail account before composing."
                    return
                }
                navigation.panel = .compose(draft.mail(account: account))
            case .spotlight(let target):
                await target.open(in: navigation, box: box)
            }
        }
        #if os(iOS)
            .task(id: scenePhase) {
                if scenePhase == .active, navigation.panel == nil, session.route == nil,
                    let pending = try? SharedDrop.pending(), !pending.isEmpty
                {
                    navigation.panel = .shared
                }
            }
            .onGeometryChange(for: Bool.self) {
                $0.size.width < 1020
            } action: {
                narrowWindow = $0
            }
            .onChange(of: navigation.destination) {
                // On a portrait iPad the sidebar covers the list until it closes.
                if !compact && narrowWindow && navigation.destination != nil { columns = .doubleColumn }
            }
        #endif
        .onKeyPress(phases: .down) { press in
            // Forward Delete always has the Fn modifier.
            guard navigation.folder != nil, focusedPane != .search,
                press.modifiers.isDisjoint(with: [.command, .option, .control, .shift]),
                navigation.panel == nil, !navigation.schedulePresentation.sheet,
                box.alert == nil
            else { return .ignored }
            // The Mac Delete key sends character 127, which is not KeyEquivalent.delete.
            let deleting = press.key == .delete || press.key == "\u{7F}" || press.key == .deleteForward
            if press.characters == "x" {
                guard let id = navigation.selection.cursor ?? navigation.initialCursor,
                    let row = box.state.rows[id] else { return .ignored }
                navigation.selection.toggle(row)
                focusedPane = .list
                return .handled
            }
            if navigation.selection.active {
                if press.key == .escape { navigation.selection.clear() }
                else if deleting { navigation.performBulk(.delete, in: box) }
                else {
                    switch press.characters {
                    case "e": navigation.performBulk(.archive, in: box)
                    case "j": navigation.selection.move(1, in: navigation.order)
                    case "k": navigation.selection.move(-1, in: navigation.order)
                    default: return .ignored
                    }
                }
                return .handled
            }
            if deleting {
                return shortcutAction(.delete)
            }
            switch press.characters {
            case "c":
                guard !box.state.info.accounts.isEmpty else { return .ignored }
                navigation.compose(in: box)
            case "j": moveSelection(1)
            case "k": moveSelection(-1)
            case "r": return shortcutReply(.reply)
            case "a": return shortcutReply(.replyAll)
            case "f": return shortcutReply(.forward)
            case "e":
                guard let row = selectedRow, row.inbox else { return .ignored }
                return shortcutAction(.archive)
            case "s":
                guard let row = selectedRow else { return .ignored }
                return shortcutAction(row.starred ? .unstar : .star)
            case "u":
                guard let row = selectedRow else { return .ignored }
                return shortcutAction(row.unread ? .markRead : .markUnread)
            case "z":
                guard let row = selectedRow, row.inbox || row.wakeDate != nil else { return .ignored }
                return shortcutAction(row.wakeDate == nil ? .snooze : .unsnooze)
            default: return .ignored
            }
            return .handled
        }
    }

    private var readerRow: ThreadSummary? {
        guard navigation.organizer == nil, !navigation.selection.active,
            let id = navigation.selected else { return nil }
        return box.state.rows[id]
    }

    private var showsToastInReader: Bool {
        #if os(iOS)
            readerVisible && readerRow != nil
        #else
            false
        #endif
    }

    @ViewBuilder private var changeToast: some View {
        if let item = navigation.undoableChange {
            ChangeToast(item: item)
        }
    }

    @ViewBuilder private var detail: some View {
        if let kind = navigation.organizer {
            OrganizerDetail(kind: kind, compact: compact)
        } else if navigation.selection.active {
            ContentUnavailableView(
                "\(navigation.selection.count) Selected", systemImage: "checkmark.circle",
                description: Text("Choose an action in the conversation list."))
        } else if let row = readerRow {
            Reader(row: row, focusedPane: $focusedPane)
                .id(row.id)
                #if os(iOS)
                    .safeAreaInset(edge: .bottom, spacing: 0) {
                        if showsToastInReader { changeToast }
                    }
                    .onAppear { readerVisible = true }
                    .onDisappear { readerVisible = false }
                #endif
        } else if navigation.order.isEmpty {
            ContentUnavailableView("No Conversation Selected", systemImage: "envelope.open")
        } else {
            let count = navigation.order.count
            let description = count == 1 ? "1 conversation in this list" : "\(count) conversations in this list"
            ContentUnavailableView(
                "Select a Conversation", systemImage: "envelope.open", description: Text(description))
        }
    }

    var body: some View {
        @Bindable var nav = navigation
        let compact = compact
        HStack(spacing: 0) {
            mailColumns
            if nav.folder != nil && nav.schedulePresentation.sidebar {
                Divider()
                MailScheduleView(calendar: nav.schedule)
                    .frame(width: 288)
                    .background(.bar)
            }
        }
        .onGeometryChange(for: Bool.self) { proxy in
            MailSchedulePresentation.fits(width: proxy.size.width, compact: compact)
        } action: { wide in
            nav.schedulePresentation.resize(wide: wide)
        }
        #if os(macOS)
            // Size the mail columns first so AppKit can add the inspector's width to the window minimum.
            .frame(minWidth: Self.minimumWidth)
            .inspector(isPresented: $nav.showChatSidebar) {
                ChatPanel(initial: nav.chatInitialContext, chat: nav.chat)
                    .inspectorColumnWidth(min: 280, ideal: 340, max: 520)
                    .environment(navigation)
            }
            .focusedSceneValue(navigation)
            .focusedSceneValue(box)
        #endif
        .sheet(isPresented: $nav.schedulePresentation.sheet) {
            MailScheduleView(calendar: nav.schedule)
                .panelSize(width: 410, height: 570)
                .environment(navigation)
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if let notificationIssue {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Cannot Open Email from Notification").font(.headline)
                        Text(notificationIssue).font(.callout)
                    }
                    Spacer()
                    Button("Dismiss") { self.notificationIssue = nil }
                }
                .padding()
                .background(.regularMaterial)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                if !showsToastInReader {
                    changeToast
                }
                if let draft = box.state.drafts.first(where: { $0.status == .waiting || $0.status == .queued }
                ) {
                    SendBanner(draft: draft)
                }
            }
        }
        .task(id: navigation.undoableChange?.id) {
            guard let item = navigation.undoableChange else { return }
            do { try await Task.sleep(for: .seconds(max(0, item.deadline.timeIntervalSinceNow))) } catch { return }
            if navigation.undoableChange?.id == item.id { navigation.undoableChange = nil }
        }
        .onChange(of: box.state.info.accounts.map(\.email)) { _, emails in
            if let account = nav.account, !emails.contains(account) { nav.account = nil }
        }
        .onChange(of: box.state.info.categories.map(\.id)) { _, ids in
            if case .category(let id) = nav.folder, !ids.contains(id) { nav.destination = .mail(.inbox) }
        }
        .sheet(item: $nav.panel) { panel in
            Group {
                switch panel {
                case .settings: ServerSettings()
                case .changes: PendingChangesView()
                case .importance(let source):
                    NavigationStack {
                        ImportanceRulesView(account: source.account, source: source)
                            .toolbar {
                                ToolbarItem(placement: .confirmationAction) {
                                    Button("Done") { nav.panel = nil }.keyboardShortcut(.cancelAction)
                                }
                            }
                    }.panelSize()
                #if os(iOS)
                    case .chat(let context): ChatPanel(initial: context, chat: navigation.chat)
                    case .shared: SharedImports()
                #endif
                case .drafts: DraftsView()
                case .compose(let mail): ComposerView(mail: mail)
                case .snooze(let row): SnoozeView(row: row)
                }
            }
            .environment(navigation)
        }
        .alert(
            "Email Check",
            isPresented: Binding(get: { box.alert != nil }, set: { if !$0 { box.alert = nil } })
        ) {
            Button("OK") { box.alert = nil }
        } message: {
            Text(box.alert ?? "")
        }
        .environment(navigation)
    }

    private var selectedRow: ThreadSummary? {
        guard let id = navigation.visibleSelection else { return nil }
        return box.state.rows[id]
    }

    private func moveSelection(_ step: Int) {
        if let next = navigation.neighbor(step) {
            navigation.selected = next
        } else if navigation.visibleSelection == nil {
            navigation.selected = navigation.order.first
        }
    }

    private func shortcutAction(_ action: MailAction) -> KeyPress.Result {
        guard let row = selectedRow else { return .ignored }
        navigation.perform(action, on: row, in: box)
        return .handled
    }

    private func shortcutReply(_ mode: ComposeMode) -> KeyPress.Result {
        guard let id = navigation.visibleSelection else { return .ignored }
        Task {
            do {
                guard let thread = try await box.cache.thread(id), let message = thread.messages.last,
                    navigation.folder != nil, navigation.visibleSelection == id, navigation.panel == nil
                else { return }
                navigation.reply(to: message, in: id, mode: mode)
            } catch {
                box.alert = error.localizedDescription
            }
        }
        return .handled
    }
}

private struct ChangeToast: View {
    let item: ChangeGroup
    @Environment(Mailbox.self) private var box
    @Environment(MailNavigation.self) private var nav
    @State private var undoing = false

    var body: some View {
        HStack {
            let action = item.action == .delete ? "Moved to Trash" : "Archived"
            if item.count < item.requested {
                Text("\(action) · \(item.count) of \(item.requested) conversations")
            } else if item.count > 1 {
                Text("\(action) · \(item.count) conversations")
            } else {
                Text(action)
            }
            Spacer(minLength: 16)
            Button("Undo") {
                undoing = true
                Task {
                    if await box.undoChange(item), nav.undoableChange?.id == item.id {
                        nav.undoableChange = nil
                    }
                    undoing = false
                }
            }
            .disabled(undoing)
        }
        .padding(12)
        .frame(maxWidth: 400)
        .background {
            Button {
                if nav.undoableChange?.id == item.id { nav.undoableChange = nil }
            } label: {
                RoundedRectangle(cornerRadius: 10).fill(.regularMaterial)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss notification")
        }
        .shadow(radius: 4)
        .padding(12)
    }
}

private struct Sidebar: View {
    @Environment(MailNavigation.self) private var nav
    @Environment(Mailbox.self) private var box
    @State private var showCategories = true

    var body: some View {
        @Bindable var nav = nav
        List(selection: $nav.destination) {
            if box.state.info.accounts.count > 1 {
                Section {
                    AccountMenu()
                }
            }
            Section {
                folder(.inbox)
                // A ForEach ID replaces the selection value of its row, so it must be a Destination.
                ForEach(Organizer.allCases, id: \.destination) { section in
                    NavigationLink(value: Destination.organizer(section)) {
                        Label(section.rawValue, systemImage: section.symbol)
                    }
                    .accessibilityIdentifier("organizer." + section.rawValue)
                    .badge(
                        section == .todos ? box.state.library?.todos.filter { !$0.completed }.count ?? 0 : 0)
                }
            }
            Section("Mailboxes") {
                folder(.important)
                folder(.useful)
                folder(.starred)
                folder(.pinned)
                folder(.snoozed)
                folder(.sent)
                Button {
                    nav.panel = .drafts
                } label: {
                    Label("Drafts", systemImage: "doc.badge.clock")
                }.buttonStyle(.plain).badge(box.state.drafts.count)
                folder(.all)
            }
            Section("Categories", isExpanded: $showCategories) {
                ForEach(box.state.info.categories.map { MailFolder.category($0.id) }, id: \.destination) {
                    folder($0)
                }
                folder(.pending)
            }
        }
        .listStyle(.sidebar)
        .navigationTitle("Email Check")
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                Divider()
                HStack {
                    Button {
                        nav.panel = .settings
                    } label: {
                        Label("Settings", systemImage: "gearshape")
                    }
                    #if os(iOS)
                        .keyboardShortcut(",", modifiers: .command)
                    #endif
                    .help("Settings (⌘,)")
                    Spacer()
                    if box.pendingCount > 0 {
                        Button {
                            nav.panel = box.state.pending.isEmpty ? .drafts : .changes
                        } label: {
                            Label("\(box.pendingCount)", systemImage: "arrow.triangle.2.circlepath")
                        }
                        .help(box.state.pending.isEmpty ? "Drafts & Outbox" : "Pending Changes")
                    }
                }
                .buttonStyle(.plain)
                .padding()
            }.background(.bar)
        }
    }

    private func folder(_ type: MailFolder) -> some View {
        let count = box.state.rows.values.lazy.filter { row in
            (nav.account == nil || nav.account == row.id.account) && row.unread
                && type.includes(row, pinned: box.state.info.pinned)
        }.count
        return NavigationLink(value: Destination.mail(type)) {
            Label(type.title(in: box.state.info), systemImage: type.symbol)
        }.badge(count).tag(type.destination)
    }
}

// The list is offscreen after a reply on a phone. Keep Undo visible on the reader, too.
private struct SendBanner: View {
    let draft: LocalDraft
    @Environment(Mailbox.self) private var box
    @Environment(MailNavigation.self) private var nav
    @State private var undoing = false

    var body: some View {
        HStack(spacing: 12) {
            Button {
                nav.panel = .drafts
            } label: {
                Label(draft.status.title, systemImage: "paperplane")
                    .lineLimit(1)
            }
            .buttonStyle(.plain)
            if draft.status == .queued, let time = draft.sendAt {
                let end = Date(milliseconds: time)
                TimelineView(.periodic(from: Date(), by: 1)) { context in
                    if context.date < end {
                        Text("\(Int(ceil(end.timeIntervalSince(context.date))))s")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("Time left to undo")
                    }
                }.fixedSize()
            }
            Spacer(minLength: 0)
            Button("Undo Send") {
                undoing = true
                Task {
                    await box.undoSend(draft)
                    undoing = false
                }
            }
            .disabled(undoing || (draft.status == .queued && box.state.info.workOffline))
            .fontWeight(.semibold)
            .buttonStyle(.bordered)
        }
        .font(.callout)
        .padding(.horizontal)
        .padding(.vertical, 8)
        .frame(maxWidth: 630)
        .frame(maxWidth: .infinity)
        .background(.bar)
    }
}

struct SyncBar: View {
    @Environment(Mailbox.self) private var box
    @Environment(MailNavigation.self) private var nav

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 8) {
                if box.busy { ProgressView().controlSize(.small) }
                Button {
                    nav.panel = .settings
                } label: {
                    Group {
                        if let progress = box.progress {
                            Text(progress)
                        } else if box.offline {
                            Label("Offline", systemImage: "wifi.slash").foregroundStyle(.orange)
                        } else if box.syncWarning != nil {
                            Label("Sync paused", systemImage: "exclamationmark.triangle").foregroundStyle(
                                .orange)
                        } else if let last = box.state.info.lastSync {
                            ViewThatFits(in: .horizontal) {
                                Label("Synced \(last, style: .time)", systemImage: "checkmark.icloud")
                                Label {
                                    Text(last, style: .time)
                                } icon: {
                                    Image(systemName: "checkmark.icloud")
                                }
                                Image(systemName: "checkmark.icloud")
                            }
                            .accessibilityLabel("Synced \(last, style: .time)")
                        } else {
                            Text("No saved mail")
                        }
                    }.mailTapTarget()
                }
                .accessibilityHint("Opens settings and sync details")
                .help("Settings and Sync Details")
                .lineLimit(1)
                .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                if nav.folder != nil {
                    #if os(macOS)
                        ViewThatFits(in: .horizontal) {
                            MailScheduleButton().labelStyle(.titleAndIcon)
                            MailScheduleButton().labelStyle(.iconOnly)
                        }
                    #else
                        MailScheduleButton().labelStyle(.iconOnly)
                    #endif
                }
                if !box.state.pending.isEmpty {
                    Button {
                        nav.panel = .changes
                    } label: {
                        let needsReview = box.state.pending.contains { $0.error != nil }
                        let symbol = needsReview ? "exclamationmark.triangle" : "clock"
                        ViewThatFits(in: .horizontal) {
                            Label("\(box.state.pending.count) pending", systemImage: symbol)
                            Label("\(box.state.pending.count)", systemImage: symbol)
                        }
                        .accessibilityLabel("\(box.state.pending.count) pending")
                        .foregroundStyle(needsReview ? Color.orange : Color.accentColor)
                        .mailTapTarget()
                    }
                    .help("Pending Changes")
                } else if !box.state.drafts.isEmpty {
                    Button {
                        nav.panel = .drafts
                    } label: {
                        Label("\(box.state.drafts.count)", systemImage: "doc.badge.clock")
                            .accessibilityLabel("Drafts and Outbox")
                            .accessibilityValue("\(box.state.drafts.count)")
                            .mailTapTarget()
                    }
                    .help("Drafts and Outbox")
                }
                #if os(iOS)
                    if nav.organizer == nil || nav.organizer == .contacts {
                        Button {
                            nav.compose(in: box)
                        } label: {
                            Image(systemName: "square.and.pencil")
                                .font(.title3.weight(.medium)).foregroundStyle(Color.accentColor)
                                .mailTapTarget()
                        }
                        .accessibilityLabel("Compose")
                        .accessibilityIdentifier("compose")
                        .keyboardShortcut("n", modifiers: .command)
                        .disabled(box.state.info.accounts.isEmpty)
                    }
                #endif
            }
            .padding(.horizontal)
            #if os(macOS)
                .padding(.vertical, 11)
            #endif
        }
        .font(.callout)
        .buttonStyle(.plain)
        .background(.bar)
    }
}
