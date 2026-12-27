import SwiftUI

struct MailScheduleButton: View {
    @Environment(MailNavigation.self) private var nav

    var body: some View {
        let shown = nav.schedulePresentation.sidebar
        let title = shown ? "Hide Schedule" : "Show Schedule"
        Button {
            nav.schedulePresentation.toggle()
        } label: {
            Label(title, systemImage: shown ? "sidebar.right" : "calendar").mailTapTarget()
        }
        .help(title)
        .accessibilityIdentifier("mailSchedule")
    }
}

struct MailScheduleView: View {
    let calendar: CalendarNavigation
    @Environment(MailNavigation.self) private var nav
    @Environment(Mailbox.self) private var box
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.timeZone) private var timeZone

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                if calendar.selected != nil || calendar.showingInvitations {
                    let backToInvitations = calendar.selected != nil && calendar.showingInvitations
                    Button {
                        if calendar.selected != nil {
                            calendar.selected = nil
                        } else {
                            calendar.showingInvitations = false
                        }
                    } label: {
                        Label(backToInvitations ? "Invitations" : "Schedule", systemImage: "chevron.left")
                            .mailTapTarget()
                    }
                } else {
                    Button {
                        nav.calendar.go(to: calendar.date, span: .day)
                        open(.calendar)
                    } label: {
                        Label("Calendar", systemImage: "calendar").mailTapTarget()
                    }
                    .help("Open Calendar")
                    Button {
                        open(.contacts)
                    } label: {
                        Label("Contacts", systemImage: "person.crop.rectangle").mailTapTarget()
                    }
                    .help("Open Contacts")
                }
                Spacer(minLength: 0)
                Button {
                    nav.schedulePresentation.toggle()
                } label: {
                    Label("Close Schedule", systemImage: "xmark.circle.fill")
                        .labelStyle(.iconOnly).mailTapTarget()
                }
                .help("Close Schedule")
                .keyboardShortcut(nav.schedulePresentation.sheet ? .cancelAction : nil)
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, 12).padding(.vertical, 8)
            Divider()
            if let library = box.state.library {
                CalendarBoard(library: library, calendar: calendar, compact: false, inMail: true)
            } else if box.syncing {
                ProgressView("Loading schedule")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView(
                    "No Saved Schedule", systemImage: "calendar",
                    description: Text("Connect to the server to download your calendars."))
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Daily calendar")
        .onChange(of: scenePhase, initial: true) {
            if scenePhase == .active { updateDay() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in updateDay() }
        .onChange(of: timeZone) { updateDay() }
    }

    private func updateDay() {
        calendar.updateToday(.now, calendar: LocalDay.calendar(in: timeZone))
    }

    private func open(_ organizer: Organizer) {
        nav.destination = .organizer(organizer)
        nav.compactColumn = .content
    }
}
