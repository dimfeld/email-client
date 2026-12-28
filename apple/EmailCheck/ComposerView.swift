import QuickLook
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
    @State private var editor = MessageEditor()
    @State private var preview: URL?
    @FocusState private var focused: Field?
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(Mailbox.self) private var box
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    private enum Field { case to, cc, bcc, subject }

    init(mail: OutgoingMail) {
        _mail = State(initialValue: mail)
        _showCopies = State(initialValue: !mail.cc.isEmpty || !mail.bcc.isEmpty)
    }

    private var title: String {
        switch mail.mode {
        case .new: "New Message"
        case .reply: "Reply"
        case .replyAll: "Reply All"
        case .forward: "Forward"
        }
    }

    private func suggestions(for addresses: String) -> [String] {
        let typed = addresses.components(separatedBy: ",").last?.trimmingCharacters(in: .whitespaces) ?? ""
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
        var lines: [String] = []
        for (label, addresses) in [("To", mail.to), ("Cc", mail.cc), ("Bcc", mail.bcc)] {
            let value = addresses.trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty { lines.append("\(label)  \(value)") }
        }
        if let files = mail.files, !files.isEmpty {
            let size = Int64(files.reduce(0) { $0 + $1.size })
            let total = ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
            lines.append("\(files.count) \(files.count == 1 ? "file" : "files") · \(total)")
        }
        if mail.mode == .forward && mail.version == nil {
            lines.append("The server includes the original attachments.")
        }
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
                    Text(saveLabel).font(.callout).foregroundStyle(.secondary)
                        .multilineTextAlignment(.trailing)
                    Menu {
                        Button("Save to Server", systemImage: "icloud.and.arrow.up") { share() }
                            .disabled(box.offline || (mail.version == nil && mail.isEmpty))
                        if mail.version != nil {
                            Button("Close and Keep Edits on Device") { close(send: false, localOnly: true) }
                        }
                    } label: {
                        Image(systemName: "icloud.and.arrow.up").mailTapTarget()
                    }
                    .menuStyle(.borderlessButton).fixedSize()
                    .accessibilityLabel("Save Options").help("Save Options")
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
                        .help("Attach Files (⇧⌘A)")
                        .keyboardShortcut("a", modifiers: [.command, .shift])
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .textFieldStyle(.plain)
            .navigationTitle(title)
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
                        .help("Review and Send (⌘Return)")
                        .disabled(!mail.hasRecipient || mail.account.isEmpty || !editor.ready)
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
                mail.version == nil ? "Discard this local draft?" : "Remove this draft?",
                isPresented: $confirmDiscard, titleVisibility: .visible
            ) {
                if let version = mail.version {
                    Button("Discard on Server and Device", role: .destructive) { discard(version) }
                        .disabled(box.offline)
                }
                Button(mail.version == nil ? "Discard" : "Discard Local Edits Only", role: .destructive) {
                    discard(nil)
                }
            }
            .quickLookPreview($preview)
            .onChange(of: preview) { old, value in
                if value == nil, let old {
                    try? FileManager.default.removeItem(at: old.deletingLastPathComponent())
                }
            }
            .issueAlert($issue)
        }
        .interactiveDismissDisabled()
        .panelSize(width: 650, height: 600)
        .onAppear {
            if mail.to.isEmpty {
                focused = .to
            } else if mail.mode == .new && mail.subject.isEmpty {
                focused = .subject
            }
        }
        .onChange(of: editor.ready) { _, ready in
            if ready && focused == nil && !mail.to.isEmpty { editor.focus() }
        }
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

    private var sender: some View {
        Text(mail.account)
            .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
            .truncationMode(.middle)
    }

    @ViewBuilder private var fromAddress: some View {
        if mail.mode == .new && box.state.info.accounts.count > 1 {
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
                    sender
                    #if os(iOS)
                        Image(systemName: "chevron.up.chevron.down").font(.caption)
                    #endif
                }
            }
            .accessibilityLabel("From")
            .accessibilityValue(mail.account)
            .menuStyle(.borderlessButton)
            .help("Send from another account")
        } else {
            sender.textSelection(.enabled).accessibilityLabel("From \(mail.account)")
        }
    }

    private func fieldLabel(_ label: String) -> some View {
        Text(label)
            .foregroundStyle(.secondary)
            .fixedSize()
            #if os(macOS)
                .frame(width: 56, alignment: .leading)
            #endif
    }

    private var messageFields: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                if !typeSize.isAccessibilitySize { fieldLabel("From") }
                fromAddress.layoutPriority(1)
                Spacer(minLength: 0)
                Button {
                    showCopies.toggle()
                } label: {
                    #if os(macOS)
                        Text(showCopies ? "Hide Cc/Bcc" : "Show Cc/Bcc")
                    #else
                        Text("Cc/Bcc").mailTapTarget()
                    #endif
                }
                .accessibilityValue(showCopies ? "Shown" : "Hidden")
                .buttonStyle(.borderless)
                .fixedSize()
            }
            Divider()
            recipient("To", value: $mail.to, field: .to, next: showCopies ? .cc : .subject)
            if showCopies {
                Divider()
                recipient("Cc", value: $mail.cc, field: .cc, next: .bcc)
                Divider()
                recipient("Bcc", value: $mail.bcc, field: .bcc, next: .subject)
            }
            Divider()
            HStack {
                #if os(macOS)
                    fieldLabel("Subject")
                #endif
                TextField(
                    "Subject", text: $mail.subject, prompt: Text("Add a subject").foregroundColor(.secondary)
                )
                .font(mail.subject.isEmpty ? .body : .headline)
                .focused($focused, equals: .subject)
                .onSubmit {
                    focused = nil
                    editor.focus()
                }
                .accessibilityLabel("Subject")
                .accessibilityIdentifier("subject")
            }
            Divider()
            if let files = mail.files, !files.isEmpty {
                FileStrip(files: files, open: openFile) { id in
                    mail.files?.removeAll { $0.id == id }
                    Task { await autosave() }
                }
            }
            if mail.mode == .forward && mail.version == nil {
                Label("The server includes the original attachments.", systemImage: "paperclip")
                    .font(.caption).foregroundStyle(.secondary)
            }
            RichMessageEditor(editor: editor, mail: $mail)
        }
    }

    @ViewBuilder private func recipient(
        _ label: String, value: Binding<String>, field: Field, next: Field
    ) -> some View {
        HStack {
            fieldLabel(label)
            TextField("Address", text: value)
                .autocorrectionDisabled()
                #if os(iOS)
                    .keyboardType(.emailAddress)
                    .textInputAutocapitalization(.never)
                #endif
                .accessibilityLabel(label)
                .accessibilityIdentifier("address." + label)
                .focused($focused, equals: field)
                .onSubmit { focused = next }
        }
        if focused == field {
            ForEach(suggestions(for: value.wrappedValue), id: \.self) { email in
                Button {
                    var addresses = value.wrappedValue.components(separatedBy: ",")
                    addresses[addresses.count - 1] = (addresses.count > 1 ? " " : "") + email
                    value.wrappedValue = addresses.joined(separator: ",")
                    focused = next
                } label: {
                    HStack {
                        #if os(macOS)
                            fieldLabel(label).hidden()
                        #endif
                        Text(email).lineLimit(1).truncationMode(.middle).mailTapTarget()
                    }
                }
                .buttonStyle(.plain).foregroundStyle(Color.accentColor)
            }
        }
    }

    fileprivate nonisolated static func readFiles(_ urls: [URL], existing: [OutgoingFile]) async throws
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

    private var saveLabel: String {
        if mail.version != nil && saved {
            let local = box.state.drafts.first { $0.id == mail.id }
            if local?.hasLocalEdits == false { return "Saved on server" }
            return box.offline ? "Edits on device" : "Save to server on close"
        }
        return saved ? "Saved on device" : mail.version == nil ? "Local draft" : "Shared draft"
    }

    private func openFile(_ file: OutgoingFile) {
        Task {
            do {
                let bytes = try await box.draftFile(file, in: mail)
                preview = try AppSession.preview(bytes, filename: file.filename)
            } catch { issue = error.localizedDescription }
        }
    }

    private func discard(_ version: Int?) {
        closing = true
        Task {
            do {
                if let version {
                    try await box.discardSharedDraft(mail.id, version: version)
                } else if let existing = box.state.drafts.first(where: { $0.id == mail.id }) {
                    await box.discardDraft(existing)
                }
                dismiss()
            } catch {
                issue = error.localizedDescription
                closing = false
            }
        }
    }

    private func share() {
        closing = true
        Task {
            defer { closing = false }
            do {
                try await editor.flush()
                mail = try await box.shareDraft(mail)
                saved = true
            } catch { issue = error.localizedDescription }
        }
    }

    private func close(send: Bool, localOnly: Bool = false) {
        guard !closing else { return }
        closing = true
        Task {
            do {
                try await editor.flush()
                if mail.version != nil && !send && !box.offline && !localOnly {
                    mail = try await box.shareDraft(mail)
                } else if !mail.isEmpty || box.state.drafts.contains(where: { $0.id == mail.id }) {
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
    let open: (OutgoingFile) -> Void
    let remove: (UUID) -> Void

    var body: some View {
        ScrollView(.horizontal) {
            HStack {
                ForEach(files) { file in
                    HStack(spacing: 9) {
                        Button {
                            open(file)
                        } label: {
                            HStack {
                                Image(systemName: file.onServer == true ? "icloud" : "doc")
                                    .foregroundStyle(Color.accentColor)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(file.filename).lineLimit(1).truncationMode(.middle)
                                    Text(
                                        ByteCountFormatter.string(
                                            fromByteCount: Int64(file.size), countStyle: .file)
                                    )
                                    .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                        .help("Preview \(file.filename)")
                        .frame(maxWidth: 168, alignment: .leading)
                        Button {
                            remove(file.id)
                        } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                                .mailTapTarget()
                                .frame(minWidth: 22, minHeight: 24).contentShape(Rectangle())
                        }
                        .accessibilityLabel("Remove \(file.filename)")
                        .help("Remove \(file.filename)")
                        .buttonStyle(.plain)
                    }
                    .font(.callout)
                    .padding(.leading, 10)
                    .padding(.trailing, 3)
                    .padding(.vertical, 3)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 9))
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

#if os(iOS)
    struct InlineReplyView: View {
        @State private var mail: OutgoingMail
        let thread: ThreadID
        @State private var closing = false
        @State private var confirmSend = false
        @State private var issue: String?
        @State private var editor = MessageEditor()
        @State private var showFormatting = false
        @State private var showRecipients = false
        @State private var choosingFiles = false
        @State private var importing = false
        @State private var preview: URL?
        @Environment(Mailbox.self) private var box
        @Environment(MailNavigation.self) private var nav
        @Environment(\.scenePhase) private var scenePhase

        init(mail: OutgoingMail, thread: ThreadID) {
            _mail = State(initialValue: mail)
            self.thread = thread
        }

        private var hasContent: Bool {
            !mail.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || mail.html?.localizedCaseInsensitiveContains("<img") == true
                || !(mail.files ?? []).isEmpty
        }

        private var recipients: String {
            [mail.to, mail.cc].filter { !$0.isEmpty }.joined(separator: ", ")
        }

        var body: some View {
            VStack(alignment: .leading, spacing: 4) {
                Divider()
                HStack {
                    Button {
                        showRecipients.toggle()
                    } label: {
                        Label(
                            recipients.isEmpty ? "Add Recipients" : recipients,
                            systemImage: mail.mode == .replyAll
                                ? "arrowshape.turn.up.left.2" : "arrowshape.turn.up.left"
                        )
                        .font(.subheadline)
                        .lineLimit(1)
                        .mailTapTarget()
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Edit recipients")
                    Spacer()
                    Button("Expand Reply", systemImage: "arrow.up.left.and.arrow.down.right") {
                        finish(.expand)
                    }
                    .labelStyle(.iconOnly)
                    .mailTapTarget()
                }

                if showRecipients {
                    HStack {
                        recipient("To", text: $mail.to)
                        recipient("Cc", text: $mail.cc)
                    }
                    recipient("Bcc", text: $mail.bcc)
                }
                if let files = mail.files, !files.isEmpty {
                    FileStrip(files: files, open: openFile) { id in
                        mail.files?.removeAll { $0.id == id }
                    }
                }
                RichMessageEditor(
                    editor: editor, mail: $mail, compact: true, showsFormatting: showFormatting
                )
                .background(.background, in: RoundedRectangle(cornerRadius: 8))

                if let issue {
                    Text(issue).font(.callout).foregroundStyle(.secondary)
                }

                HStack {
                    Button("Attach Files", systemImage: "paperclip") { choosingFiles = true }
                        .labelStyle(.iconOnly)
                        .mailTapTarget()
                    Button("Formatting", systemImage: "textformat") { showFormatting.toggle() }
                        .labelStyle(.iconOnly)
                        .mailTapTarget()
                        .accessibilityAddTraits(showFormatting ? .isSelected : [])
                    Spacer()
                    Button("Save and Close", systemImage: "xmark") { finish(.close) }
                        .labelStyle(.iconOnly)
                        .mailTapTarget()
                    Button("Send", systemImage: "paperplane.fill") { confirmSend = true }
                        .buttonStyle(.borderedProminent)
                        .disabled(!hasContent || !mail.hasRecipient || !editor.ready)
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 8)
            .background(.regularMaterial)
            .disabled(closing || importing)
            .onChange(of: editor.ready) { _, ready in
                if ready { editor.focus() }
            }
            .fileImporter(
                isPresented: $choosingFiles, allowedContentTypes: [.item], allowsMultipleSelection: true
            ) { result in
                importing = true
                Task {
                    defer { importing = false }
                    do {
                        let previous = mail.files ?? []
                        let added = try await ComposerView.readFiles(result.get(), existing: previous)
                        mail.files = previous + added
                        await saveDraft()
                    } catch { issue = error.localizedDescription }
                }
            }
            .quickLookPreview($preview)
            .onChange(of: preview) { old, value in
                if value == nil, let old { try? FileManager.default.removeItem(at: old.deletingLastPathComponent()) }
            }
            .onChange(of: mail) {
                if nav.inlineReplies[thread]?.id == mail.id { nav.inlineReplies[thread] = mail }
            }
            .task(id: mail) {
                do {
                    try await Task.sleep(for: .milliseconds(700))
                    await saveDraft()
                } catch is CancellationError {
                } catch {
                    issue = error.localizedDescription
                }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .inactive { Task { await saveDraft() } }
            }
            .onDisappear {
                if !closing { Task { await saveDraft() } }
            }
            .confirmationDialog(
                "Send from \(mail.account)?", isPresented: $confirmSend, titleVisibility: .visible
            ) {
                Button(box.offline ? "Send When Online" : "Send") { finish(.send) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text([
                    "To  \(mail.to)",
                    mail.cc.isEmpty ? nil : "Cc  \(mail.cc)",
                    mail.bcc.isEmpty ? nil : "Bcc  \(mail.bcc)",
                    "You have 10 seconds to undo after the server queues it.",
                ].compactMap { $0 }.joined(separator: "\n"))
            }
        }

        private func recipient(_ label: String, text: Binding<String>) -> some View {
            TextField(label, text: text)
                .accessibilityLabel(label)
                .keyboardType(.emailAddress)
                .textContentType(.emailAddress)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .textFieldStyle(.roundedBorder)
        }

        private func openFile(_ file: OutgoingFile) {
            Task {
                do {
                    let bytes = try await box.draftFile(file, in: mail)
                    preview = try AppSession.preview(bytes, filename: file.filename)
                } catch { issue = error.localizedDescription }
            }
        }

        private enum Action { case close, expand, send }

        private func saveDraft() async {
            guard !closing, hasContent || box.state.drafts.contains(where: { $0.id == mail.id }) else { return }
            do {
                try await box.save(mail, send: false)
            } catch {
                if !closing && !Task.isCancelled { issue = error.localizedDescription }
            }
        }

        private func finish(_ action: Action) {
            guard !closing else { return }
            closing = true
            Task {
                do {
                    try await editor.flush()
                    if action == .send || hasContent || box.state.drafts.contains(where: { $0.id == mail.id }) {
                        try await box.save(mail, send: action == .send)
                    }
                    if nav.inlineReplies[thread]?.id == mail.id {
                        nav.inlineReplies.removeValue(forKey: thread)
                    }
                    if action == .expand { nav.panel = .compose(mail) }
                } catch {
                    issue = error.localizedDescription
                    closing = false
                }
            }
        }
    }
#endif
