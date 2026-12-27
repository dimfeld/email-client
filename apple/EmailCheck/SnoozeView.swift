import SwiftUI

struct SnoozeView: View {
    let row: ThreadSummary
    @Environment(Mailbox.self) private var box
    @Environment(MailNavigation.self) private var nav
    @Environment(\.dismiss) private var dismiss
    @State private var until = Date.now.addingTimeInterval(3600)

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    preset("In One Hour", icon: "clock", at: Date.now.addingTimeInterval(3600))
                    let calendar = Calendar.current
                    if let date = calendar.date(byAdding: .day, value: 1, to: Date.now),
                        let tomorrow = calendar.date(bySettingHour: 9, minute: 0, second: 0, of: date)
                    {
                        preset("Tomorrow Morning", icon: "sunrise", at: tomorrow)
                    }
                    if let date = calendar.date(byAdding: .day, value: 7, to: Date.now),
                        let nextWeek = calendar.date(bySettingHour: 9, minute: 0, second: 0, of: date)
                    {
                        preset("In One Week", icon: "calendar", at: nextWeek)
                    }
                } header: {
                    Text(row.subject).lineLimit(2)
                }
                Section {
                    DatePicker("Custom", selection: $until, in: Date.now...)
                } footer: {
                    Text(
                        box.offline
                            ? "The app will queue the snooze. If the time passes before you reconnect, the conversation stays in the inbox."
                            : "The server will return this conversation to the inbox and star it at the selected time."
                    )
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Snooze")
            #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Snooze") { schedule(until) }
                        .disabled(until <= Date.now)
                }
            }
        }
        .panelSize(width: 475, height: 425)
        #if os(iOS)
            .presentationDetents([.medium, .large])
        #endif
    }

    private func preset(_ title: String, icon: String, at date: Date) -> some View {
        Button {
            schedule(date)
        } label: {
            HStack {
                Label(title, systemImage: icon)
                Spacer()
                Text(date.formatted(.dateTime.weekday(.abbreviated).hour().minute())).foregroundStyle(
                    .secondary)
            }.contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func schedule(_ time: Date) {
        guard time > Date.now else { return }
        nav.perform(.snooze, on: row, in: box, until: time)
        dismiss()
    }
}
