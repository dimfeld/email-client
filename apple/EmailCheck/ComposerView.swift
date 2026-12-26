import SwiftUI
import UniformTypeIdentifiers

struct ComposerView: View {
    @State private var mail: OutgoingMail
    @State private var showCopies: Bool
    @State private var issue: String?
    @State private var confirmSend = false
    @State private var confirmDiscard = false
    @State private var closing = false
    @State private var choosingFiles = false
    @State private var importing = false
    @State private var saved = false
    @FocusState private var focused: Field?
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(Mailbox.self) private var box
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    private enum Field { case to, cc, bcc, subject, text }

    init(mail: OutgoingMail) {
        _mail = State(initialValue: mail)
        _showCopies = State(initialValue: !mail.cc.isEmpty || !mail.bcc.isEmpty)
    }

    private var suggestions: [String] {
        guard focused == .to else { return [] }
        let typed = mail.to.components(separatedBy: ",").last?.trimmingCharacters(in: .whitespaces) ?? ""
        guard !typed.isEmpty, let contacts = box.state.library?.contacts else { return [] }
        var found: [String] = []
        for contact in contacts where contact.accountEmail == mail.account {
            for email in contact.emails where email != typed && !found.contains(email) {
                if contact.name.localizedCaseInsensitiveContains(typed)
                    || email.localizedCaseInsensitiveContains(typed)
                {
                    found.append(email)
                    if found.count == 4 { return found }
                }
            }
        }
        return found
    }

