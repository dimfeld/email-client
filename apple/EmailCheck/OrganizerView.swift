import SwiftUI

struct OrganizerView: View {
    let kind: Organizer
    let account: String?
    @Environment(Mailbox.self) private var box
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    @State private var mail: OutgoingMail?

    private func matches(_ text: String) -> Bool {
        search.isEmpty || text.localizedCaseInsensitiveContains(search)
    }

    var body: some View {
        NavigationStack {
            Group {
                if let library = box.state.library {
                    switch kind {
                    case .calendar: Agenda(library: library, account: account)
                    case .contacts: contacts(library).searchable(text: $search, prompt: "Search contacts")
                    case .notes: notes(library).searchable(text: $search, prompt: "Search notes")
                    case .todos: todos(library).searchable(text: $search, prompt: "Search to-dos")
                    }
                } else {
                    ContentUnavailableView(
                        "No Saved Data", systemImage: kind.symbol,
                        description: Text("Connect to the server to download your organizer."))
                }
            }
            .navigationTitle(kind.rawValue)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .sheet(item: $mail) { ComposerView(mail: $0) }
        .panelSize()
    }

    private func contacts(_ library: Library) -> some View {
        let visible = library.contacts.filter { person in
            (account == nil || account == person.accountEmail)
                && matches(
                    ([person.name, person.organization ?? ""] + person.emails + person.phones).joined(
                        separator: " "))
        }
        return List(visible) { contact in
            NavigationLink {
                Form {
                    Section {
                        if let company = contact.organization { Text(company) }
                        ForEach(contact.emails, id: \.self) { address in
                            Button {
                                mail = OutgoingMail(account: contact.accountEmail, to: address)
                            } label: {
                                Label(address, systemImage: "envelope")
                            }
                        }
                        ForEach(contact.phones, id: \.self) { phone in
                            Label(phone, systemImage: "phone").textSelection(.enabled)
                        }
                    } footer: {
                        Text(contact.accountEmail)
                    }
                }
                .formStyle(.grouped)
                .navigationTitle(contact.name)
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(contact.name).font(.headline)
                    if let address = contact.emails.first, address != contact.name {
                        Text(address).foregroundStyle(.secondary)
                    }
                }.padding(.vertical, 4)
            }
        }
        .overlay { if visible.isEmpty { ContentUnavailableView("No Contacts", systemImage: kind.symbol) } }
    }

    private func notes(_ library: Library) -> some View {
        let visible = library.notes.filter { matches($0.title + " " + $0.body) }
        return List(visible) { note in
            NavigationLink {
                ScrollView {
                    VStack(alignment: .leading, spacing: 15) {
                        if !note.title.isEmpty { Text(note.title).font(.title2.bold()) }
                        Text(note.body).lineSpacing(4)
                    }
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding()
                }
            } label: {
                VStack(alignment: .leading, spacing: 5) {
                    Text(note.title.isEmpty ? "Untitled Note" : note.title).font(.headline).lineLimit(1)
                    Text(note.body).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                    category(note.categoryId, library: library)
                }.padding(.vertical, 5)
            }
        }
        .overlay { if visible.isEmpty { ContentUnavailableView("No Notes", systemImage: kind.symbol) } }
    }

    private func todos(_ library: Library) -> some View {
        let visible = library.todos.filter { matches($0.title + " " + $0.description) }
        return List {
            ForEach([false, true], id: \.self) { completed in
                let group = visible.filter { ($0.completedAt != nil) == completed }
                if !group.isEmpty {
                    Section(completed ? "Completed" : "Open") {
                        ForEach(group) { item in
                            Label {
                                VStack(alignment: .leading, spacing: 6) {
                                    Text(item.title).font(.headline).strikethrough(completed)
                                    if !item.description.isEmpty { Text(item.description).font(.callout) }
                                    if let date = item.dueDate {
                                        Text(date + " " + (item.dueTime ?? "")).foregroundStyle(.secondary)
                                    }
                                    category(item.categoryId, library: library)
                                }.padding(.vertical, 4).textSelection(.enabled)
                            } icon: {
                                Image(systemName: completed ? "checkmark.circle.fill" : "circle")
                            }
                        }
                    }
                }
            }
        }
        .overlay { if visible.isEmpty { ContentUnavailableView("No To-dos", systemImage: kind.symbol) } }
    }

    @ViewBuilder private func category(_ id: Int?, library: Library) -> some View {
        if let name = library.categories.first(where: { $0.id == id })?.name {
            Text(name).font(.caption.weight(.medium)).foregroundStyle(Color.accentColor)
        }
    }
}

private struct Agenda: View {
    let library: Library
    let account: String?
    @State private var day = Date()

    private var entries: [CalendarEntry] {
        let calendars = Set(library.calendars.filter(\.selected).map(\.id))
        return library.events.filter {
            (account == nil || account == $0.accountEmail) && calendars.contains($0.calendarKey)
                && $0.occurs(on: day)
        }.sorted {
            if $0.allDay != $1.allDay { return $0.allDay }
            return ($0.start ?? .distantPast) < ($1.start ?? .distantPast)
        }
    }

    var body: some View {
        let today = entries
        VStack {
            HStack {
                Button {
                    move(-1)
                } label: {
                    Label("Previous Day", systemImage: "chevron.left")
                }
                DatePicker("Day", selection: $day, displayedComponents: .date)
                    .datePickerStyle(.compact).labelsHidden()
                Button {
                    move(1)
                } label: {
                    Label("Next Day", systemImage: "chevron.right")
                }
                Spacer()
                Button("Today") { day = Date() }
            }
            .labelStyle(.iconOnly).padding(.horizontal)
            List {
                if today.isEmpty { ContentUnavailableView("No Saved Events", systemImage: "calendar") }
                ForEach(today) { event in
                    NavigationLink {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 14) {
                                Text(event.summary).font(.title2.bold())
                                if let start = event.start {
                                    Text(
                                        start.formatted(
                                            date: .complete, time: event.allDay ? .omitted : .shortened))
                                }
                                if let location = event.location { Label(location, systemImage: "mappin") }
                                if let organizer = event.organizer { Label(organizer, systemImage: "person") }
                                if !event.attendees.isEmpty {
                                    Label(event.attendees.joined(separator: ", "), systemImage: "person.2")
                                }
                                if let note = event.description { Text(note) }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled).padding()
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            if !event.allDay, let start = event.start, let end = event.end {
                                Text("\(start,style:.time) – \(end,style:.time)").font(.callout)
                            } else {
                                Text("All day").font(.callout)
                            }
                            Text(event.summary).font(.headline)
                            if let location = event.location { Text(location).foregroundStyle(.secondary) }
                            Text(event.accountEmail).font(.caption).foregroundStyle(.secondary)
                        }.padding(.vertical, 4)
                    }
                }
            }
            Text("Saved from \(library.start) until \(library.end)").font(.caption).foregroundStyle(
                .secondary
            ).padding(.bottom, 10)
        }
    }

    private func move(_ days: Int) {
        day = Calendar.current.date(byAdding: .day, value: days, to: day) ?? day
    }
}
