import SwiftUI

extension View {
    func panelSize(width: CGFloat = 520, height: CGFloat = 600) -> some View {
        #if os(macOS)
            frame(minWidth: width, idealWidth: width, minHeight: height, idealHeight: height)
        #else
            self
        #endif
    }

    func issueAlert(_ message: Binding<String?>) -> some View {
        alert(
            "Email Check",
            isPresented: Binding(
                get: { message.wrappedValue != nil },
                set: { if !$0 { message.wrappedValue = nil } }
            )
        ) {
            Button("OK", role: .cancel) { message.wrappedValue = nil }
        } message: {
            Text(message.wrappedValue ?? "")
        }
    }
}

struct ServerSettings: View {
    @Environment(MailNavigation.self) private var nav
    @AppStorage(SavedMailSpotlight.preference) private var indexSavedItems = true
    @Environment(Mailbox.self) private var box
    @Environment(AppSession.self) private var session
    @Environment(\.dismiss) private var dismiss
    @State private var issue: String?
    @AppStorage("remoteImageRules") private var savedRules = "[]"
    @State private var disconnect = false
    @State private var clear = false
    @State private var token = ""
    @State private var updating = false

    private func configure(limit: Int, offline: Bool) {
        Task {
            do { try await box.configure(limit: limit, workOffline: offline) } catch {
                issue = error.localizedDescription
            }
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("New Mail Notifications", isOn: Binding(
                        get: { ApplePush.shared.enabled },
                        set: { value in Task { await ApplePush.shared.setEnabled(value) } }
                    ))
                    .disabled(ApplePush.shared.busy)
                    if let issue = ApplePush.shared.issue {
                        Text(issue).foregroundStyle(.secondary)
                    }
                } footer: {
                    Text("Shows the sender, subject and preview of important or useful mail. Apple’s push service receives these details.")
                    #if os(iOS)
                        Text("The Home Screen badge counts unread Important and Useful messages in the inbox.")
                    #endif
                }
                Section("Sync") {
                    Toggle("Show Saved Items in Spotlight", isOn: $indexSavedItems)
                    #if os(iOS)
                        Button("Shared Items") { nav.panel = .shared }
                    #endif
                    Toggle(
                        "Work Offline",
                        isOn: Binding(
                            get: { box.state.info.workOffline },
                            set: { configure(limit: box.state.info.limit, offline: $0) }
                        )
                    )
                    .accessibilityIdentifier("workOffline")
                    LabeledContent("Last sync", value: box.state.info.lastSync?.formatted() ?? "Never")
                    if let issue = box.connectionError ?? box.syncWarning {
                        Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    }
                    if let progress = box.progress { ProgressView(progress) }
                    Button("Sync Now", systemImage: "arrow.clockwise") { Task { await box.refresh() } }
                        .disabled(box.busy || box.state.info.workOffline)
                    NavigationLink("Pending Changes (\(box.state.pending.count))") {
                        PendingList()
                    }
                }
                Section {
                    Picker(
                        "Conversations per mailbox",
                        selection: Binding(
                            get: { box.state.info.limit },
                            set: { configure(limit: $0, offline: box.state.info.workOffline) }
                        )
                    ) {
                        ForEach([50, 100, 250, 500, 1000], id: \.self) { Text("\($0)").tag($0) }
                    }
                    .disabled(box.busy)
                    LabeledContent("Saved conversations", value: "\(box.state.rows.count)")
                    LabeledContent("Pinned for offline use", value: "\(box.state.info.pinned.count)")
                    LabeledContent(
                        "Attachments",
                        value: ByteCountFormatter.string(
                            fromByteCount: box.state.fileBytes, countStyle: .file))
                    Button("Remove Downloaded Attachments", role: .destructive) { clearFiles() }
                        .disabled(box.state.files.isEmpty || box.busy)
                    Button("Clear Saved Mail and Organizer Data", role: .destructive) { clear = true }
                        .disabled(box.busy || !box.state.pending.isEmpty)
                } header: {
                    Text("On This Device")
                } footer: {
                    Text(
                        "The app saves recent Inbox, Sent, Starred, Snoozed and All Mail conversations for each account. Pin a conversation to keep it even after it leaves these lists. Open an attachment to download it. Changes to the limit apply at the next sync."
                    )
                }
                Section("Remote Images") {
                    let rules = (try? JSONDecoder().decode([String].self, from: Data(savedRules.utf8))) ?? []
                    if rules.isEmpty {
                        Text("No senders are saved on this device.").foregroundStyle(.secondary)
                    }
                    ForEach(rules, id: \.self) { rule in
                        HStack {
                            Text(String(rule.dropFirst(rule.hasPrefix("address:") ? 8 : 7)))
                            Spacer()
                            Button("Remove") {
                                let remaining = rules.filter { $0 != rule }
                                if let data = try? JSONEncoder().encode(remaining),
                                    let text = String(data: data, encoding: .utf8)
                                { savedRules = text }
                            }
                        }
                    }
                }
                Section("Importance Rules") {
                    ForEach(box.state.info.accounts) { account in
                        NavigationLink {
                            ImportanceRulesView(account: account.email)
                        } label: {
                            Label(account.email, systemImage: "exclamationmark.circle")
                        }
                    }
                }
                Section("Server") {
                    Text(session.address).textSelection(.enabled)
                    ForEach(box.state.info.accounts) { account in
                        Label(
                            account.email,
                            systemImage: account.connected ? "checkmark.circle" : "exclamationmark.triangle")
                    }
                    DisclosureGroup("Update Token") {
                        SecureField("New server token", text: $token)
                            .textFieldStyle(.roundedBorder)
                        Button("Verify and Save") {
                            updating = true
                            Task {
                                defer { updating = false }
                                do {
                                    try await session.connect(address: session.address, token: token)
                                    dismiss()
                                } catch { issue = error.localizedDescription }
                            }
                        }.disabled(token.isEmpty || updating || box.busy)
                    }
                    Button("Disconnect", role: .destructive) { disconnect = true }.disabled(box.busy)
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Settings")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
                }
            }
            .confirmationDialog(
                "Clear saved mail, pins, files, contacts, calendar, notes and to-dos on this device?",
                isPresented: $clear, titleVisibility: .visible
            ) {
                Button("Clear Saved Data", role: .destructive) {
                    Task {
                        do { try await box.clear(filesOnly: false) } catch {
                            issue = error.localizedDescription
                        }
                    }
                }
            } message: {
                Text(
                    "Local drafts stay on this device. The next sync downloads mail and organizer data again."
                )
            }
            .confirmationDialog(
                "Disconnect and remove data?", isPresented: $disconnect, titleVisibility: .visible
            ) {
                Button("Disconnect and Remove Data", role: .destructive) {
                    Task {
                        do { try await session.disconnect() } catch { issue = error.localizedDescription }
                    }
                }
            } message: {
                Text(
                    "This removes all saved mail, files, \(box.state.drafts.count) local drafts and outbox entries, and \(box.state.pending.count) pending changes. Mail already queued on the server can still send."
                )
            }
            .issueAlert($issue)
        }
        .panelSize()
    }

    private func clearFiles() {
        Task {
            do { try await box.clear(filesOnly: true) } catch { issue = error.localizedDescription }
        }
    }
}