    private var confirmation: String {
        let recipients = [mail.to, mail.cc, mail.bcc].filter { !$0.isEmpty }.joined(separator: ", ")
        var lines = ["Recipients  \(recipients)"]
        if let files = mail.files, !files.isEmpty {
            let size = Int64(files.reduce(0) { $0 + $1.size })
            let total = ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
            lines.append("\(files.count) \(files.count == 1 ? "file" : "files") · \(total)")
        }
        if mail.mode == .forward { lines.append("The server includes the original attachments.") }
        if box.offline { lines.append("The app submits this message when it connects.") }
        lines.append("You have 10 seconds to undo after the server queues it.")
        return lines.joined(separator: "\n")
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 6) {
                #if os(iOS)
                    // A single scroll view keeps all fields reachable with the keyboard visible.
                    GeometryReader { space in
                        ScrollView {
                            messageFields.frame(minHeight: space.size.height, alignment: .topLeading)
                        }
                        .scrollDismissesKeyboard(.interactively)
                    }
                #else
                    messageFields
                #endif
                HStack {
                    Button(role: .destructive) {
                        confirmDiscard = true
                    } label: {
                        Text("Discard").mailTapTarget()
                    }
                    .buttonStyle(.borderless)
                    Spacer()
                    ViewThatFits(in: .horizontal) {
                        Text(saved ? "Saved on this device" : "Local draft")
                        Text(saved ? "Saved" : "Draft")
                    }
                    .font(.caption).foregroundStyle(.secondary)
                    if importing {
                        ProgressView().controlSize(.small)
                    } else {
                        let count = mail.files?.count ?? 0
                        Button {
                            choosingFiles = true
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: "paperclip").font(.title3)
                                if count > 0 { Text("\(count)").font(.callout.weight(.medium)) }
                            }
                            .mailTapTarget()
                        }
                        .accessibilityLabel("Attach Files")
                        .accessibilityValue("\(count) selected")
                        .buttonStyle(.borderless)
                        .help("Attach Files")
                        .keyboardShortcut("a", modifiers: [.command, .shift])
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .textFieldStyle(.plain)
            .navigationTitle(mail.mode == .new ? "New Message" : mail.mode == .forward ? "Forward" : "Reply")
            #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { close(send: false) }.keyboardShortcut(.cancelAction)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Send", systemImage: "paperplane.fill") { confirmSend = true }
                        .keyboardShortcut(.return, modifiers: .command)
                        .disabled(!mail.hasRecipient || mail.account.isEmpty)
                        .accessibilityIdentifier("send")
                }
            }
            .disabled(closing || importing)
            .fileImporter(
                isPresented: $choosingFiles, allowedContentTypes: [.item], allowsMultipleSelection: true
            ) { result in
                importing = true
                Task {
                    defer { importing = false }
                    do {
                        let previous = mail.files ?? []
                        let added = try await Self.readFiles(result.get(), existing: previous)
                        mail.files = previous + added
                        await autosave()
                    } catch { issue = error.localizedDescription }
                }
            }
            .confirmationDialog(
                "Send from \(mail.account)?", isPresented: $confirmSend, titleVisibility: .visible
            ) {
                Button(box.offline ? "Send When Online" : "Send") { close(send: true) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(confirmation)
            }
            .confirmationDialog(
                "Discard this local draft?", isPresented: $confirmDiscard, titleVisibility: .visible
            ) {
                Button("Discard", role: .destructive) {
                    closing = true
                    Task {
                        if let existing = box.state.drafts.first(where: { $0.id == mail.id }) {
                            await box.discardDraft(existing)
                        }
                        dismiss()
                    }
                }
            }
            .issueAlert($issue)
        }
        .interactiveDismissDisabled()
        .panelSize(width: 610, height: 540)
        .onAppear { focused = mail.to.isEmpty ? .to : .text }
        .task(id: mail) {
            saved = false
            do {
                try await Task.sleep(for: .milliseconds(700))
                await autosave()
            } catch {}
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .inactive { Task { await autosave() } }
        }
    }

    private var messageFields: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                if !typeSize.isAccessibilitySize {
                    Text("From").foregroundStyle(.secondary).fixedSize()
                }
                Menu {
                    ForEach(box.state.info.accounts) { account in
                        Button {
                            mail.account = account.email
                        } label: {
                            if mail.account == account.email {
                                Label(account.email, systemImage: "checkmark")
                            } else {
                                Text(account.email)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Text(mail.account).lineLimit(typeSize.isAccessibilitySize ? 2 : 1).truncationMode(
                            .middle)
                        if mail.mode == .new {
                            Image(systemName: "chevron.up.chevron.down").font(.caption)
                        }
                    }
                }
                .accessibilityLabel("From")
                .accessibilityValue(mail.account)
                .menuStyle(.borderlessButton)
                .disabled(mail.mode != .new)
                .layoutPriority(1)
                Spacer(minLength: 0)
                Button {
                    showCopies.toggle()
                } label: {
                    Text("Cc/Bcc").mailTapTarget()
                }
                .accessibilityValue(showCopies ? "Shown" : "Hidden")
                .buttonStyle(.borderless)
                .fixedSize()
            }
            Divider()
            recipient("To", value: $mail.to, field: .to)
            ForEach(suggestions, id: \.self) { email in
                Button {
                    var addresses = mail.to.components(separatedBy: ",")
                    addresses[addresses.count - 1] = (addresses.count > 1 ? " " : "") + email
                    mail.to = addresses.joined(separator: ",")
                    focused = .subject
                } label: {
                    Text(email).lineLimit(1).truncationMode(.middle).mailTapTarget()
                }.buttonStyle(.plain).foregroundStyle(Color.accentColor)
            }
            if showCopies {
                Divider()
                recipient("Cc", value: $mail.cc, field: .cc)
                Divider()
                recipient("Bcc", value: $mail.bcc, field: .bcc)
            }
            Divider()
            TextField("Subject", text: $mail.subject)
                .font(.headline).focused($focused, equals: .subject)
                .onSubmit { focused = .text }
                .accessibilityIdentifier("subject")
            Divider()
            if let files = mail.files, !files.isEmpty {
                FileStrip(files: files) { id in
                    mail.files?.removeAll { $0.id == id }
                    Task { await autosave() }
                }
            }
            if mail.mode == .forward {
                Label("The server includes the original attachments.", systemImage: "paperclip")
                    .font(.caption).foregroundStyle(.secondary)
            }
            TextEditor(text: $mail.text)
                .font(.body)
                .focused($focused, equals: .text)
                #if os(iOS)
                    .scrollDisabled(true)
                    .frame(minHeight: 130)
                #endif
                .accessibilityLabel("Message")
                .accessibilityIdentifier("messageText")
        }
    }

    private func recipient(_ label: String, value: Binding<String>, field: Field) -> some View {
        HStack {
            Text(label).foregroundStyle(.secondary)
            TextField("Address", text: value)
                .autocorrectionDisabled()
                #if os(iOS)
                    .keyboardType(.emailAddress)
                    .textInputAutocapitalization(.never)
                #endif
                .accessibilityLabel(label)
                .accessibilityIdentifier("address." + label)
                .focused($focused, equals: field)
        }
    }

    private nonisolated static func readFiles(_ urls: [URL], existing: [OutgoingFile]) async throws
        -> [OutgoingFile]
    {
        guard existing.count + urls.count <= OutgoingFile.countLimit else { throw MailError.attachmentLimit }
        var remaining = OutgoingFile.byteLimit - existing.reduce(0) { $0 + $1.size }
        return try urls.map { url in
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let metadata = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .contentTypeKey])
            guard metadata.isRegularFile == true else { throw MailError.missingUpload }
            guard (metadata.fileSize ?? 0) <= remaining else { throw MailError.attachmentLimit }
            let data = try Data(contentsOf: url)
            guard data.count <= remaining else { throw MailError.attachmentLimit }
            remaining -= data.count
            return OutgoingFile(
                filename: url.lastPathComponent,
                mimeType: metadata.contentType?.preferredMIMEType ?? "application/octet-stream", data: data)
        }
    }

    private func autosave() async {
        guard !closing, !mail.isEmpty || box.state.drafts.contains(where: { $0.id == mail.id }) else {
            return
        }
        let current = mail
        do {
            try await box.save(current, send: false)
            saved = current == mail
        } catch { if !closing { issue = error.localizedDescription } }
    }

    private func close(send: Bool) {
        closing = true
        Task {
            do {
                if !mail.isEmpty || box.state.drafts.contains(where: { $0.id == mail.id }) {
                    try await box.save(mail, send: send)
                }
                dismiss()
            } catch {
                issue = error.localizedDescription
                closing = false
            }
        }
    }
}

