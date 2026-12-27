import SwiftUI

extension CalendarNavigation {
    var dateSelection: Binding<Date> {
        Binding(get: { self.date }, set: { self.go(to: $0) })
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
    var inMail = false
    @Environment(Mailbox.self) private var box
    @Environment(MailNavigation.self) private var nav
    @Environment(\.timeZone) private var timeZone
    @State private var loaded: CalendarRange?
    @State private var fetched: [CalendarEntry] = []
    @State private var loading = false
    @State private var issue: String?

    private var local: Calendar { LocalDay.calendar(in: timeZone) }
    private var span: CalendarSpan { inMail ? .day : calendar.span }
    private var range: CalendarRange { CalendarRange(span, around: calendar.date, calendar: local) }
    private var page: CalendarPage {
        CalendarPage(
            range: range, version: library.version, offline: box.offline,
            revision: calendar.revision)
    }

    private var visible: [String: Color] {
        let calendars = library.visibleCalendars(
            for: nav.account, overrides: box.state.info.calendarVisibility)
        return Dictionary(uniqueKeysWithValues: calendars.map { ($0.id, $0.color) })
    }

    var body: some View {
        let range = range
        let colors = visible
        let saved = range.saved(in: library)
        let events = !saved && loaded == range ? fetched : library.events
        VStack(spacing: 0) {
            if !inMail {
                header(range)
                Divider()
            }
            if inMail, let selected = calendar.selected,
                nav.account == nil || selected.accountEmail == nav.account
            {
                CalendarEventDetail(event: selected, calendar: calendar, compact: true).id(selected.id)
            } else if (compact || inMail) && calendar.showingInvitations {
                invitations
            } else {
                if inMail {
                    dailyHeader
                    Divider()
                }
                if loading { ProgressView().progressViewStyle(.linear) }
                if let issue {
                    HStack {
                        Label(issue, systemImage: "exclamationmark.triangle")
                        if !box.state.info.workOffline {
                            Button("Retry") {
                                if box.offline {
                                    Task { await box.refresh() }
                                } else {
                                    calendar.revision += 1
                                }
                            }
                        }
                    }.font(.caption).padding(8)
                }
                if colors.isEmpty {
                    let none = library.accounts(for: nav.account).isEmpty
                    ContentUnavailableView(
                        none ? "No Calendars" : "No Visible Calendars",
                        systemImage: "calendar",
                        description: Text(
                            none
                                ? "Sync Google Calendar in the web app."
                                : "Select a calendar to show its events."))
                } else {
                    let days = CalendarSchedule.layout(
                        events: events.filter { colors[$0.calendarKey] != nil }, days: range.days,
                        calendar: local)
                    CalendarGrid(
                        days: days, span: span, date: calendar.date, colors: colors,
                        selectedID: calendar.selected?.id, openDay: { calendar.go(to: $0, span: .day) },
                        openEvent: select, inMail: inMail)
                }
            }
        }
        .task(id: page) { await load(page) }
        .onChange(of: library.version, initial: inMail) {
            guard let selected = calendar.selected else { return }
            if let event = (library.events + (library.invitations ?? [])).first(where: {
                $0.id == selected.id
            }) {
                calendar.selected = event
            } else if saved {
                calendar.selected = nil
            }
        }
        .onChange(of: colors.keys.sorted(), initial: inMail) {
            if !calendar.showingInvitations, let selected = calendar.selected,
                colors[selected.calendarKey] == nil
            {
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
            let pending = library.pending(for: nav.account, at: tick.date, calendar: local)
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
                    ContentUnavailableView(
                        "No Pending Invitations", systemImage: "calendar.badge.checkmark")
                }
            }
        }
    }

    private var dailyHeader: some View {
        VStack(spacing: 4) {
            HStack {
                Text(calendar.date.formatted(.dateTime.weekday(.wide)))
                    .font(.headline).lineLimit(1).minimumScaleFactor(0.75)
                Spacer(minLength: 0)
                datePicker
                visibilityMenu
            }
            HStack {
                dateControls
                Spacer(minLength: 2)
                Text(timeZone.abbreviation(for: calendar.date) ?? timeZone.identifier)
                    .font(.caption).foregroundStyle(.secondary)
                    .help(timeZone.identifier)
            }
            TimelineView(.periodic(from: .now, by: 60)) { tick in
                let count = library.pending(for: nav.account, at: tick.date, calendar: local).count
                if count > 0 {
                    Button {
                        calendar.showingInvitations = true
                    } label: {
                        Label("Invitations (\(count))", systemImage: "envelope.badge")
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .mailTapTarget()
                            .contentShape(Rectangle())
                    }
                }
            }
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 12).padding(.vertical, 8)
    }

    @ViewBuilder private var dateControls: some View {
        shiftButton(-1)
        Button { calendar.go(to: .now) } label: {
            if inMail { Text("Today").mailTapTarget() } else { Text("Today") }
        }
        .help("Go to Today")
        shiftButton(1)
    }

    private func shiftButton(_ step: Int) -> some View {
        let name = (step < 0 ? "Previous " : "Next ") + span.rawValue
        let label = Label(name, systemImage: step < 0 ? "chevron.left" : "chevron.right")
            .labelStyle(.iconOnly)
        return Button {
            calendar.go(to: span.shift(calendar.date, by: step, calendar: local))
        } label: {
            #if os(macOS)
                label.frame(width: 22, height: 22).contentShape(Rectangle())
            #else
                if inMail { label.mailTapTarget() } else { label }
            #endif
        }.help(name)
    }

    private var datePicker: some View {
        DatePicker("Go to date", selection: calendar.dateSelection, displayedComponents: .date)
            .datePickerStyle(.compact).labelsHidden()
            .help("Go to Date")
    }

    private var visibilityMenu: some View {
        Menu {
            ForEach(library.accounts(for: nav.account), id: \.self) { owner in
                CalendarVisibility(
                    owner: owner, calendars: library.calendars.filter { $0.accountEmail == owner },
                    menu: true)
            }
        } label: {
            let label = Label("Calendars", systemImage: "line.3.horizontal.decrease.circle").labelStyle(.iconOnly)
            if inMail { label.mailTapTarget() } else { label }
        }
        .help("Show or Hide Calendars")
        .disabled(library.accounts(for: nav.account).isEmpty)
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
                dateControls
                Spacer(minLength: 2)
                if compact {
                    Button(
                        calendar.showingInvitations ? "Show Calendar" : "Invitations",
                        systemImage: calendar.showingInvitations ? "calendar" : "envelope.badge"
                    ) {
                        calendar.showingInvitations.toggle()
                    }.labelStyle(.iconOnly)
                    visibilityMenu
                }
                datePicker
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
            if let selected = calendar.selected, let current = events.first(where: { $0.id == selected.id })
            {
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
