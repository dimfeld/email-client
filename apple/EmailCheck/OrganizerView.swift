import SwiftUI

struct OrganizerList: View {
    let kind: Organizer
    let compact: Bool
    @Environment(Mailbox.self) private var box
    @Environment(MailNavigation.self) private var nav

    var body: some View {
        Group {
            if let library = box.state.library {
                switch kind {
                case .todos:
                    TodoList(library: library, browser: nav.todos)
                case .notes:
                    NotesList(library: library, browser: nav.notes)
                case .contacts:
                    ContactsList(library: library, compact: compact)
                case .calendar:
                    if compact {
                        CalendarBoard(library: library, calendar: nav.calendar, compact: true)
                    } else {
                        CalendarNavigator(library: library, calendar: nav.calendar)
                    }
                }
            } else if box.syncing {
                ProgressView("Loading \(kind.rawValue)")
            } else {
                ContentUnavailableView(
                    "No Saved Data", systemImage: kind.symbol,
                    description: Text("Connect to the server to download your organizer."))
            }
        }
        .navigationTitle(kind.rawValue)
        #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                if (kind == .notes && (compact || nav.notes.selected == nil))
                    || (kind == .todos && (compact || nav.todos.selected == nil)) { ChatButton() }
                if (kind == .calendar || kind == .contacts) && box.state.info.accounts.count > 1 {
                    AccountMenu().labelStyle(.iconOnly)
                }
                Button("Refresh", systemImage: "arrow.clockwise") {
                    Task { await box.refresh() }
                }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(box.busy || box.state.info.workOffline)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { SyncBar() }
    }
}

struct OrganizerDetail: View {
    let kind: Organizer
    let compact: Bool
    @Environment(Mailbox.self) private var box
    @Environment(MailNavigation.self) private var nav

    var body: some View {
        Group {
            if let library = box.state.library {
                switch kind {
                case .notes:
                    if let editor = nav.notes.selection(in: library) {
                        NoteDetail(library: library, browser: nav.notes, editor: editor)
                            .id(ObjectIdentifier(editor))
                    } else {
                        ContentUnavailableView(
                            "Select a Note", systemImage: kind.symbol,
                            description: Text("Choose a note or create a new one."))
                    }
                case .todos:
                    if let editor = nav.todos.selection(in: library) {
                        TodoDetail(library: library, browser: nav.todos, editor: editor)
                            .id(ObjectIdentifier(editor))
                    } else {
                        ContentUnavailableView(
                            "Select a To-do", systemImage: kind.symbol,
                            description: Text("Choose a to-do to edit its details or set a reminder."))
                    }
                case .contacts:
                    if let person = library.contacts.first(where: {
                        $0.id == nav.contactID && (nav.account == nil || $0.accountEmail == nav.account)
                    }) {
                        ContactDetail(person: person).id(person.id)
                    } else {
                        ContentUnavailableView("Select a Contact", systemImage: kind.symbol)
                    }
                case .calendar:
                    if compact {
                        if let event = nav.calendar.selected {
                            CalendarEventDetail(event: event, calendar: nav.calendar, compact: true)
                                .id(event.id)
                        }
                    } else {
                        CalendarBoard(library: library, calendar: nav.calendar, compact: false)
                    }
                }
            } else {
                ContentUnavailableView(kind.rawValue, systemImage: kind.symbol)
            }
        }
        #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
        #endif
    }
}

struct OrganizerSearch: View {
    let prompt: String
    @Binding var text: String
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 7) {
            Button("Search", systemImage: "magnifyingglass") { focused = true }
                .keyboardShortcut("f", modifiers: .command)
                .foregroundStyle(focused ? Color.accentColor : Color.secondary)
                .help("\(prompt) (⌘F)")
            TextField(prompt, text: $text)
                .textFieldStyle(.plain)
                .autocorrectionDisabled()
                .focused($focused)
                #if os(iOS)
                    .textInputAutocapitalization(.never)
                #else
                    .onExitCommand {
                        text = ""
                        focused = false
                    }
                #endif
            if !text.isEmpty {
                Button("Clear Search", systemImage: "xmark.circle.fill") {
                    text = ""
                    focused = true
                }
                .foregroundStyle(.secondary)
                .help("Clear Search")
            }
        }
        .searchFieldStyle(focused: focused)
    }
}

struct OrganizerEmpty: View {
    let kind: Organizer
    let search: String

    var body: some View {
        if search.isEmpty {
            ContentUnavailableView("No \(kind.rawValue)", systemImage: kind.symbol)
        } else {
            ContentUnavailableView.search(text: search)
        }
    }
}
