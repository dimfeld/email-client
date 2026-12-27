import SwiftUI

struct ConversationList: View {
    let focusedPane: FocusState<MailPane?>.Binding
    @Environment(MailNavigation.self) private var nav
    @Environment(Mailbox.self) private var box
    @State private var matches: [ThreadID]?
    @State private var organizerMatches = OrganizerMatches()
    @State private var showOrganizer = true
    @State private var remote: [ThreadID] = []
    @State private var offset = 0
    @State private var hasMore = true
    @State private var issue: String?

    private var folder: MailFolder { nav.folder ?? .inbox }
    private var query: ListQuery { nav.listQuery }
    private var filtering: Bool { !query.search.isEmpty }
    private var searching: Bool { filtering && matches == nil && remote.isEmpty }

    private var moreMail: Bool {
        hasMore && (filtering || folder != .pinned) && !box.state.info.workOffline
            && box.state.info.accounts.contains {
                (nav.account == nil || $0.email == nav.account) && $0.hasOlder != false
            }
    }

    private var results: [ThreadSummary] {
        if !filtering { return box.state.list(account: nav.account, folder: folder) }
        var seen = Set<ThreadID>()
        return (remote + (matches ?? [])).filter {
            (nav.account == nil || $0.account == nav.account) && seen.insert($0).inserted
        }.compactMap { box.state.rows[$0] }
    }

