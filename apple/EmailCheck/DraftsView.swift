import SwiftUI

struct DraftsView: View {
    @Environment(Mailbox.self) private var box
    @Environment(MailNavigation.self) private var nav
    @Environment(\.dismiss) private var dismiss
    @State private var editing: OutgoingMail?
    @State private var remove: LocalDraft?
    @State private var discard: DraftSummary?
    @State private var recover: DraftSummary?
    @State private var remote: [DraftSummary]?
    @State private var loading = false
    @State private var busy = false
    @State private var issue: String?
    @State private var loadError: String?
    @State private var allAccounts = false
    @State private var loadID = UUID()

    private var account: String? { allAccounts ? nil : nav.account }
    private var local: [LocalDraft] {
        box.state.drafts.filter { draft in
            guard account == nil || draft.mail.account == account else { return false }
            if box.offline || remote == nil { return true }
            return draft.hasLocalEdits || draft.needsSubmission
                || (draft.needsStatus && remote?.contains(where: { $0.id == draft.id }) != true)
        }
    }

    private struct Refresh: Equatable {
        let account: String?
        let revision: Int
        let offline: Bool
    }

    var body: some View {
        NavigationStack {
            List {
                if let selected = nav.account {
                    Toggle("Show drafts from all accounts", isOn: $allAccounts)
                    if !allAccounts { Text(selected).foregroundStyle(.secondary) }
                }
                if box.offline {
                    Label("Only drafts saved on this device are available.", systemImage: "wifi.slash")
                } else if let loadError {
                    Text(loadError).foregroundStyle(.orange)
                    Button("Try Again") { Task { await load() } }
                }
                if !local.isEmpty {
                    Section("On This Device") {
                        ForEach(local) { draft in localRow(draft) }
                    }
                }
                if !box.offline, let remote, !remote.isEmpty {
                    Section("On Server") {
                        ForEach(remote) { draft in serverRow(draft) }
                    }
                }
                if loading {
                    ProgressView("Checking server drafts")
                } else if local.isEmpty && (box.offline || remote?.isEmpty == true) {
                    ContentUnavailableView("No Drafts", systemImage: "doc")
                }
            }
            .disabled(busy)
            .overlay { if busy { ProgressView().padding().background(.regularMaterial, in: Capsule()) } }
            .navigationTitle("Drafts & Outbox")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("Refresh", systemImage: "arrow.clockwise") { Task { await load() } }
                        .disabled(box.offline || loading || busy)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
                }
            }
            .refreshable { await load() }
            .task(id: Refresh(account: account, revision: box.draftListRevision, offline: box.offline)) {
                await load()
            }
            .onChange(of: account) { remote = nil }
            .confirmationDialog(
                "Remove this copy and its local edits from the device?",
                isPresented: Binding(get: { remove != nil }, set: { if !$0 { remove = nil } }),
                titleVisibility: .visible, presenting: remove
            ) { item in
                Button("Remove Local Copy", role: .destructive) { Task { await box.discardDraft(item) } }
            }
            .confirmationDialog(
                "Discard this draft and its files on the server?",
                isPresented: Binding(get: { discard != nil }, set: { if !$0 { discard = nil } }),
                titleVisibility: .visible, presenting: discard
            ) { item in
                Button("Discard Draft", role: .destructive) {
                    perform { try await box.discardSharedDraft(item.id, version: item.version) }
                }
            }
            .confirmationDialog(
                "Did you check Gmail Sent and confirm the message did not go out? Sending again can deliver a duplicate.",
                isPresented: Binding(get: { recover != nil }, set: { if !$0 { recover = nil } }),
                titleVisibility: .visible, presenting: recover
            ) { item in
                Button("I Checked Sent. Return to Draft", role: .destructive) {
                    perform { try await box.updateDelivery(.recover, draft: item) }
                }
            }
            .sheet(item: $editing, onDismiss: { Task { await load() } }) { mail in ComposerView(mail: mail)
            }
            .issueAlert($issue)
        }
        .panelSize()
    }

    private func localRow(_ draft: LocalDraft) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            label(
                draft.mail.subject, to: draft.mail.to, from: draft.mail.account,
                count: draft.mail.files?.count ?? 0, status: draft.status)
            if draft.hasLocalEdits && draft.mail.version != nil {
                Text("The server does not have these edits. Open the draft to save them.")
            }
            if let error = draft.error { Text(error).foregroundStyle(.orange) }
            if draft.status == .uncertain || draft.status == .failed {
                Text("Check Gmail Sent and the server outbox before you try again.").foregroundStyle(
                    .orange)
            }
            HStack {
                if draft.canEdit {
                    Button("Edit") { editing = draft.mail }
                }
                if draft.status == .waiting || draft.status == .queued {
                    Button("Undo Send") { Task { await box.undoSend(draft) } }
                        .disabled(draft.status == .queued && box.offline)
                }
                if draft.canEdit || [.draft, .uncertain, .failed].contains(draft.status) {
                    Button("Remove Local Copy", role: .destructive) { remove = draft }
                }
            }.buttonStyle(.bordered)
        }.padding(.vertical, 6)
    }

    private func serverRow(_ draft: DraftSummary) -> some View {
        let localCopy = local.first { $0.id == draft.id }
        return VStack(alignment: .leading, spacing: 6) {
            label(
                draft.subject, to: draft.to, from: draft.account,
                count: draft.fileCount, status: draft.status)
            if let date = Date.timestamp(draft.updatedAt) {
                Text(date, style: .relative).font(.caption).foregroundStyle(.secondary)
            }
            if draft.editable && localCopy != nil {
                Text("Review the copy on this device before opening the server version.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if draft.status == .uncertain {
                Text("Check Gmail Sent before you return this message to Drafts.").foregroundStyle(.orange)
            }
            ViewThatFits(in: .horizontal) {
                HStack { actions(draft, pending: localCopy != nil) }
                VStack(alignment: .leading) { actions(draft, pending: localCopy != nil) }
            }
            .buttonStyle(.bordered)
        }.padding(.vertical, 6)
    }

    @ViewBuilder private func actions(_ draft: DraftSummary, pending: Bool) -> some View {
        if draft.editable {
            Button("Open") {
                perform { editing = try await box.openSharedDraft(draft.id, account: draft.account) }
            }.disabled(pending)
            Button("Discard", role: .destructive) { discard = draft }.disabled(pending)
        } else if draft.status == .queued {
            Button("Undo Send") { perform { try await box.updateDelivery(.undo, draft: draft) } }
        } else if draft.status == .uncertain {
            Button("Check Sent Status") { perform { try await box.updateDelivery(.check, draft: draft) } }
            Button("Return to Draft") { recover = draft }
        }
    }

    private func label(_ subject: String, to: String, from: String, count: Int, status: DeliveryStatus)
        -> some View
    {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(subject.isEmpty ? "(No subject)" : subject).font(.headline).lineLimit(1)
                Spacer()
                Text(status.title).font(.caption)
            }
            HStack {
                Text(to).lineLimit(1)
                if count > 0 { Label("\(count)", systemImage: "paperclip").foregroundStyle(.secondary) }
            }
            Text(from).font(.callout).foregroundStyle(.secondary)
        }
    }

    private func perform(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do { try await operation() } catch { issue = error.localizedDescription }
            await load()
        }
    }

    private func load() async {
        let scope = account
        let id = UUID()
        loadID = id
        guard !box.offline else {
            remote = nil
            loading = false
            return
        }
        loading = true
        defer { if loadID == id { loading = false } }
        do {
            let drafts = try await box.serverDrafts(account: scope)
            guard !Task.isCancelled, loadID == id, scope == account else { return }
            remote = drafts
            loadError = nil
        } catch {
            if !Task.isCancelled && loadID == id && scope == account {
                remote = nil
                loadError = error.localizedDescription
            }
        }
    }
}
