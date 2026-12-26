import SwiftUI

struct ConversationList: View {
    @Environment(MailNavigation.self) private var nav
    @Environment(Mailbox.self) private var box
    @State private var filter = QuickFilter.all
    @State private var matches: [ThreadID] = []
    @State private var organizerMatches = OrganizerMatches()
    @State private var showOrganizer = true
    @State private var remote: [ThreadID] = []
    @State private var offset = 0
    @State private var hasMore = true
    @State private var searching = false
    @State private var issue: String?
    @FocusState private var searchFocused: Bool

    private var folder: MailFolder { nav.folder ?? .inbox }
    private var query: ListQuery { ListQuery(account: nav.account, folder: folder, search: nav.search) }
    private var filtering: Bool { !query.search.isEmpty }

    private var moreMail: Bool {
        hasMore && (filtering || folder != .pinned) && !box.state.info.workOffline
            && box.state.info.accounts.contains {
                (nav.account == nil || $0.email == nav.account) && $0.hasOlder != false
            }
    }

    private var results: [ThreadSummary] {
        if !filtering { return box.state.list(account: nav.account, folder: folder) }
        var seen = Set<ThreadID>()
        return (remote + matches).filter { seen.insert($0).inserted }.compactMap { box.state.rows[$0] }
    }

    var body: some View {
        @Bindable var nav = nav
        let rows = results.filter {
            filtering || filter.includes($0) || (filter == .unread && $0.id == nav.selected)
        }
        List(selection: $nav.selected) {
            if !filtering {
                FilterBar(filter: $filter, folder: folder)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 8, leading: 14, bottom: 8, trailing: 14))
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
                    Text(offset == 0 ? "Saved mail" : "Server and saved results")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if let issue { Text(issue).foregroundStyle(.secondary) }
            if rows.isEmpty && !searching {
                placeholder
            }
            ForEach(rows) { row in
                NavigationLink(value: row.id) {
                    ConversationRow(row: row, showRecipient: folder == .sent && !filtering)
                }
                .listRowInsets(EdgeInsets(top: 10, leading: 14, bottom: 10, trailing: 12))
                .accessibilityIdentifier("thread." + row.id.key)
                .contextMenu { ConversationActions(row: row) }
                .swipeActions(edge: .leading) {
                    ChangeButton(action: row.unread ? .markRead : .markUnread, row: row).tint(.accentColor)
                    ChangeButton(action: row.starred ? .unstar : .star, row: row).tint(.orange)
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    ChangeButton(action: .delete, row: row).tint(.red)
                    if row.inbox {
                        ChangeButton(action: .archive, row: row).tint(.blue)
                    }
                    if row.wakeDate != nil || row.inbox {
                        ChangeButton(action: row.wakeDate == nil ? .snooze : .unsnooze, row: row).tint(
                            .indigo)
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
        .listStyle(.plain)
        #if os(macOS)
            .onDeleteCommand {
                guard nav.panel == nil, box.alert == nil, let id = nav.selected,
                    let row = box.state.rows[id]
                else { return }
                nav.perform(.delete, on: row, in: box)
            }
        #endif
        .onChange(of: rows.map(\.id), initial: true) { _, ids in nav.order = ids }
        .onChange(of: filter) {
            if let id = nav.selected, let row = box.state.rows[id], !filter.includes(row) {
                nav.selected = nil
            }
        }
        .navigationTitle(folder.title(in: box.state.info))
        #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            .searchable(
                text: $nav.search, placement: .navigationBarDrawer(displayMode: .always),
                prompt: "Search mail")
        #endif
        .refreshable { await box.refresh() }
        .safeAreaInset(edge: .bottom, spacing: 0) { SyncBar() }
        .toolbar {
            #if os(macOS)
                ToolbarItem(placement: .automatic) {
                    HStack {
                        Image(systemName: "magnifyingglass")
                        TextField("Search mail", text: $nav.search)
                            .focused($searchFocused)
                    }
                    .frame(minWidth: 160, idealWidth: 220)
                }
            #endif
            ToolbarItemGroup(placement: .primaryAction) {
                #if os(macOS)
                    Button("Search", systemImage: "magnifyingglass") { searchFocused = true }
                        .keyboardShortcut("f", modifiers: .command)
                #endif
                #if os(iOS)
                    if box.state.info.accounts.count > 1 {
                        AccountMenu().labelStyle(.iconOnly)
                    }
                #endif
                Button("Refresh", systemImage: "arrow.clockwise") { Task { await box.refresh() } }
                    .keyboardShortcut("r", modifiers: .command)
                    .disabled(box.busy || box.state.info.workOffline)
                #if os(macOS)
                    Button("Compose", systemImage: "square.and.pencil") { nav.compose(in: box) }
                        .keyboardShortcut("n", modifiers: .command)
                        .disabled(box.state.info.accounts.isEmpty)
                        .accessibilityIdentifier("compose")
                #endif
            }
        }
        .onChange(of: folder) { filter = .all }
        .onChange(of: query) {
            hasMore = true
            offset = 0
            issue = nil
            matches = []
            organizerMatches = OrganizerMatches()
            remote = []
        }
        .task(id: SearchTask(query: query, revision: box.state.revision)) {
            guard filtering else {
                searching = false
                return
            }
            searching = true
            do {
                try await Task.sleep(for: .milliseconds(180))
                let results = try await box.cache.search(query.search, account: query.account)
                let organizer = try await box.cache.searchOrganizer(query.search)
                try Task.checkCancellation()
                matches = results.map(\.id)
                organizerMatches = organizer
                issue = nil
            } catch {
                if !Task.isCancelled { issue = error.localizedDescription }
            }
            if !Task.isCancelled { searching = false }
        }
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
            ContentUnavailableView(
                "No Matches", systemImage: "magnifyingglass",
                description: Text("Try a word, an address or a phrase in quotes."))
        } else if filter != .all {
            ContentUnavailableView {
                Label("No Matches", systemImage: "line.3.horizontal.decrease.circle")
            } description: {
                Text("This filter applies to mail saved on this device.")
            } actions: {
                Button("Show All") { filter = .all }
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

private struct ConversationRow: View {
    @Environment(Mailbox.self) private var box
    @Environment(\.dynamicTypeSize) private var typeSize
    let row: ThreadSummary
    let showRecipient: Bool

    var body: some View {
        let name = Message.name(showRecipient ? row.to : row.from)
        let large = typeSize.isAccessibilitySize
        let details =
            large
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(spacing: 6))
        HStack(alignment: .top, spacing: 11) {
            if !large {
                SenderAvatar(name: name, unread: row.unread)
                    .padding(.top, 2)
            }
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    if large && row.unread {
                        Image(systemName: "circle.fill").font(.caption2).foregroundStyle(.tint)
                            .accessibilityHidden(true)
                    }
                    Text(showRecipient ? "To \(name)" : name)
                        .font(.headline).fontWeight(row.unread ? .bold : .medium)
                        .lineLimit(large ? 2 : 1)
                    if row.messageCount > 1 {
                        Text("\(row.messageCount)").font(.caption).foregroundStyle(.secondary)
                            .accessibilityLabel("\(row.messageCount) messages")
                    }
                    Spacer(minLength: 2)
                    if !large { indicators }
                }
                if large { indicators }
                Text(row.subject).font(.subheadline).fontWeight(row.unread ? .semibold : .regular)
                    .lineLimit(large ? 3 : 1)
                if !row.snippet.isEmpty {
                    Text(row.snippet).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                }
                details {
                    if let wake = row.wakeDate {
                        Label(wake.formatted(date: .abbreviated, time: .shortened), systemImage: "clock")
                            .foregroundStyle(.orange)
                    } else if let category = box.state.info.categories.first(where: { $0.id == row.category })
                    {
                        HStack(spacing: 4) {
                            if row.important { Image(systemName: "exclamationmark.circle.fill") }
                            Text(category.name)
                        }.foregroundStyle(row.important ? Color.accentColor : Color.secondary)
                    }
                    if !large { Spacer(minLength: 0) }
                    if box.state.info.accounts.count > 1,
                        let account = box.state.info.accounts.first(where: { $0.email == row.id.account })
                    {
                        Text(account.label(in: box.state.info.accounts))
                            .truncationMode(.middle)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(.quaternary, in: RoundedRectangle(cornerRadius: 4))
                    }
                }
                .padding(.top, 2)
                .font(.caption.weight(.medium))
                .lineLimit(large ? 2 : 1)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(row.unread ? "Unread" : "Read")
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
            Text(timestamp).fixedSize()
        }
        .font(.caption).foregroundStyle(.secondary)
    }

    private var timestamp: String {
        if Calendar.current.isDateInToday(row.date) {
            return row.date.formatted(date: .omitted, time: .shortened)
        }
        if Calendar.current.isDateInYesterday(row.date) { return "Yesterday" }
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
