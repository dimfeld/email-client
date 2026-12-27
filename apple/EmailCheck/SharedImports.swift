#if os(iOS)
    import SwiftUI

    struct SharedImports: View {
        @Environment(AppSession.self) private var session
        @Environment(MailNavigation.self) private var nav
        @Environment(Mailbox.self) private var box
        @State private var items: [SharedDrop.Listing] = []
        @State private var issue: String?
        @State private var working = false

        var body: some View {
            NavigationStack {
                List {
                    ForEach(items) { item in
                        Button {
                            importItem(item)
                        } label: {
                            VStack(alignment: .leading) {
                                Text(item.title).lineLimit(2)
                                Text(item.destination.rawValue).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .disabled(working)
                        .swipeActions {
                            Button("Discard", role: .destructive) { discard(item) }.disabled(working)
                        }
                    }
                    if working { ProgressView("Importing") }
                    if let issue { Text(issue).foregroundStyle(.secondary) }
                    if items.isEmpty && issue == nil {
                        ContentUnavailableView("No Shared Items", systemImage: "square.and.arrow.down")
                    }
                }
                .navigationTitle("Shared Items")
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { nav.panel = nil } }
                }
                .onAppear(perform: reload)
                .interactiveDismissDisabled(working)
            }
        }

        private func reload() {
            do { items = try SharedDrop.pending() } catch { issue = error.localizedDescription }
        }

        private func discard(_ listing: SharedDrop.Listing) {
            do {
                try SharedDrop.remove(listing)
                reload()
            } catch { issue = error.localizedDescription }
        }

        private func importItem(_ listing: SharedDrop.Listing) {
            working = true
            issue = nil
            Task {
                defer { working = false }
                do {
                    let drop = try SharedDrop.read(listing)
                    if drop.destination == .email {
                        if box.state.info.accounts.isEmpty { await box.refresh() }
                        guard let account = nav.composeAccount(in: box) else {
                            throw IntegrationError.noConnection
                        }
                        var mail = OutgoingMail(account: account, id: drop.id)
                        mail.text = drop.text
                        mail.files = drop.files.map {
                            OutgoingFile(filename: $0.name, mimeType: $0.mimeType, data: $0.data)
                        }
                        try await box.save(mail, send: false)
                        try SharedDrop.remove(listing)
                        nav.panel = .compose(mail)
                        return
                    }
                    if box.state.library == nil { await box.refresh() }
                    let kind: Organizer = drop.destination == .note ? .notes : .todos
                    let change: OrganizerChange =
                        kind == .notes
                        ? .createNote(title: drop.title, body: drop.text, categoryId: nil)
                        : .createTodo(Todo(id: 0, title: drop.title, description: drop.text))
                    guard let id = try await box.editOrganizer(change, id: drop.id) else {
                        throw MailError.invalidResponse
                    }
                    let note = kind == .notes ? box.state.library?.notes.first(where: { $0.id == id }) : nil
                    let todo = kind == .todos ? box.state.library?.todos.first(where: { $0.id == id }) : nil
                    if !drop.files.isEmpty {
                        guard let createdAt = note?.createdAt ?? todo?.createdAt else {
                            throw MailError.invalidResponse
                        }
                        try session.saveSharedFiles(drop.files, kind: kind, id: id, createdAt: createdAt)
                    }
                    try SharedDrop.remove(listing)
                    nav.panel = nil
                    if let note { nav.open(note) }
                    if let todo { nav.open(todo) }
                } catch { issue = error.localizedDescription }
            }
        }
    }

    struct SharedOrganizerFiles: View {
        let kind: Organizer
        let id: Int
        let createdAt: String
        @Environment(AppSession.self) private var session
        @Environment(Mailbox.self) private var box
        @State private var preview: URL?
        @State private var files: [SharedDrop.File] = []

        var body: some View {
            Group {
                if !files.isEmpty {
                    VStack(alignment: .leading) {
                        Text("Files on This Device").font(.headline)
                        ForEach(Array(files.enumerated()), id: \.offset) { _, file in
                            Button(file.name, systemImage: "paperclip") {
                                do { preview = try AppSession.preview(file.data, filename: file.name) } catch
                                { box.alert = error.localizedDescription }
                            }
                        }
                    }
                    .quickLookPreview($preview)
                    .onChange(of: preview) { previous, current in
                        if current == nil, let previous {
                            try? FileManager.default.removeItem(at: previous.deletingLastPathComponent())
                        }
                    }
                }
            }
            .task(id: "\(id)-\(createdAt)") {
                files = session.sharedFiles(kind: kind, id: id, createdAt: createdAt)
            }
        }
    }
#endif
