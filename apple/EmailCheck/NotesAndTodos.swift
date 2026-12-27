import SwiftUI

struct NotesList: View {
    let library: Library
    @Bindable var browser: ItemBrowser<Note>
    @Environment(Mailbox.self) private var box
    @Environment(MailNavigation.self) private var nav
    @State private var creating = false

    var body: some View {
        OrganizerResults(library: library, browser: browser) { items in
            let counts = Dictionary(grouping: items) { OrganizerFilter.category($0.categoryId) }
                .mapValues(\.count).merging([.all: items.count]) { _, all in all }
            let visible = items.filter { browser.filter.includes($0.categoryId) }
            VStack(spacing: 0) {
                ItemListHeader(library: library, kind: .notes, browser: browser, counts: counts)
                    .padding(.bottom, 10)
                Divider()
                List(selection: $browser.selected) {
                    ForEach(visible) { note in
                        NavigationLink(value: note.id) {
                            NoteRow(
                                note: note, categories: library.categories,
                                pending: browser.editor(for: note).needsAttention)
                        }
                    }
                }
                .listStyle(.plain)
                .refreshable { await box.refresh() }
                .overlay {
                    if visible.isEmpty { OrganizerEmpty(kind: .notes, browser: browser) }
                }
            }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("New Note", systemImage: "square.and.pencil", action: add)
                    #if os(iOS)
                        .keyboardShortcut("n", modifiers: .command)
                    #endif
                    .help("New Note (⌘N)")
                    .accessibilityIdentifier("newNote")
                    .disabled(creating || box.state.info.workOffline)
            }
        }
        #if os(macOS)
            .focusedSceneValue(
                \.newOrganizerItem,
                NewOrganizerItem(
                    title: "New Note", action: creating || box.state.info.workOffline ? nil : add))
        #endif
    }

    private func add() {
        guard !creating else { return }
        creating = true
        Task {
            defer { creating = false }
            do {
                let id = try await box.editOrganizer(.createNote(categoryId: browser.filter.categoryId))
                guard nav.organizer == .notes else { return }
                browser.search = ""
                browser.selected = id
                nav.compactColumn = .detail
            } catch { box.alert = error.localizedDescription }
        }
    }
}

struct NoteRow: View {
    let note: Note
    let categories: [OrganizerCategory]
    var pending = false

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(note.label).font(.headline).lineLimit(1).help(note.label)
                if pending { UnsavedIndicator() }
            }
            if !note.title.isEmpty && !note.body.isEmpty {
                Text(note.preview).font(.callout).foregroundStyle(.secondary).lineLimit(2)
            }
            HStack {
                if let date = Date.timestamp(note.updatedAt) {
                    Text(date.formatted(date: .abbreviated, time: .omitted))
                }
                if let category = categories.first(where: { $0.id == note.categoryId }) {
                    Label(category.name, systemImage: "folder").lineLimit(1)
                }
            }.font(.caption).foregroundStyle(.secondary)
        }.padding(.vertical, 6)
    }
}

private struct UnsavedIndicator: View {
    var body: some View {
        Image(systemName: "pencil.circle").foregroundStyle(.orange)
            .accessibilityLabel("Changes not saved")
    }
}

struct TodoList: View {
    let library: Library
    @Bindable var browser: ItemBrowser<Todo>
    @Environment(Mailbox.self) private var box
    @State private var adding = false
    @State private var reordering = false
    @FocusState private var focused: Bool

    private var sortable: Bool {
        browser.search.isEmpty && browser.filter != .scheduled && !box.state.info.workOffline && !reordering
    }

