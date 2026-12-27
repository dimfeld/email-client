import SwiftUI

struct ImportanceRulesView: View {
    let account: String
    var source: TodoSource?
    @Environment(Mailbox.self) private var box
    @State private var result: ImportanceRules?
    @State private var kind = RuleKind.sender
    @State private var pattern = ""
    @State private var level = ImportanceLevel.important
    @State private var removing: ImportanceRule?
    @State private var busy = false
    @State private var requestID: UUID?
    @State private var issue: String?
    @State private var status: String?

    var body: some View {
        Form {
            Section {
                Text(account).textSelection(.enabled)
                if busy || (result == nil && issue == nil && !box.state.info.workOffline) {
                    ProgressView()
                } else if box.state.info.workOffline {
                    Label("Turn off Work Offline to manage rules.", systemImage: "wifi.slash")
                } else if let issue {
                    Text(issue).foregroundStyle(.red)
                } else if let status {
                    Label(status, systemImage: "checkmark.circle")
                }
            } footer: {
                Text(
                    "These rules set the importance of new mail in this account. A sender rule takes priority over a domain rule. A domain rule takes priority over a subject rule."
                )
            }
            if let result {
                editor
                Section("Saved Rules") {
                    if result.rules.isEmpty {
                        Text("No rules for this account.").foregroundStyle(.secondary)
                    }
                    ForEach(result.rules) { rule in
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(rule.pattern).textSelection(.enabled)
                                Text("\(rule.kind.title) · \(rule.importance.rawValue.capitalized)")
                                    .font(.callout).foregroundStyle(.secondary)
                                if rule.id == result.matched {
                                    Label("Matches this message", systemImage: "checkmark.circle")
                                        .font(.caption).foregroundStyle(.tint)
                                }
                            }
                            Spacer()
                            Button("Remove", systemImage: "trash", role: .destructive) {
                                removing = rule
                            }
                            .labelStyle(.iconOnly).buttonStyle(.borderless)
                            .accessibilityLabel("Remove rule for \(rule.pattern)")
                        }
                    }
                }
            }
        }
        .disabled(busy || box.state.info.workOffline)
        .formStyle(.grouped)
        .navigationTitle("Importance Rules")
        .toolbar {
            ToolbarItem {
                Button("Refresh Rules", systemImage: "arrow.clockwise") {
                    Task { await update(.list) }
                }.disabled(busy || box.state.info.workOffline)
            }
        }
        .task(id: box.importanceRevision) { await update(.list, automatic: true) }
        .confirmationDialog(
            "Remove this importance rule?",
            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
            titleVisibility: .visible, presenting: removing
        ) { rule in
            Button("Remove", role: .destructive) { Task { await update(.remove, rule: rule) } }
        } message: { rule in
            Text("\(account) · \(rule.pattern)")
        }
    }

    private var editor: some View {
        Section("Add or Update a Rule") {
            Picker(
                "Type",
                selection: Binding(
                    get: { kind },
                    set: { next in
                        kind = next
                        pattern = result?.suggestions?.pattern(for: next) ?? ""
                    }
                )
            ) {
                ForEach(RuleKind.allCases, id: \.self) { type in Text(type.title) }
            }
            TextField(kind.title, text: $pattern)
                .autocorrectionDisabled()
                #if os(iOS)
                    .textInputAutocapitalization(.never)
                #endif
            if kind == .subject {
                Text("Use a regular expression. Matching ignores letter case.")
                    .font(.caption).foregroundStyle(.secondary)
            } else if kind == .domain {
                Text("This also includes subdomains.").font(.caption).foregroundStyle(.secondary)
            }
            Picker("Importance", selection: $level) {
                ForEach(ImportanceLevel.allCases, id: \.self) { value in Text(value.rawValue.capitalized) }
            }
            Button("Save Rule") {
                let rule = ImportanceRule(kind: kind, pattern: pattern, importance: level)
                Task { await update(.save, rule: rule) }
            }
            .disabled(pattern.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    private func update(
        _ action: ImportanceRequest.Action, rule: ImportanceRule? = nil, automatic: Bool = false
    ) async {
        guard !busy, !box.state.info.workOffline else { return }
        // A background read must keep the field in focus and yield to a later edit.
        let id = UUID()
        requestID = id
        if !automatic {
            busy = true
            status = nil
        }
        defer { if !automatic { busy = false } }
        if !automatic || result == nil { issue = nil }
        do {
            let response = try await box.importance(action, account: account, source: source, rule: rule)
            guard requestID == id else { return }
            if result == nil, let suggestions = response.suggestions {
                kind = suggestions.initialKind
                pattern = suggestions.pattern(for: kind)
                level = suggestions.importance
            }
            result = response
            switch action {
            case .save: status = "Rule saved."
            case .remove: status = "Rule removed."
            case .list: break
            }
        } catch is CancellationError {
        } catch {
            if requestID == id && (!automatic || result == nil) { issue = error.localizedDescription }
        }
    }
}

struct ClassificationDetails: View {
    let message: Message
    @Environment(Mailbox.self) private var box

    var body: some View {
        let category = box.state.info.categories.first { $0.id == message.category }
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 6) {
                if message.classificationFailed {
                    Text("Classification failed. This message needs another attempt.")
                } else if message.category == nil {
                    Text("Classification is pending.")
                }
                value("Category confidence", Message.probability(message.categoryConfidence))
                value("Importance confidence", Message.probability(message.importanceConfidence))
                value(
                    "Action item",
                    Message.probability(
                        message.actionItemProbability, answer: message.hasActionItem))
                value(
                    "Reminder",
                    Message.probability(
                        message.reminderProbability, answer: message.hasReminder))
                if message.category != nil, message.categoryConfidence == nil,
                    message.importanceConfidence == nil, message.actionItemProbability == nil,
                    message.reminderProbability == nil
                {
                    Text("No probabilities are available for this message.")
                }
            }.font(.callout).frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 6)
        } label: {
            HStack {
                if let level = message.importance {
                    Label(
                        level.capitalized,
                        systemImage: level == "important" ? "exclamationmark.circle.fill" : "circle.fill"
                    )
                    .foregroundStyle(level == "important" ? Color.accentColor : Color.secondary)
                }
                Text(
                    category?.name ?? message.category
                        ?? (message.classificationFailed ? "Classification failed" : "Needs classification")
                )
                .foregroundStyle(.secondary)
            }.font(.caption.weight(.medium))
        }
        .accessibilityHint("Show classification details")
    }

    @ViewBuilder
    private func value(_ title: String, _ detail: String?) -> some View {
        if let detail { LabeledContent(title, value: detail) }
    }
}
