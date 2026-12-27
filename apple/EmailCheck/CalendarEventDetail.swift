import SwiftUI

struct CalendarEventDetail: View {
    let event: CalendarEntry
    let calendar: CalendarNavigation
    let compact: Bool
    @Environment(Mailbox.self) private var box
    @State private var response: InvitationResponse?
    @State private var sending = false
    @State private var issue: String?
    @State private var confirmation: String?

    private var source: MailCalendar? {
        box.state.library?.calendars.first { $0.id == event.calendarKey }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if !compact {
                    Button("Calendars", systemImage: "chevron.left") { calendar.selected = nil }
                        .buttonStyle(.borderless)
                }
                VStack(alignment: .leading, spacing: 5) {
                    Label {
                        Text(source?.summary ?? event.calendarId)
                    } icon: {
                        Image(systemName: "circle.fill").foregroundStyle(source?.color ?? .accentColor)
                    }.font(.headline)
                    Text(event.accountEmail).font(.callout).foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text(event.title).font(.title2.bold())
                    Text(event.dateLabel).font(.headline)
                    if let status = event.status, status != "confirmed" {
                        Text(status.capitalized).foregroundStyle(.secondary)
                    }
                }.textSelection(.enabled)
                if let meeting = webURL(event.meetingLink) {
                    Link(destination: meeting) {
                        Label("Join Meeting", systemImage: "video")
                    }
                    .buttonStyle(.borderedProminent)
                    .help(meeting.absoluteString)
                }
                if event.canRespond { responseControls }
                field("Location", value: event.location)
                field("Organizer", value: event.organizer)
                field("Attendees", value: event.attendees.joined(separator: "\n"))
                field("Description", value: event.description)
                if let url = webURL(event.htmlLink) {
                    Link("Open in Google Calendar", destination: url)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
        }
        .navigationTitle("Event")
    }

    private func webURL(_ link: String?) -> URL? {
        guard let link, let url = URL(string: link), url.host != nil,
            url.user == nil, url.password == nil,
            ["https", "http"].contains(url.scheme?.lowercased() ?? "")
        else { return nil }
        return url
    }

    @ViewBuilder private func field(_ title: String, value: String?) -> some View {
        if let value, !value.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.callout.weight(.medium)).foregroundStyle(.secondary)
                Text(value).textSelection(.enabled)
            }
        }
    }

    private var responseControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            Divider()
            Text("Your response").font(.headline)
            Text(status).foregroundStyle(.secondary)
            if box.state.info.workOffline {
                Text("Connect to the server to reply.").font(.callout)
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack { choices }
                    VStack(alignment: .leading) { choices }
                }
                if let response {
                    Text(
                        "Send “\(response.label)” for “\(event.title)” as \(event.accountEmail)? Google will notify the guests."
                    )
                    .fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Button(sending ? "Sending…" : "Send Response") { send(.respond(response)) }
                            .buttonStyle(.borderedProminent)
                        Button("Cancel") { self.response = nil }
                    }
                } else if box.state.library?.invitations?.contains(where: { $0.id == event.id }) == true {
                    Button("Ignore Invitation") { send(.ignore) }.buttonStyle(.borderless)
                        .help("Hide this invitation from the pending list without sending a response.")
                }
            }
            if let issue { Text(issue).foregroundStyle(.red) }
            if let confirmation {
                Label(confirmation, systemImage: "checkmark.circle").foregroundStyle(.secondary)
            }
            Divider()
        }
        .font(.callout)
        .disabled(sending)
    }

    private var choices: some View {
        ForEach(InvitationResponse.allCases, id: \.self) { option in
            Button(option.label) {
                response = option
                issue = nil
                confirmation = nil
            }
            .buttonStyle(.bordered)
            .tint(response == nil || response == option ? Color.accentColor : Color.secondary)
            .fixedSize()
        }
    }

    private var status: String {
        switch event.responseStatus {
        case "accepted": "Accepted"
        case "declined": "Declined"
        case "tentative": "Tentative"
        case "needsAction": "No response yet"
        default: "Unavailable"
        }
    }

    private func send(_ action: InvitationAction) {
        guard !sending else { return }
        sending = true
        issue = nil
        confirmation = nil
        Task {
            defer { sending = false }
            do {
                let updated = try await box.changeInvitation(event, action: action)
                if calendar.selected?.id == event.id { calendar.selected = updated }
                calendar.revision += 1
                response = nil
                switch action {
                case .ignore: confirmation = "Invitation hidden."
                case .respond: confirmation = "Response sent."
                }
            } catch { issue = error.localizedDescription }
        }
    }
}