    var body: some View {
        @Bindable var nav = nav
        let filter = nav.filter
        let rows = results.filter {
            filtering || filter.includes($0) || (filter == .unread && $0.id == nav.selected)
        }
        MailSearch(focusedPane: focusedPane) { showingSuggestions in
            List(selection: listSelection(rows)) {
                if !filtering {
                    #if os(iOS)
                        FilterBar(filter: $nav.filter, folder: folder)
                            .listRowSeparator(.hidden)
                            .listRowInsets(EdgeInsets(top: 8, leading: 14, bottom: 8, trailing: 14))
                    #endif
                } else {
                    if let library = box.state.library, organizerMatches != OrganizerMatches() {
                        organizerSection(library)
                    }
                    Section {
                        if moreMail {
                            Button(
                                offset == 0 ? "Search All Mail on Server" : "Get More Results",
                                systemImage: "magnifyingglass"
                            ) { fetchMore() }
                            .disabled(box.busy)
                        }
                        if searching {
                            ProgressView("Searching saved mail").controlSize(.small)
                        } else {
                            Text(offset == 0 ? "Saved mail" : "Server and saved results")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                if let issue { Text(issue).foregroundStyle(.secondary) }
                if rows.isEmpty && issue == nil && !searching && !showingSuggestions
                    && organizerMatches == OrganizerMatches()
                {
                    placeholder
                }
                ForEach(rows) { row in
                    conversation(row)
                    #if os(macOS)
                        .listRowInsets(EdgeInsets(top: 8, leading: 6, bottom: 8, trailing: 6))
                    #else
                        .listRowInsets(EdgeInsets(top: 10, leading: 14, bottom: 10, trailing: 12))
                    #endif
                    .accessibilityIdentifier("thread." + row.id.key)
                    .contextMenu {
                        if !nav.selection.active { ConversationActions(row: row) }
                    }
                    .swipeActions(edge: .leading) {
                        if !nav.selection.active {
                            ChangeButton(action: row.unread ? .markRead : .markUnread, row: row).tint(
                                .accentColor)
                            ChangeButton(action: row.starred ? .unstar : .star, row: row).tint(.orange)
                        }
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        if !nav.selection.active {
                            ChangeButton(action: .delete, row: row).tint(.red)
                            if row.inbox {
                                ChangeButton(action: .archive, row: row).tint(.blue)
                            }
                            if row.wakeDate != nil || row.inbox {
                                ChangeButton(action: row.wakeDate == nil ? .snooze : .unsnooze, row: row)
                                    .tint(.indigo)
                            }
                        }
                    }
                }
                if !filtering && moreMail && box.state.info.lastSync != nil {
                    Button("Load Older Mail", systemImage: "arrow.down.circle") { fetchMore() }
                        .disabled(box.busy)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .buttonStyle(.borderless)
                }
            }
            #if os(macOS)
                // Start at the top of each filter. Reusing the table here also causes nested row updates.
                .id(filter)
            #endif
            .listStyle(.plain)
            .focused(focusedPane, equals: .list)
            #if os(macOS)
                .safeAreaInset(edge: .top, spacing: 0) {
                    if !filtering {
                        FilterBar(filter: $nav.filter, folder: folder)
                            .padding(.horizontal, 12).padding(.vertical, 8)
                            .frame(maxWidth: .infinity)
                            .background(.bar)
                    }
                }
                .onDeleteCommand {
                    guard focusedPane.wrappedValue != .search, nav.panel == nil, box.alert == nil else { return }
                    if nav.selection.active {
                        nav.performBulk(.delete, in: box)
                    } else if let id = nav.visibleSelection, let row = box.state.rows[id] {
                        nav.perform(.delete, on: row, in: box)
                    }
                }
                .onExitCommand { nav.selection.clear() }
            #endif
            .onChange(of: searching ? nil : rows.map(\.id), initial: true) { _, ids in
                // A pending search has no keyboard targets. Keep the reader until the results arrive.
                nav.order = ids ?? []
                nav.selection.prune(to: nav.order)
                if ids != nil, nav.selected != nil, nav.visibleSelection == nil {
                    nav.selected = nil
                }
            }
            .onChange(of: filter) {
                nav.selection.clear()
                if let id = nav.selected, let row = box.state.rows[id], !filter.includes(row) {
                    nav.selected = nil
                }
            }
        }
        .navigationTitle(filtering ? "Search Results" : folder.title(in: box.state.info))
        #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
        #endif
        .refreshable { await box.refresh() }
        #if os(iOS)
            .sensoryFeedback(.selection, trigger: nav.selection.ids)
        #endif
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if nav.selection.active {
                SelectionBar(rows: rows)
            } else {
                SyncBar()
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                #if os(iOS)
                    if box.state.info.accounts.count > 1 {
                        AccountMenu().labelStyle(.iconOnly)
                    }
                #endif
                if nav.selection.active {
                    Button("Done") { nav.selection.clear() }
                } else {
                    ChatButton()
                    Button("Refresh", systemImage: "arrow.clockwise") { Task { await box.refresh() } }
                        .keyboardShortcut("r", modifiers: .command)
                        .help("Refresh (⌘R)")
                        .disabled(box.busy || box.state.info.workOffline)
                    #if os(macOS)
                        Button("Compose", systemImage: "square.and.pencil") { nav.compose(in: box) }
                            .help("Compose (⌘N)")
                            .disabled(box.state.info.accounts.isEmpty)
                            .accessibilityIdentifier("compose")
                    #endif
                }
            }
        }
        .onChange(of: query) {
            hasMore = true
            offset = 0
            issue = nil
            matches = nil
            organizerMatches = OrganizerMatches()
            remote = []
        }
        .task(id: SearchTask(query: query, revision: box.state.revision)) {
            guard filtering else { return }
            do {
                try await Task.sleep(for: .milliseconds(180))
                let results = try await box.cache.search(query.search, account: query.account)
                let organizer = try await box.cache.searchOrganizer(query.search)
                try Task.checkCancellation()
                matches = results.map(\.id)
                organizerMatches = organizer
                issue = nil
            } catch {
                guard !Task.isCancelled else { return }
                matches = []
                organizerMatches = OrganizerMatches()
                issue = error.localizedDescription
            }
        }
    }

    #if os(macOS)
        private func listSelection(_ rows: [ThreadSummary]) -> Binding<Set<ThreadID>> {
            Binding {
                if nav.selection.active { return nav.selection.ids }
                return nav.selected.map { [$0] } ?? []
            } set: { ids in
                if nav.selection.active || ids.count > 1 {
                    nav.selection.select(ids, from: rows, startingAt: nav.initialCursor)
                } else {
                    nav.selected = ids.first
                }
            }
        }
    #else
        private func listSelection(_ rows: [ThreadSummary]) -> Binding<ThreadID?>? {
            @Bindable var nav = nav
            return nav.selection.active ? nil : $nav.selected
        }
    #endif

    @ViewBuilder private func conversation(_ row: ThreadSummary) -> some View {
        let content = ConversationRow(row: row, showRecipient: folder == .sent && !filtering)
        let selected = nav.selection.contains(row.id)
        let check = Image(systemName: selected ? "checkmark.circle.fill" : "circle")
            .font(.title3).foregroundStyle(selected ? Color.accentColor : .secondary)
            .frame(minWidth: 35, minHeight: 35)
            .contentShape(Rectangle())
        let isCursor = nav.selection.active && nav.selection.cursor == row.id
        #if os(macOS)
            HStack(alignment: .top, spacing: 11) {
                if nav.selection.active {
                    Button {
                        nav.selection.toggle(row)
                    } label: {
                        check
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(selected ? "Deselect \(row.subject)" : "Select \(row.subject)")
                } else {
                    avatarButton(for: content)
                }
                content
            }
            .tag(row.id)
            .overlay(alignment: .leading) {
                if isCursor { Capsule().fill(.tint).frame(width: 3).offset(x: -8) }
            }
        #else
            if nav.selection.active {
                Button {
                    nav.selection.toggle(row)
                } label: {
                    HStack(alignment: .top, spacing: 11) {
                        check.accessibilityHidden(true)
                        content
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .overlay(alignment: .leading) {
                    if isCursor { Capsule().fill(.tint).frame(width: 3).offset(x: -8) }
                }
            } else {
                HStack(alignment: .top, spacing: 11) {
                    avatarButton(for: content)
                    NavigationLink(value: row.id) { content }
                }
            }
        #endif
    }

    private func avatarButton(for content: ConversationRow) -> some View {
        Button {
            nav.selection.toggle(content.row)
            focusedPane.wrappedValue = .list
        } label: {
            SenderAvatar(name: content.name, unread: content.row.unread,
                source: AvatarSource(account: content.row.id.account, header: content.address))
                .padding(.top, 2)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("Select \(content.row.subject)")
        .help("Select Conversation")
    }

    private func organizerSection(_ library: Library) -> some View {
        let notes = Dictionary(uniqueKeysWithValues: library.notes.map { ($0.id, $0) })
        let todos = Dictionary(uniqueKeysWithValues: library.todos.map { ($0.id, $0) })
        let count = organizerMatches.notes.count + organizerMatches.todos.count
        return Section {
            Button {
                showOrganizer.toggle()
            } label: {
                Label(
                    "Notes and To-dos (\(count))",
                    systemImage: showOrganizer ? "chevron.down" : "chevron.right"
                )
                .font(.headline)
            }.buttonStyle(.plain)
            if showOrganizer {
                ForEach(organizerMatches.todos, id: \.self) { id in
                    if let todo = todos[id] {
                        Button {
                            nav.open(todo)
                        } label: {
                            Label {
                                TodoRow(
                                    todo: todo, at: .now, categories: library.categories, showCategory: true)
                            } icon: {
                                Image(systemName: "checklist")
                            }
                        }.buttonStyle(.plain)
                    }
                }
                ForEach(organizerMatches.notes, id: \.self) { id in
                    if let note = notes[id] {
                        Button {
                            nav.open(note)
                        } label: {
                            Label {
                                NoteRow(note: note, categories: library.categories)
                            } icon: {
                                Image(systemName: "note.text")
                            }
                        }.buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private struct SearchTask: Equatable {
        let query: ListQuery
        let revision: Int
    }

    @ViewBuilder private var placeholder: some View {
        if filtering {
            ContentUnavailableView {
                Label("No Matches", systemImage: "magnifyingglass")
            } description: {
                Text("Try a word, an address or a phrase in quotes.")
            } actions: {
                Button("Clear Search") { nav.search = "" }
            }
        } else if nav.filter != .all {
            ContentUnavailableView {
                Label("No Matches", systemImage: "line.3.horizontal.decrease.circle")
            } description: {
                Text("This filter applies to mail saved on this device.")
            } actions: {
                Button("Show All") { nav.filter = .all }
            }
        } else if box.state.info.lastSync == nil && box.syncing {
            ProgressView("Saving mail for offline use").frame(maxWidth: .infinity).padding()
        } else if box.state.info.accounts.isEmpty && box.state.info.lastSync != nil {
            ContentUnavailableView(
                "No Accounts", systemImage: "person.crop.circle.badge.plus",
                description: Text("Connect a Google account in the web app."))
        } else if folder == .pinned {
            ContentUnavailableView(
                "No Pinned Conversations", systemImage: "pin",
                description: Text(
                    "Choose Pin for Offline Use in a conversation menu to keep older mail on this device."))
        } else if box.offline {
            ContentUnavailableView(
                "No Saved Mail", systemImage: "wifi.slash",
                description: Text("Connect to your server to refresh this mailbox."))
        } else {
            ContentUnavailableView(
                "No Conversations", systemImage: folder.symbol,
                description: Text("There is no saved mail in this view."))
        }
    }

    private func fetchMore() {
        let original = query
        let previous = Set(results.map(\.id))
        issue = nil
        Task {
            do {
                // A local view can include older, starred or manually saved threads.
                // Advance by server offsets until we find a new result.
                while query == original && hasMore {
                    var pageQuery = original
                    pageQuery.offset = offset
                    let page = try await box.loadPage(pageQuery)
                    guard query == original else { return }
                    offset += page.threads.count
                    hasMore = page.hasMore && !page.threads.isEmpty
                    let ids = page.threads.map(\.id)
                    if filtering {
                        remote.append(contentsOf: ids)
                        return
                    }
                    if ids.contains(where: { !previous.contains($0) }) { return }
                }
            } catch {
                if query == original { issue = error.localizedDescription }
            }
        }
    }
}

private struct SelectionBar: View {
    let rows: [ThreadSummary]
    @Environment(MailNavigation.self) private var nav
    @Environment(Mailbox.self) private var box

    var body: some View {
        let all = nav.selection.count == rows.count
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 8) {
                Button(all ? "Deselect All" : "Select All") {
                    nav.selection.select(all ? [] : Set(rows.map(\.id)), from: rows)
                }
                .fixedSize()
                .disabled(rows.isEmpty)
                ViewThatFits(in: .horizontal) {
                    Text("\(nav.selection.count) selected")
                    Text("\(nav.selection.count)")
                }
                .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                .accessibilityLabel("\(nav.selection.count) selected")
                Spacer(minLength: 0)
                if nav.listQuery.view == "inbox" { action(.archive) }
                action(.delete)
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
        }
        .background(.bar)
    }

    private func action(_ action: MailAction) -> some View {
        Button(role: action == .delete ? .destructive : nil) {
            nav.performBulk(action, in: box)
        } label: {
            Label(action.title, systemImage: action.symbol).labelStyle(.iconOnly).mailTapTarget()
        }
        .disabled(nav.selection.count == 0)
        .help(action.title)
    }
}

private struct ConversationRow: View {
    @Environment(Mailbox.self) private var box
    @Environment(MailNavigation.self) private var nav
    @Environment(\.backgroundProminence) private var prominence
    @Environment(\.dynamicTypeSize) private var typeSize
    let row: ThreadSummary
    let showRecipient: Bool

    #if os(macOS)
        private let subjectFont = Font.body
        private let previewFont = Font.callout
    #else
        private let subjectFont = Font.subheadline
        private let previewFont = Font.subheadline
    #endif

    var address: String { showRecipient ? row.to : row.from }
    var name: String { showRecipient && address.isEmpty ? "Unknown recipient" : Message.name(address) }

    var body: some View {
        let large = typeSize.isAccessibilitySize
        let details =
            large
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(spacing: 6))
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(showRecipient ? "To \(name)" : name)
                    .font(.headline).fontWeight(row.unread ? .bold : .medium)
                    .lineLimit(large ? 2 : 1)
                    .help(address)
                if row.messageCount > 1 {
                    Text("\(row.messageCount)").font(.caption).foregroundStyle(.secondary)
                        .fixedSize()
                        .accessibilityLabel("\(row.messageCount) messages")
                }
                Spacer(minLength: 2)
                if !large { indicators }
            }
            if large { indicators }
            Text(row.subject).font(subjectFont).fontWeight(row.unread ? .semibold : .regular)
                .lineLimit(large ? 3 : 1)
                .help(row.subject)
            if !row.snippet.isEmpty {
                Text(row.snippet).font(previewFont).foregroundStyle(.secondary).lineLimit(1)
            }
            details {
                if let wake = row.wakeDate {
                    Label(wake.formatted(date: .abbreviated, time: .shortened), systemImage: "clock")
                        .foregroundStyle(.orange)
                } else if let category = box.state.info.categories.first(where: { $0.id == row.category }) {
                    HStack(spacing: 4) {
                        if row.important {
                            Image(systemName: "exclamationmark.circle.fill").accessibilityLabel("Important")
                        }
                        Text(category.name)
                    }
                    .foregroundStyle(row.important ? importantColor : Color.secondary)
                }
                if !large { Spacer(minLength: 0) }
                if nav.account == nil, box.state.info.accounts.count > 1,
                    let account = box.state.info.accounts.first(where: { $0.email == row.id.account })
                {
                    Text(account.label(in: box.state.info.accounts))
                        .truncationMode(.middle)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 4))
                        .help(account.email)
                }
            }
            .padding(.top, 2)
            .font(.caption.weight(.medium))
            .lineLimit(large ? 2 : 1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityValue(row.unread ? "Unread" : "Read")
    }

    private var importantColor: Color {
        prominence == .increased ? .primary : .accentColor
    }

    private var indicators: some View {
        HStack(spacing: 5) {
            if box.state.info.pinned.contains(row.id) {
                Image(systemName: "pin.fill").accessibilityLabel("Pinned for offline use")
            }
            if row.hasAttachments {
                Image(systemName: "paperclip").accessibilityLabel("Attachment")
            }
            if row.starred {
                Image(systemName: "star.fill").foregroundStyle(.orange).accessibilityLabel("Starred")
            }
            Text(timestamp).fixedSize().help(row.date.formatted(date: .complete, time: .shortened))
        }
        .font(.caption).foregroundStyle(.secondary)
    }

    private var timestamp: String {
        if Calendar.current.isDateInToday(row.date) {
            return row.date.formatted(date: .omitted, time: .shortened)
        }
        if Calendar.current.isDateInYesterday(row.date) { return "Yesterday" }
        if !Calendar.current.isDate(row.date, equalTo: .now, toGranularity: .year) {
            return row.date.formatted(date: .numeric, time: .omitted)
        }
        return row.date.formatted(.dateTime.month(.abbreviated).day())
    }
}

extension MailAction {
    var symbol: String {
        switch self {
        case .archive: "archivebox"
        case .unarchive: "tray.and.arrow.down"
        case .snooze: "clock"
        case .unsnooze: "clock.arrow.circlepath"
        case .markRead: "envelope.open"
        case .markUnread: "envelope.badge"
        case .star: "star"
        case .unstar: "star.slash"
        case .delete: "trash"
        }
    }
}

struct ChangeButton: View {
    let action: MailAction
    let row: ThreadSummary
    @Environment(Mailbox.self) private var box
    @Environment(MailNavigation.self) private var nav

    var body: some View {
        Button(role: action == .delete ? .destructive : nil) {
            nav.perform(action, on: row, in: box)
        } label: {
            Label(action.title, systemImage: action.symbol)
        }
        .help(action.title)
    }
}

struct ConversationActions: View {
    let row: ThreadSummary
    @Environment(Mailbox.self) private var box
    @Environment(MailNavigation.self) private var nav

    var body: some View {
        ChangeButton(action: row.unread ? .markRead : .markUnread, row: row)
        ChangeButton(action: row.starred ? .unstar : .star, row: row)
        let pinned = box.state.info.pinned.contains(row.id)
        Button(pinned ? "Unpin" : "Pin for Offline Use", systemImage: pinned ? "pin.slash" : "pin") {
            Task {
                await box.setPinned(row.id, pinned: !pinned)
                if nav.folder == .pinned && nav.selected == row.id && !box.state.info.pinned.contains(row.id)
                {
                    nav.selected = nil
                }
            }
        }
        if row.inbox || row.canReturnToInbox {
            ChangeButton(action: row.inbox ? .archive : .unarchive, row: row)
        }
        if row.wakeDate != nil || row.inbox {
            ChangeButton(action: row.wakeDate == nil ? .snooze : .unsnooze, row: row)
        }
        Divider()
        ChangeButton(action: .delete, row: row)
    }
}