struct PendingChangesView: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            PendingList().toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
                }
            }
        }
        .panelSize()
    }
}

private struct PendingList: View {
    @Environment(Mailbox.self) private var box
    @State private var discard: PendingChange?
    @State private var discardTodo: PendingNewTodo?

    var body: some View {
        List {
            if box.state.pending.isEmpty && box.state.newTodos.isEmpty {
                ContentUnavailableView("No Pending Changes", systemImage: "checkmark.circle")
            }
            if !box.state.pending.isEmpty {
                Section {
                    ForEach(box.state.pending) { item in
                        VStack(alignment: .leading, spacing: 6) {
                            Label(item.change.action.title, systemImage: item.change.action.symbol)
                                .font(.headline)
                            Text(item.subject).lineLimit(2)
                            if let time = item.change.wakeAt, item.change.action == .snooze {
                                Text(Date(milliseconds: time).formatted()).font(.callout)
                            }
                            Text(item.change.thread.account).foregroundStyle(.secondary)
                            if let error = item.error { Text(error).foregroundStyle(.orange) }
                            HStack {
                                if item.error != nil {
                                    Button("Retry") { Task { await box.review(item, discard: false) } }
                                }
                                Button("Remove", role: .destructive) { discard = item }
                            }
                            .buttonStyle(.bordered)
                            .disabled(box.busy)
                        }.padding(.vertical, 6)
                    }
                } footer: {
                    Text(
                        "Changes sync in order when this device connects. Removing a pending change cannot undo a message that Gmail already changed."
                    )
                }
            }
            if !box.state.newTodos.isEmpty {
                Section("To-dos") {
                    ForEach(box.state.newTodos) { item in
                        VStack(alignment: .leading, spacing: 6) {
                            Label(item.item.title, systemImage: "checklist")
                            if let error = item.error { Text(error).foregroundStyle(.orange) }
                            HStack {
                                if item.error != nil {
                                    Button("Retry") { Task { await box.reviewNewTodo(item, discard: false) } }
                                }
                                Button("Remove", role: .destructive) { discardTodo = item }
                            }
                            .buttonStyle(.bordered)
                            .disabled(box.busy)
                        }
                    }
                }
            }
        }
        .navigationTitle("Pending Changes")
        .toolbar {
            ToolbarItem {
                Button("Sync", systemImage: "arrow.clockwise") { Task { await box.refresh() } }
                    .disabled(box.state.info.workOffline || box.busy)
            }
        }
        .confirmationDialog(
            "Remove this pending change?",
            isPresented: Binding(get: { discard != nil }, set: { if !$0 { discard = nil } }),
            titleVisibility: .visible, presenting: discard
        ) { item in
            Button("Remove", role: .destructive) { Task { await box.review(item, discard: true) } }
        }
        .confirmationDialog(
            "Remove this pending to-do?",
            isPresented: Binding(get: { discardTodo != nil }, set: { if !$0 { discardTodo = nil } }),
            titleVisibility: .visible, presenting: discardTodo
        ) { item in
            Button("Remove", role: .destructive) { Task { await box.reviewNewTodo(item, discard: true) } }
        }
    }
}
