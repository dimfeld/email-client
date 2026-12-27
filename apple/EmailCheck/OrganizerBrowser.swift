import SwiftUI

// The browser belongs to the window. A pending save or conflict stays available
// when the user switches to a different item or mailbox.
@MainActor @Observable
final class ItemBrowser<Item: OrganizerItem> {
    var selected: Int?
    var filter: OrganizerFilter = .all
    var search = ""
    var showCompleted = false
    var quickTitle = ""
    @ObservationIgnored private var editors: [Int: OrganizerEditor<Item>] = [:]

    func open(_ id: Int) {
        search = ""
        filter = .all
        selected = id
    }

    func selectFilter(_ newFilter: OrganizerFilter) {
        guard filter != newFilter else { return }
        selected = nil
        filter = newFilter
    }

    func editor(for item: Item) -> OrganizerEditor<Item> {
        if let current = editors[item.id], !current.removed,
            current.original.createdAt == item.createdAt || current.needsAttention
        {
            return current
        }
        let editor = OrganizerEditor(item)
        editors[item.id] = editor
        return editor
    }

    func selection(in library: Library) -> OrganizerEditor<Item>? {
        guard let selected else { return nil }
        if let item = Item.items(in: library).first(where: { $0.id == selected }) {
            return editor(for: item)
        }
        if let editor = editors[selected], !editor.removed, editor.needsAttention { return editor }
        return nil
    }

    func close(_ editor: OrganizerEditor<Item>) {
        let id = editor.original.id
        if selected == id { selected = nil }
        editors[id] = nil
    }

}

struct ItemListHeader<Item: OrganizerItem>: View {
    let library: Library
    let kind: Organizer
    @Bindable var browser: ItemBrowser<Item>
    let counts: [OrganizerFilter: Int]
    @Environment(Mailbox.self) private var box
    @State private var edit: CategoryEdit?
    @State private var name = ""
    @State private var deleting: OrganizerCategory?
    @State private var saving = false
    @FocusState private var focused: Bool

    private enum CategoryEdit {
        case new
        case rename(OrganizerCategory)
    }

    private var selectedCategory: OrganizerCategory? {
        library.categories.first { $0.id == browser.filter.categoryId }
    }

    var body: some View {
        VStack(spacing: 10) {
            OrganizerSearch(prompt: kind == .notes ? "Search notes" : "Search to-dos", text: $browser.search)
            HStack {
                Menu {
                    filter(.all)
                    if kind == .todos { filter(.scheduled) }
                    Divider()
                    ForEach(library.categories) { category in filter(.category(category.id)) }
                    filter(.category(nil))
                } label: {
                    Label(
                        browser.filter.name(library.categories),
                        systemImage: "line.3.horizontal.decrease.circle"
                    )
                    .font(.headline).lineLimit(1)
                }
                .menuStyle(.borderlessButton)
                .accessibilityLabel("Filter \(kind.rawValue)")
                .help("Filter \(kind.rawValue)")
                .accessibilityValue(browser.filter.name(library.categories))
                .fixedSize(horizontal: false, vertical: true)
                Spacer()
                let count = counts[browser.filter, default: 0]
                let label =
                    kind == .notes
                    ? (count == 1 ? "1 note" : "\(count) notes")
                    : (count == 1 ? "1 open to-do" : "\(count) open to-dos")
                ViewThatFits(in: .horizontal) {
                    Text(label).fixedSize()
                    Text("\(count)")
                }
                .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                .accessibilityLabel(label)
                Menu {
                    Button("New Category", systemImage: "folder.badge.plus") {
                        edit = .new
                        name = ""
                        focused = true
                    }
                    if let selectedCategory {
                        Button("Rename Category", systemImage: "pencil") {
                            edit = .rename(selectedCategory)
                            name = selectedCategory.name
                            focused = true
                        }
                        Button("Delete Category", systemImage: "trash", role: .destructive) {
                            deleting = selectedCategory
                        }
                    }
                } label: {
                    Label("Manage Categories", systemImage: "ellipsis.circle").mailTapTarget()
                }
                .menuStyle(.borderlessButton).fixedSize().labelStyle(.iconOnly)
                .menuIndicator(.hidden)
                .help("Manage Categories")
                .disabled(saving || box.state.info.workOffline)
            }
            if edit != nil {
                HStack {
                    TextField("Category name", text: $name)
                        .textFieldStyle(.roundedBorder)
                        .focused($focused)
                        .onSubmit { save() }
                    Button("Save", action: save)
                        .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button("Cancel") { edit = nil }.keyboardShortcut(.cancelAction)
                }
                .disabled(saving)
            }
        }
        .padding(.horizontal, 12).padding(.top, 12)
        .onChange(of: library.categories, initial: true) {
            if browser.filter.categoryId != nil && selectedCategory == nil { browser.selectFilter(.all) }
        }
        .confirmationDialog(
            "Delete “\(deleting?.name ?? "")”?",
            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
            titleVisibility: .visible, presenting: deleting
        ) { category in
            Button("Delete Category", role: .destructive) {
                perform(.deleteCategory(category), select: .all)
            }
        } message: { _ in
            Text("The notes and to-dos will stay in Uncategorized.")
        }
    }

    private func filter(_ selection: OrganizerFilter) -> some View {
        Button {
            edit = nil
            browser.selectFilter(selection)
        } label: {
            let title = "\(selection.name(library.categories)) (\(counts[selection, default: 0]))"
            if selection == browser.filter { Label(title, systemImage: "checkmark") } else { Text(title) }
        }
    }

    private func save() {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        switch edit {
        case .new: perform(.createCategory(name))
        case .rename(let category): perform(.renameCategory(category, name))
        case nil: break
        }
    }

    private func perform(_ change: OrganizerChange, select: OrganizerFilter? = nil) {
        guard !saving else { return }
        saving = true
        Task {
            defer { saving = false }
            do {
                let id = try await box.editOrganizer(change)
                edit = nil
                browser.selectFilter(select ?? .category(id))
            } catch { box.alert = error.localizedDescription }
        }
    }
}

struct OrganizerSearchTask: Equatable {
    let query: String
    let version: String
}

struct OrganizerResults<Item: OrganizerItem, Content: View>: View {
    let library: Library
    let browser: ItemBrowser<Item>
    @ViewBuilder let content: ([Item]) -> Content
    @Environment(Mailbox.self) private var box
    @State private var results = OrganizerMatches()

    var body: some View {
        let search = browser.search.trimmingCharacters(in: .whitespacesAndNewlines)
        let items = Item.items(in: library)
        let matches = Item.self == Note.self ? results.notes : results.todos
        let byID = search.isEmpty ? [:] : Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        content(search.isEmpty ? items : matches.compactMap { byID[$0] })
            .task(id: OrganizerSearchTask(query: search, version: library.version)) {
                guard !search.isEmpty else { return }
                do {
                    try await Task.sleep(for: .milliseconds(120))
                    let hits = try await box.cache.searchOrganizer(search)
                    try Task.checkCancellation()
                    results = hits
                } catch {
                    if !Task.isCancelled { box.alert = error.localizedDescription }
                }
            }
    }
}
