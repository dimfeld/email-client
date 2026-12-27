#if os(iOS)
    import EventKit
    import SwiftUI

    struct CalendarExports: View {
        let todo: Todo
        let date: Date
        @Environment(Mailbox.self) private var box
        @State private var working = false
        @State private var saved: Destination?

        enum Destination: String, Identifiable {
            case calendar = "Calendar"
            case reminders = "Reminders"
            var id: Self { self }
        }

        var body: some View {
            Menu("Add to Apple Apps", systemImage: "calendar.badge.plus") {
                Button("Add to Apple Calendar", systemImage: "calendar") { save(.calendar) }
                Button("Add to Apple Reminders", systemImage: "list.bullet") { save(.reminders) }
            }
            .disabled(working)
            .alert(item: $saved) { destination in
                Alert(title: Text("Added to \(destination.rawValue)"))
            }
        }

        private func save(_ destination: Destination) {
            working = true
            Task {
                defer { working = false }
                do {
                    let store = EKEventStore()
                    switch destination {
                    case .calendar:
                        guard try await store.requestWriteOnlyAccessToEvents(),
                            let calendar = store.defaultCalendarForNewEvents
                        else { throw IntegrationError.accessDenied }
                        let event = EKEvent(eventStore: store)
                        event.title = todo.title
                        event.notes = todo.description
                        event.calendar = calendar
                        event.startDate = date
                        event.isAllDay = todo.dueTime == nil
                        event.endDate =
                            event.isAllDay
                            ? (Calendar.current.date(byAdding: .day, value: 1, to: date) ?? date)
                            : date.addingTimeInterval(3600)
                        try store.save(event, span: .thisEvent)
                    case .reminders:
                        guard try await store.requestFullAccessToReminders(),
                            let calendar = store.defaultCalendarForNewReminders()
                        else { throw IntegrationError.accessDenied }
                        let reminder = EKReminder(eventStore: store)
                        reminder.title = todo.title
                        reminder.notes = todo.description
                        reminder.calendar = calendar
                        let units: Set<Calendar.Component> =
                            todo.dueTime == nil
                            ? [.year, .month, .day] : [.year, .month, .day, .hour, .minute]
                        reminder.dueDateComponents = Calendar.current.dateComponents(units, from: date)
                        try store.save(reminder, commit: true)
                    }
                    saved = destination
                } catch { box.alert = error.localizedDescription }
            }
        }
    }
#endif
