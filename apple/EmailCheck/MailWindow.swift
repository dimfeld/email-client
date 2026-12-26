import SwiftUI

enum Organizer: String, CaseIterable, Identifiable {
    case calendar = "Calendar"
    case contacts = "Contacts"
    case todos = "To-dos"
    case notes = "Notes"
    var id: Self { self }
    var symbol: String {
        switch self {
        case .calendar: "calendar"
        case .contacts: "person.2"
        case .todos: "checklist"
        case .notes: "note.text"
        }
    }
}

enum Panel: Identifiable {
    case settings, drafts, changes
    case compose(OutgoingMail)
    case snooze(ThreadSummary)
    case organizer(Organizer)

    var id: String {
        switch self {
        case .settings: "settings"
        case .drafts: "drafts"
        case .changes: "changes"
        case .compose(let mail): mail.id.uuidString
        case .snooze(let row): "snooze" + row.id.storageKey
        case .organizer(let type): type.rawValue
        }
    }
}

enum MailPane: Hashable {
    case list, detail
}

@MainActor @Observable
final class MailNavigation {
    var account: String?
    var folder: MailFolder? = .inbox
    var selected: ThreadID?
    var order: [ThreadID] = []
    // The next conversation gets a new reader, which must take focus from the old one.
    var keepReaderFocus = false

    func neighbor(_ step: Int) -> ThreadID? {
        guard let selected, let index = order.firstIndex(of: selected), order.indices.contains(index + step)
        else { return nil }
        return order[index + step]
    }
    var panel: Panel?
    var undoableChange: PendingChange?
    var search = ""

    func compose(in box: Mailbox) {
        let available = box.state.info.accounts
        let sender = account ?? available.first(where: \.connected)?.email ?? available.first?.email
        guard let sender else { return }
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
                    undoableChange = item
                } else if wasSelected && selected == destination {
                    selected = row.id
                }
            }
            return
        }
        Task {
            await box.change(action, thread: row.id, until: until)
            if selected == row.id, search.isEmpty,
                let updated = box.state.rows[row.id],
                folder?.includes(updated, pinned: box.state.info.pinned) == false
            {
                selected = nil
            }
        }
    }
}

extension MailFolder {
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
    @Environment(Mailbox.self) private var box
    @State private var navigation = MailNavigation()
    @State private var compactColumn = NavigationSplitViewColumn.content
    @State private var columns = NavigationSplitViewVisibility.all
    @FocusState private var focusedPane: MailPane?

