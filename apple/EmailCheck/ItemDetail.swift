import SwiftUI

struct NoteDetail: View {
    let library: Library
    let browser: ItemBrowser<Note>
    let editor: OrganizerEditor<Note>
    @FocusState private var focused: Bool

    var body: some View {
        EditorFrame(library: library, kind: .notes, browser: browser, editor: editor) { note in
            HStack {
                CategoryPicker(categories: library.categories, categoryID: note.categoryId)
                Spacer()
                if let date = Date.timestamp(editor.original.updatedAt) {
                    Text(date.formatted(date: .abbreviated, time: .shortened)).font(.caption)
                        .foregroundStyle(.secondary).lineLimit(1)
                        .help("Last edited \(date.formatted(date: .complete, time: .shortened))")
                }
            }
            TextField("Title", text: note.title, axis: .vertical)
                .font(.title.bold()).textFieldStyle(.plain)
                .accessibilityLabel("Note title")
                .focused($focused)
            MarkdownEditor(text: note.body, label: "Note text")
        }
        .onAppear {
            if editor.item.title.isEmpty && editor.item.body.isEmpty { focused = true }
        }
    }
}

struct TodoDetail: View {
    let library: Library
    let browser: ItemBrowser<Todo>
    let editor: OrganizerEditor<Todo>
    @Environment(Mailbox.self) private var box
    @Environment(MailNavigation.self) private var nav
    @State private var loadingSource = false

    var body: some View {
        EditorFrame(library: library, kind: .todos, browser: browser, editor: editor) { todo in
            HStack(alignment: .top, spacing: 10) {
                Button {
                    var value = editor.item
                    value.completed.toggle()
                    editor.edit(value, in: box)
                } label: {
                    Image(systemName: editor.item.completed ? "checkmark.circle.fill" : "circle")
                        .font(.title2).foregroundStyle(.tint).mailTapTarget()
                }
                .buttonStyle(.plain)
                .accessibilityLabel(editor.item.completed ? "Reopen To-do" : "Complete To-do")
                .help(editor.item.completed ? "Reopen To-do" : "Complete To-do")
                TextField("Title", text: todo.title, axis: .vertical)
                    .font(.title2.bold()).textFieldStyle(.plain)
                    .accessibilityLabel("To-do title")
            }
            CategoryPicker(categories: library.categories, categoryID: todo.categoryId)
            DueFields(todo: todo)
            if let source = editor.item.source {
                Button("Open Source Email", systemImage: "envelope", action: { open(source) })
                    .buttonStyle(.borderless)
                    .environment(\.isEnabled, !loadingSource)
            }
            MarkdownEditor(text: todo.description, label: "Description")
        }
    }

    private func open(_ source: TodoSource) {
        loadingSource = true
        Task {
            defer { loadingSource = false }
            do {
                try await box.openSource(source)
                guard nav.organizer == .todos, browser.selected == editor.item.id else { return }
                nav.open(source)
            } catch { box.alert = error.localizedDescription }
        }
    }
}

private struct EditorFrame<Item: OrganizerItem, Content: View>: View {
    @Environment(AppSession.self) private var session
    let library: Library
    let kind: Organizer
    let browser: ItemBrowser<Item>
    let editor: OrganizerEditor<Item>
    @ViewBuilder let content: (Binding<Item>) -> Content
    @Environment(Mailbox.self) private var box
    @Environment(MailNavigation.self) private var nav
    @Environment(\.scenePhase) private var scenePhase
    @State private var deleting = false
    @State private var discarding = false
    @State private var copying = false

    private var title: String { kind == .notes ? "Note" : "To-do" }
    private var latest: Item? { Item.items(in: library).first { $0.id == editor.original.id } }
    private var readOnly: Bool { box.state.info.workOffline || editor.original.createdAt == nil }

