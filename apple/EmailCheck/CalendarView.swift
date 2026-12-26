import SwiftUI

@MainActor @Observable
final class CalendarNavigation {
    var span: CalendarSpan = .month
    var date = Date()
    var selected: CalendarEntry?
    var showingInvitations = false
    var revision = 0

    var dateSelection: Binding<Date> {
        Binding(get: { self.date }, set: { self.go(to: $0) })
    }

    func go(to date: Date, span: CalendarSpan? = nil) {
        selected = nil
        showingInvitations = false
        self.date = date
        if let span { self.span = span }
    }
}

extension MailCalendar {
    var color: Color {
        guard let hex = backgroundColor, hex.hasPrefix("#"), hex.count == 7,
            let value = Int(hex.dropFirst(), radix: 16)
        else { return .accentColor }
        return Color(
            red: Double(value >> 16) / 255, green: Double(value >> 8 & 255) / 255,
            blue: Double(value & 255) / 255)
    }
}

extension Library {
    func accounts(for account: String?) -> [String] {
        Set(calendars.map(\.accountEmail)).filter { account == nil || $0 == account }.sorted()
    }

    func pending(for account: String?, at now: Date) -> [CalendarEntry] {
        (invitations ?? []).filter {
            (account == nil || $0.accountEmail == account) && ($0.end ?? .distantPast) > now
        }
    }
}

struct CalendarNavigator: View {
    let library: Library
    @Bindable var calendar: CalendarNavigation
    @Environment(MailNavigation.self) private var nav
    @Environment(Mailbox.self) private var box

    var body: some View {
        if let selected = calendar.selected {
            CalendarEventDetail(event: selected, calendar: calendar, compact: false).id(selected.id)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    DatePicker("Go to date", selection: calendar.dateSelection, displayedComponents: .date)
                        .datePickerStyle(.graphical)
                        .labelsHidden()
                        .frame(maxWidth: .infinity)
                    TimelineView(.periodic(from: .now, by: 60)) { tick in
                        let pending = library.pending(for: nav.account, at: tick.date)
                        if !pending.isEmpty {
                            DisclosureGroup(
                                "Invitations (\(pending.count))", isExpanded: $calendar.showingInvitations
                            ) {
                                ForEach(pending) { event in
                                    Button {
                                        calendar.date = event.start ?? calendar.date
                                        calendar.selected = event
                                    } label: {
                                        InvitationRow(event: event)
                                    }.buttonStyle(.plain)
                                    Divider()
                                }
                            }
                            .font(.headline)
                        }
                    }
                    ForEach(library.accounts(for: nav.account), id: \.self) { owner in
                        CalendarVisibility(
                            owner: owner, calendars: library.calendars.filter { $0.accountEmail == owner },
                            menu: false)
                    }
                    if library.accounts(for: nav.account).isEmpty {
                        Text("Sync Google Calendar in the web app to add calendars.").foregroundStyle(
                            .secondary)
                    }
                }
                .padding(16)
            }
            .refreshable { await box.refresh() }
        }
    }
}

private struct CalendarVisibility: View {
    let owner: String
    let calendars: [MailCalendar]
    let menu: Bool
    @Environment(Mailbox.self) private var box

    var body: some View {
        if menu {
            Menu(owner) {
                allButtons
                Divider()
                toggles
            }
        } else {
            VStack(alignment: .leading, spacing: 10) {
                Text(owner).font(.headline).textSelection(.enabled)
                HStack { allButtons }.font(.callout).buttonStyle(.borderless)
                toggles
            }
        }
    }

    @ViewBuilder private var allButtons: some View {
        Button("Show All") { Task { await box.setVisibility(true, calendars: calendars) } }
        Button("Hide All") { Task { await box.setVisibility(false, calendars: calendars) } }
    }

    private var toggles: some View {
        ForEach(calendars) { calendar in
            Toggle(
                isOn: Binding(
                    get: { box.state.info.calendarVisibility?[calendar.id] ?? calendar.selected },
                    set: { visible in Task { await box.setVisibility(visible, calendars: [calendar]) } }
                )
            ) {
                Label {
                    Text(calendar.summary)
                } icon: {
                    Image(systemName: "circle.fill").font(.caption).foregroundStyle(calendar.color)
                }
            }
            .tint(calendar.color)
        }
    }
}

private struct CalendarPage: Equatable {
    let range: CalendarRange
    let version: String
    let offline: Bool
    let revision: Int
}

struct CalendarBoard: View {
    let library: Library
    let calendar: CalendarNavigation
    let compact: Bool
    @Environment(Mailbox.self) private var box
    @Environment(MailNavigation.self) private var nav
    @State private var loaded: CalendarRange?
    @State private var fetched: [CalendarEntry] = []
    @State private var loading = false
    @State private var issue: String?

    private var range: CalendarRange { CalendarRange(calendar.span, around: calendar.date) }
    private var page: CalendarPage {
        CalendarPage(
            range: range, version: library.version, offline: box.state.info.workOffline,
            revision: calendar.revision)
    }

    private var visible: [String: Color] {
        var colors: [String: Color] = [:]
        for item in library.calendars where nav.account == nil || nav.account == item.accountEmail {
            if box.state.info.calendarVisibility?[item.id] ?? item.selected { colors[item.id] = item.color }
        }
        return colors
    }