    var body: some View {
        OrganizerResults(library: library, browser: browser) { items in
            let data = TodoListData(items: items, categories: library.categories, filter: browser.filter)
            VStack(spacing: 0) {
                ItemListHeader(library: library, kind: .todos, browser: browser, counts: data.counts)
                quickAdd
                Divider()
                TimelineView(.periodic(from: .now, by: 60)) { tick in
                    List(selection: $browser.selected) {
                        ForEach(data.sections) { group in
                            section(group, at: tick.date)
                        }
                        if !data.completed.isEmpty {
                            Button {
                                browser.showCompleted.toggle()
                            } label: {
                                Label(
                                    "Completed (\(data.completed.count))",
                                    systemImage: browser.showCompleted ? "chevron.down" : "chevron.right"
                                )
                                .foregroundStyle(.secondary).font(.headline).mailTapTarget()
                            }
                            .buttonStyle(.plain)
                            if browser.showCompleted {
                                ForEach(data.completed) { todo in
                                    row(todo, at: tick.date)
                                }
                            }
                        }
                    }
                    .listStyle(.plain)
                    .refreshable { await box.refresh() }
                    .overlay {
                        if data.sections.isEmpty && data.completed.isEmpty {
                            OrganizerEmpty(kind: .todos, browser: browser)
                        }
                    }
                }
            }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("New To-do", systemImage: "plus", action: startAdding)
                    #if os(iOS)
                        .keyboardShortcut("n", modifiers: .command)
                    #endif
                    .help("New To-do (⌘N)")
                    .disabled(adding || box.state.info.workOffline)
            }
            #if os(iOS)
                ToolbarItem(placement: .primaryAction) {
                    if sortable { EditButton() }
                }
            #endif
        }
        #if os(macOS)
            .focusedSceneValue(
                \.newOrganizerItem,
                NewOrganizerItem(
                    title: "New To-do", action: adding || box.state.info.workOffline ? nil : startAdding))
        #endif
    }

    private func startAdding() { focused = true }

    private var quickAdd: some View {
        HStack(spacing: 8) {
            TextField(
                browser.filter == .scheduled ? "Add a to-do for today" : "Add a to-do",
                text: $browser.quickTitle
            )
            .textFieldStyle(.roundedBorder)
            .focused($focused)
            .accessibilityIdentifier("newTodo")
            .onSubmit(add)
            Button("Add", action: add)
                .buttonStyle(.borderedProminent)
                .disabled(browser.quickTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .disabled(adding || box.state.info.workOffline)
        .padding(12)
    }

    private func add() {
        let title = browser.quickTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !adding, !title.isEmpty else { return }
        let todo = Todo(
            id: 0, title: title, categoryId: browser.filter.categoryId,
            dueDate: browser.filter == .scheduled ? LocalDay.key(.now) : nil)
        adding = true
        Task {
            defer { adding = false }
            do {
                try await box.editOrganizer(.createTodo(todo))
                browser.quickTitle = ""
                browser.search = ""
                focused = true
            } catch { box.alert = error.localizedDescription }
        }
    }

    private func section(_ group: TodoSection, at now: Date) -> some View {
        Section {
            ForEach(Array(group.items.enumerated()), id: \.element.id) { index, todo in
                row(todo, at: now)
                    .contextMenu {
                        if sortable {
                            Button("Move Up", systemImage: "arrow.up") {
                                move(group, IndexSet(integer: index), index - 1)
                            }.disabled(index == 0)
                            Button("Move Down", systemImage: "arrow.down") {
                                move(group, IndexSet(integer: index), index + 2)
                            }.disabled(index == group.items.count - 1)
                        }
                    }
            }
            .onMove(perform: sortable ? { move(group, $0, $1) } : nil)
        } header: {
            if browser.filter == .all { Text(group.id.name(library.categories)) }
        }
    }

    private func move(_ group: TodoSection, _ offsets: IndexSet, _ destination: Int) {
        guard sortable else { return }
        var ids = group.items.map(\.id)
        ids.move(fromOffsets: offsets, toOffset: destination)
        guard ids != group.items.map(\.id) else { return }
        reordering = true
        Task {
            defer { reordering = false }
            do { try await box.editOrganizer(.reorderTodos(categoryId: group.id.categoryId, ids: ids)) } catch
            { box.alert = error.localizedDescription }
        }
    }

    private func row(_ todo: Todo, at now: Date) -> some View {
        let editor = browser.editor(for: todo)
        let completed = editor.dirty ? editor.item.completed : todo.completed
        return NavigationLink(value: todo.id) {
            HStack(alignment: .top, spacing: 8) {
                Button {
                    editor.receive(todo)
                    var changed = editor.item
                    changed.completed.toggle()
                    editor.edit(changed, in: box)
                } label: {
                    Image(systemName: completed ? "checkmark.circle.fill" : "circle")
                        .font(.title3).foregroundStyle(.tint)
                        .frame(minWidth: 24, minHeight: 24).contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(completed ? "Reopen \(todo.title)" : "Complete \(todo.title)")
                .help(completed ? "Reopen To-do" : "Complete To-do")
                .disabled(
                    box.state.info.workOffline || todo.createdAt == nil || editor.saving
                        || editor.conflict || editor.item.validation != nil)
                VStack(alignment: .leading, spacing: 4) {
                    TodoRow(
                        todo: todo, at: now, categories: library.categories,
                        showCategory: browser.filter == .scheduled || todo.completed
                            || !browser.search.isEmpty)
                    if editor.issue != nil || editor.conflict {
                        Text("Changes not saved. Open to review.").font(.caption).foregroundStyle(.red)
                    }
                }
                if editor.needsAttention { UnsavedIndicator() }
            }
            .padding(.vertical, 5)
        }
    }
}

struct TodoRow: View {
    let todo: Todo
    let at: Date
    let categories: [OrganizerCategory]
    let showCategory: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(todo.title).font(.headline).strikethrough(todo.completed).lineLimit(3)
                .help(todo.title)
            #if os(macOS)
                let preview = todo.preview
                if !preview.isEmpty {
                    Text(preview).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                }
            #endif
            if let label = todo.dueLabel(at: at) {
                Label(label, systemImage: "clock").font(.callout)
                    .foregroundStyle(todo.isOverdue(at: at) ? Color.red : Color.secondary)
            }
            HStack(spacing: 6) {
                if showCategory {
                    Text(OrganizerFilter.category(todo.categoryId).name(categories)).lineLimit(1)
                }
                #if os(iOS)
                    if !todo.description.isEmpty {
                        Image(systemName: "note.text").accessibilityLabel("Description")
                    }
                #endif
                if todo.source != nil { Label("From email", systemImage: "envelope") }
            }
            .font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