    var body: some View {
        GeometryReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if readOnly {
                        Label(
                            "Connect and sync to edit this \(title.lowercased()).", systemImage: "wifi.slash"
                        )
                        .font(.callout).foregroundStyle(.secondary)
                    }
                    if editor.conflict { conflict }
                    content(
                        Binding(
                            get: { editor.item },
                            set: { editor.edit($0, in: box) }
                        )
                    )
                    .disabled(readOnly || deleting || copying || editor.replacing)
                    #if os(iOS)
                        if let createdAt = editor.original.createdAt {
                            SharedOrganizerFiles(kind: kind, id: editor.original.id, createdAt: createdAt)
                        }
                    #endif
                }
                .frame(maxWidth: 750, minHeight: max(0, proxy.size.height - 36), alignment: .topLeading)
                .padding(18)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { footer }
        .navigationTitle(title)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                ChatButton().disabled(editor.saving || editor.dirty || editor.conflict)
            }
        }
        .onChange(of: latest, initial: true) { _, value in editor.receive(value) }
        .onChange(of: scenePhase) { if scenePhase != .active { editor.flush(in: box) } }
        .onDisappear { editor.flush(in: box) }
        .confirmationDialog(
            "Delete this \(title.lowercased())?", isPresented: $deleting, titleVisibility: .visible
        ) {
            Button("Delete \(title)", role: .destructive) {
                Task {
                    await editor.delete(in: box)
                    if editor.removed {
                        #if os(iOS)
                            if let createdAt = editor.original.createdAt {
                                session.removeSharedFiles(kind: kind, id: editor.original.id, createdAt: createdAt)
                            }
                        #endif
                        browser.close(editor)
                        if nav.organizer == kind && browser.selected == nil { nav.compactColumn = .content }
                    }
                }
            }
        }
        .confirmationDialog(
            "Discard the unsaved changes and load the latest version?",
            isPresented: $discarding, titleVisibility: .visible
        ) {
            Button("Load Latest Version", role: .destructive) { Task { await editor.loadLatest(in: box) } }
        }
    }

    private var conflict: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(
                "This \(title.lowercased()) changed in another place.",
                systemImage: "exclamationmark.triangle"
            )
            .font(.headline)
            if editor.dirty { Text("Your changes have not been saved.") }
            HStack {
                Button("Load Latest Version") {
                    if editor.dirty { discarding = true } else { Task { await editor.loadLatest(in: box) } }
                }
                if let note = editor.item as? Note, editor.dirty {
                    Button("Save a Copy") {
                        copying = true
                        Task {
                            defer { copying = false }
                            do {
                                let id = try await box.editOrganizer(
                                    .createNote(
                                        title: note.title, body: note.body,
                                        categoryId: library.categories.first { $0.id == note.categoryId }?.id)
                                )
                                browser.close(editor)
                                if let id, nav.organizer == kind { nav.notes.open(id) }
                            } catch { box.alert = error.localizedDescription }
                        }
                    }
                }
            }
            .disabled(editor.saving || copying || box.state.info.workOffline)
            .buttonStyle(.bordered)
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
    }

    private var footer: some View {
        VStack(spacing: 0) {
            Divider()
            HStack {
                if let error = editor.item.validation ?? editor.issue {
                    Text(error).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                } else if editor.saving {
                    ProgressView().controlSize(.small)
                    Text("Saving…")
                } else if editor.dirty {
                    Text("Changes not saved").foregroundStyle(.secondary)
                } else if !readOnly && !editor.conflict {
                    Label("Saved", systemImage: "checkmark").foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                if editor.dirty && !editor.conflict {
                    Button(editor.issue == nil ? "Save" : "Retry") { editor.flush(in: box) }
                        .keyboardShortcut("s", modifiers: .command)
                        .disabled(editor.saving || readOnly || editor.item.validation != nil)
                }
                Button("Delete \(title)", systemImage: "trash", role: .destructive) { deleting = true }
                    .labelStyle(.iconOnly).help("Delete \(title)")
                    .disabled(editor.saving || editor.conflict || readOnly || copying)
                    .mailTapTarget()
            }
            .font(.callout)
            .buttonStyle(.borderless)
            .padding(.horizontal, 16).padding(.vertical, 10)
        }.background(.bar)
    }
}

private struct CategoryPicker: View {
    let categories: [OrganizerCategory]
    @Binding var categoryID: Int?

    var body: some View {
        Picker("Category", selection: $categoryID) {
            Text("Uncategorized").tag(Int?.none)
            ForEach(categories) { category in
                Text(category.name).tag(Optional(category.id))
            }
        }
        .pickerStyle(.menu)
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct DueFields: View {
    @Binding var todo: Todo

    private var date: Binding<Date> {
        Binding(
            get: { todo.dueDate.flatMap { LocalDay.date($0, time: todo.dueTime) } ?? .now },
            set: { todo.dueDate = LocalDay.key($0) })
    }

    private var time: Binding<Date> {
        Binding(get: { date.wrappedValue }, set: { todo.dueTime = LocalDay.time($0) })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Toggle(
                    "Due date",
                    isOn: Binding(
                        get: { todo.dueDate != nil },
                        set: { enabled in
                            var item = todo
                            item.dueDate = enabled ? LocalDay.key(.now) : nil
                            if !enabled { item.dueTime = nil }
                            todo = item
                        })
                )
                .fixedSize()
                Spacer()
                if todo.dueDate != nil {
                    DatePicker("Due date", selection: date, displayedComponents: .date).labelsHidden()
                }
            }
            if todo.dueDate != nil {
                HStack {
                    Toggle(
                        "Time",
                        isOn: Binding(
                            get: { todo.dueTime != nil }, set: { todo.dueTime = $0 ? "09:00" : nil })
                    )
                    .fixedSize()
                    Spacer()
                    if todo.dueTime != nil {
                        DatePicker("Due time", selection: time, displayedComponents: .hourAndMinute)
                            .labelsHidden()
                    }
                }
            }
        }
        .datePickerStyle(.compact)
        .toggleStyle(.switch)
        .padding(12)
        .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 10))
    }
}