    var body: some View {
        @Bindable var nav = navigation
        NavigationSplitView(columnVisibility: $columns, preferredCompactColumn: $compactColumn) {
            Sidebar()
                .navigationSplitViewColumnWidth(min: 198, ideal: 238, max: 320)
        } content: {
            ScrollViewReader { reader in
                ConversationList()
                    .focused($focusedPane, equals: .list)
                    #if os(iOS)
                        .onKeyPress(.rightArrow) {
                            guard navigation.selected != nil else { return .ignored }
                            focusedPane = .detail
                            return .handled
                        }
                    #endif
                    .onChange(of: navigation.selected) { _, id in
                        navigation.keepReaderFocus = id != nil && focusedPane == .detail
                        if let id { reader.scrollTo(id) }
                    }
            }
            .navigationSplitViewColumnWidth(min: 300, ideal: 365, max: 500)
        } detail: {
            if let id = navigation.selected, let row = box.state.rows[id] {
                Reader(row: row, focusedPane: $focusedPane).id(id)
            } else {
                ContentUnavailableView(
                    "Select a Conversation", systemImage: "envelope.open",
                    description: Text("\(box.state.rows.count) conversations saved on this device"))
            }
        }
        .navigationSplitViewStyle(.balanced)
        .onKeyPress(phases: .down) { press in
            guard press.modifiers.isEmpty, navigation.panel == nil,
                box.alert == nil
            else { return .ignored }
            if press.key == .delete || press.key == .deleteForward {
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
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                if let item = navigation.undoableChange {
                    ChangeToast(item: item)
                }
                if let draft = box.state.drafts.first(where: { $0.status == .waiting || $0.status == .queued }) {
                    SendBanner(draft: draft)
                }
            }
        }
        .task(id: navigation.undoableChange?.id) {
            guard let item = navigation.undoableChange, let deadline = item.notBefore else { return }
            do { try await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow))) } catch { return }
            if navigation.undoableChange?.id == item.id { navigation.undoableChange = nil }
        }
        .onChange(of: navigation.account) {
            navigation.selected = nil
            navigation.search = ""
        }
        .onChange(of: navigation.folder) { _, folder in
            if folder != nil {
                navigation.selected = nil
                navigation.search = ""
            }
        }
        .onChange(of: box.state.info.accounts.map(\.email)) { _, emails in
            if let account = nav.account, !emails.contains(account) { nav.account = nil }
        }
        .onChange(of: box.state.info.categories.map(\.id)) { _, ids in
            if case .category(let id) = nav.folder, !ids.contains(id) { nav.folder = .inbox }
        }
        .sheet(item: $nav.panel) { panel in
            Group {
                switch panel {
                case .settings: ServerSettings()
                case .changes: PendingChangesView()
                case .drafts: DraftsView()
                case .compose(let mail): ComposerView(mail: mail)
                case .snooze(let row): SnoozeView(row: row)
                case .organizer(let kind): OrganizerView(kind: kind, account: nav.account)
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
        guard let id = navigation.selected else { return nil }
        return box.state.rows[id]
    }

    private func moveSelection(_ step: Int) {
        if let next = navigation.neighbor(step) {
            navigation.selected = next
        } else if navigation.selected == nil {
            navigation.selected = navigation.order.first
        }
    }

    private func shortcutAction(_ action: MailAction) -> KeyPress.Result {
        guard let row = selectedRow else { return .ignored }
        navigation.perform(action, on: row, in: box)
        return .handled
    }

    private func shortcutReply(_ mode: ComposeMode) -> KeyPress.Result {
        guard let id = navigation.selected else { return .ignored }
        Task {
            do {
                guard let thread = try await box.cache.thread(id), let message = thread.messages.last,
                    navigation.selected == id, navigation.panel == nil
                else { return }
                navigation.panel = .compose(OutgoingMail(account: id.account, message: message, mode: mode))
            } catch {
                box.alert = error.localizedDescription
            }
        }
        return .handled
    }
}

private struct ChangeToast: View {
    let item: PendingChange
    @Environment(Mailbox.self) private var box
    @Environment(MailNavigation.self) private var nav
    @State private var undoing = false

    var body: some View {
        HStack {
            Text(item.change.action == .delete ? "Moved to Trash" : "Archived")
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
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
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
        List(selection: $nav.folder) {
            if box.state.info.accounts.count > 1 {
                Section {
                    AccountMenu()
                }
            }
            Section("Mailboxes") {
                folder(.inbox)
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
                ForEach(box.state.info.categories) { category in
                    folder(.category(category.id))
                }
                folder(.pending)
            }
            Section("Organizer") {
                ForEach(Organizer.allCases) { section in
                    Button {
                        nav.panel = .organizer(section)
                    } label: {
                        Label(section.rawValue, systemImage: section.symbol)
                    }.buttonStyle(.plain)
                }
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
                    }.keyboardShortcut(",", modifiers: .command)
                    Spacer()
                    if box.pendingCount > 0 {
                        Button {
                            nav.panel = box.state.pending.isEmpty ? .drafts : .changes
                        } label: {
                            Label("\(box.pendingCount)", systemImage: "arrow.triangle.2.circlepath")
                        }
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
        return NavigationLink(value: type) {
            Label(type.title(in: box.state.info), systemImage: type.symbol)
        }.badge(count)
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
                .lineLimit(1)
                .foregroundStyle(.secondary)
                Spacer()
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
                } else if !box.state.drafts.isEmpty {
                    Button {
                        nav.panel = .drafts
                    } label: {
                        Label("\(box.state.drafts.count)", systemImage: "doc.badge.clock")
                            .accessibilityLabel("Drafts and Outbox")
                            .accessibilityValue("\(box.state.drafts.count)")
                            .mailTapTarget()
                    }
                }
                #if os(iOS)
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