private struct FileStrip: View {
    let files: [OutgoingFile]
    let remove: (UUID) -> Void

    var body: some View {
        ScrollView(.horizontal) {
            HStack {
                ForEach(files) { file in
                    HStack(spacing: 9) {
                        Image(systemName: "doc").foregroundStyle(Color.accentColor)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(file.filename).lineLimit(1).truncationMode(.middle)
                            Text(
                                ByteCountFormatter.string(fromByteCount: Int64(file.size), countStyle: .file)
                            )
                            .font(.caption).foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: 168, alignment: .leading)
                        Button {
                            remove(file.id)
                        } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                                .mailTapTarget()
                        }
                        .accessibilityLabel("Remove \(file.filename)")
                        .buttonStyle(.plain)
                    }
                    .font(.callout)
                    .padding(.leading, 10)
                    .padding(.vertical, 3)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 9))
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct DraftsView: View {
    @Environment(Mailbox.self) private var box
    @Environment(\.dismiss) private var dismiss
    @State private var editing: OutgoingMail?
    @State private var remove: LocalDraft?

    var body: some View {
        NavigationStack {
            List {
                if box.state.drafts.isEmpty {
                    ContentUnavailableView(
                        "No Drafts", systemImage: "doc",
                        description: Text("Messages you start on this device appear here."))
                }
                ForEach(box.state.drafts) { draft in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(draft.mail.subject.isEmpty ? "(No subject)" : draft.mail.subject)
                                .font(.headline).lineLimit(1)
                            Spacer()
                            Text(draft.status.title).font(.caption)
                        }
                        HStack {
                            Text(draft.mail.to).lineLimit(1)
                            if let files = draft.mail.files, !files.isEmpty {
                                Label("\(files.count)", systemImage: "paperclip").foregroundStyle(.secondary)
                            }
                        }
                        Text(draft.mail.account).font(.callout).foregroundStyle(.secondary)
                        if let error = draft.error { Text(error).foregroundStyle(.orange) }
                        if draft.status == .uncertain || draft.status == .failed {
                            Text(
                                "Check Gmail Sent and the web outbox before you try again. This app will not send another copy."
                            )
                            .foregroundStyle(.orange)
                        }
                        if draft.status == .draft {
                            Text("Open Drafts in the web app to edit this message.")
                        }
                        HStack {
                            if draft.canEdit {
                                Button("Edit") { editing = draft.mail }
                            }
                            if draft.status == .waiting || draft.status == .queued {
                                Button("Undo Send") { Task { await box.undoSend(draft) } }
                            }
                            if draft.canEdit || [.draft, .uncertain, .failed].contains(draft.status) {
                                Button(draft.canEdit ? "Discard" : "Remove from List", role: .destructive) {
                                    remove = draft
                                }
                            }
                        }
                        .buttonStyle(.bordered)
                    }.padding(.vertical, 6)
                }
            }
            .navigationTitle("Drafts & Outbox")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .confirmationDialog(
                "Remove the local copy?",
                isPresented: Binding(get: { remove != nil }, set: { if !$0 { remove = nil } }),
                titleVisibility: .visible, presenting: remove
            ) { item in
                Button("Remove", role: .destructive) { Task { await box.discardDraft(item) } }
            }
            .sheet(item: $editing) { mail in ComposerView(mail: mail) }
        }
        .panelSize()
    }
}