    var body: some View {
        let range = range
        let colors = visible
        let saved = range.saved(in: library)
        let events = !saved && loaded == range ? fetched : library.events
        let days = CalendarSchedule.layout(
            events: events.filter { colors[$0.calendarKey] != nil }, days: range.days)
        VStack(spacing: 0) {
            header(range)
            Divider()
            if compact && calendar.showingInvitations {
                invitations
            } else {
                if loading { ProgressView().progressViewStyle(.linear) }
                if let issue {
                    HStack {
                        Label(issue, systemImage: "exclamationmark.triangle")
                        if !box.state.info.workOffline {
                            Button("Retry") { calendar.revision += 1 }
                        }
                    }.font(.caption).padding(8)
                }
                if colors.isEmpty {
                    ContentUnavailableView(
                        library.calendars.isEmpty ? "No Calendars" : "No Visible Calendars",
                        systemImage: "calendar",
                        description: Text(
                            library.calendars.isEmpty
                                ? "Sync Google Calendar in the web app."
                                : "Select a calendar to show its events."))
                } else {
                    CalendarGrid(
                        days: days, span: calendar.span, date: calendar.date, colors: colors,
                        selectedID: calendar.selected?.id, openDay: { calendar.go(to: $0, span: .day) },
                        openEvent: select)
                }
            }
        }
        .task(id: page) { await load(page) }
        .onChange(of: library.version) {
            guard let selected = calendar.selected else { return }
            if let event = (library.events + (library.invitations ?? [])).first(where: {
                $0.id == selected.id
            }) {
                calendar.selected = event
            } else if saved {
                calendar.selected = nil
            }
        }
        .onChange(of: colors.keys.sorted()) {
            if let selected = calendar.selected, colors[selected.calendarKey] == nil {
                calendar.selected = nil
            }
        }
    }

    private func select(_ event: CalendarEntry) {
        calendar.selected = event
        if compact { nav.compactColumn = .detail }
    }

    private var invitations: some View {
        TimelineView(.periodic(from: .now, by: 60)) { tick in
            let pending = library.pending(for: nav.account, at: tick.date)
            List(pending) { event in
                Button {
                    select(event)
                } label: {
                    InvitationRow(event: event)
                }.buttonStyle(.plain)
            }
            .listStyle(.plain)
            .overlay {
                if pending.isEmpty {
                    ContentUnavailableView("No Pending Invitations", systemImage: "calendar.badge.checkmark")
                }
            }
        }
    }

    private func header(_ range: CalendarRange) -> some View {
        VStack(spacing: 10) {
            let title = title(range)
            ViewThatFits(in: .horizontal) {
                HStack {
                    Text(title).font(.title2.bold()).fixedSize()
                    Spacer(minLength: 12)
                    spanPicker.frame(width: 220)
                }
                VStack(spacing: 8) {
                    Text(title).font(.headline).multilineTextAlignment(.center)
                    spanPicker
                }
            }
            HStack(spacing: 10) {
                Button("Previous \(calendar.span.rawValue)", systemImage: "chevron.left") {
                    calendar.go(to: calendar.span.shift(calendar.date, by: -1))
                }.labelStyle(.iconOnly)
                Button("Today") { calendar.go(to: .now) }
                Button("Next \(calendar.span.rawValue)", systemImage: "chevron.right") {
                    calendar.go(to: calendar.span.shift(calendar.date, by: 1))
                }.labelStyle(.iconOnly)
                Spacer(minLength: 2)
                if compact {
                    Button(
                        calendar.showingInvitations ? "Show Calendar" : "Invitations",
                        systemImage: calendar.showingInvitations ? "calendar" : "envelope.badge"
                    ) {
                        calendar.showingInvitations.toggle()
                    }.labelStyle(.iconOnly)
                    Menu {
                        ForEach(library.accounts(for: nav.account), id: \.self) { owner in
                            CalendarVisibility(
                                owner: owner,
                                calendars: library.calendars.filter { $0.accountEmail == owner }, menu: true)
                        }
                    } label: {
                        Label("Calendars", systemImage: "line.3.horizontal.decrease.circle").labelStyle(
                            .iconOnly)
                    }
                }
                DatePicker("Go to date", selection: calendar.dateSelection, displayedComponents: .date)
                    .datePickerStyle(.compact).labelsHidden()
            }
            .buttonStyle(.borderless)
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
    }

    private var spanPicker: some View {
        Picker(
            "Calendar view",
            selection: Binding(
                get: { calendar.span },
                set: { calendar.go(to: calendar.date, span: $0) }
            )
        ) {
            ForEach(CalendarSpan.allCases, id: \.self) { span in Text(span.rawValue).tag(span) }
        }.pickerStyle(.segmented).labelsHidden()
    }

    private func title(_ range: CalendarRange) -> String {
        if compact && calendar.showingInvitations { return "Invitations" }
        switch calendar.span {
        case .day: return calendar.date.formatted(date: .complete, time: .omitted)
        case .week:
            return range.days.first!.formatted(.dateTime.month(.abbreviated).day()) + " – "
                + range.days.last!.formatted(date: .abbreviated, time: .omitted)
        case .month: return calendar.date.formatted(.dateTime.month(.wide).year())
        }
    }

    private func load(_ page: CalendarPage) async {
        loading = false
        issue = nil
        guard !page.range.saved(in: library) else { return }
        if page.offline {
            issue = "Offline. Saved dates start on \(library.start) and end before \(library.end)."
            return
        }
        loading = true
        do {
            let events = try await box.calendarEvents(start: page.range.start, end: page.range.end)
            try Task.checkCancellation()
            fetched = events
            loaded = page.range
            if let selected = calendar.selected, let current = events.first(where: { $0.id == selected.id }) {
                calendar.selected = current
            }
        } catch {
            guard !Task.isCancelled else { return }
            issue = "Some dates are unavailable. " + error.localizedDescription
        }
        loading = false
    }
}

private struct InvitationRow: View {
    let event: CalendarEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(event.title).font(.headline)
            Text(event.dateLabel)
            Text(event.accountEmail).foregroundStyle(.secondary)
        }
        .font(.callout)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
}
