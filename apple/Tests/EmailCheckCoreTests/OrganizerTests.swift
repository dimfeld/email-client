import Foundation
import Testing

@testable import EmailCheckCore

private func appointment(
    _ id: String, _ start: String, _ end: String, allDay: Bool = false,
    owner: String = primary, calendar: String = "primary", host: String = secondary
) -> CalendarEntry {
    CalendarEntry(
        accountEmail: owner, calendarId: calendar, eventId: id, summary: id, description: nil,
        location: nil, startAt: start, endAt: end, allDay: allDay, organizer: host,
        attendees: [primary], responseStatus: "needsAction")
}

@Test func calendarRangesUseGregorianDatesAcrossDaylightSaving() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
    let day = try #require(LocalDay.date("2026-03-08", calendar: calendar))
    let month = CalendarRange(.month, around: day, calendar: calendar)
    #expect(month.days.count == 35)
    #expect(month.start == "2026-03-01")
    #expect(month.end == "2026-04-05")
    let week = CalendarRange(.week, around: day, calendar: calendar)
    #expect(week.start == "2026-03-08")
    #expect(week.end == "2026-03-15")
    #expect(week.days[1].timeIntervalSince(week.days[0]) == 23 * 3600)
    let fall = try #require(LocalDay.date("2026-11-01", calendar: calendar))
    let next = CalendarSpan.day.shift(fall, by: 1, calendar: calendar)
    #expect(next.timeIntervalSince(fall) == 25 * 3600)
    let span = CalendarRange(
        .month, around: try #require(LocalDay.date("2026-05-31", calendar: calendar)), calendar: calendar)
    #expect(span.days.count == 42)
    #expect(LocalDay.date("2026-02-29") == nil)
}

@Test func calendarClipsIntervalsAndGroupsOnlyOverlappingEvents() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = .gmt
    let day = try #require(LocalDay.date("2026-04-04", calendar: calendar))
    let next = CalendarSpan.day.shift(day, by: 1, calendar: calendar)
    let events = [
        appointment("overnight", "2026-04-03T23:30:00Z", "2026-04-04T00:30:00Z"),
        appointment("excluded", "2026-04-02", "2026-04-04", allDay: true),
        appointment("weekend", "2026-04-04", "2026-04-06", allDay: true),
        appointment("middle", "2026-04-04T09:30:00Z", "2026-04-04T11:00:00Z"),
        appointment("first", "2026-04-04T09:00:00Z", "2026-04-04T10:00:00Z"),
        appointment("third", "2026-04-04T10:00:00Z", "2026-04-04T11:00:00Z"),
        appointment("point", "2026-04-04T11:00:00Z", "2026-04-04T11:00:00Z"),
        appointment("late", "2026-04-04T22:00:00Z", "2026-04-05T02:00:00Z"),
    ]
    let result = CalendarSchedule.layout(events: events, days: [day, next], calendar: calendar)
    #expect(result[0].allDay.map(\.title) == ["weekend"])
    #expect(result[1].allDay.map(\.title) == ["weekend"])
    let timed = result[0].timed
    #expect(timed.map(\.start) == [0, 540, 570, 600, 660, 1320])
    #expect(timed.map(\.end) == [30, 600, 660, 660, 660, 1440])
    #expect(timed.map(\.columns) == [1, 2, 2, 2, 1, 1])
    #expect(timed.map(\.column) == [0, 0, 1, 0, 0, 0])
    #expect(timed.first?.continuesBefore == true)
    #expect(timed.last?.continuesAfter == true)
    #expect(result[1].timed.map(\.event.title) == ["late"])
    #expect(result[1].timed[0].end == 120)
}

@Test func invitationEligibilityMatchesTheAccountAndCalendar() {
    let start = "2026-09-01"
    let end = "2026-09-02"
    #expect(appointment("invite", start, end).canRespond)
    #expect(!appointment("my-event", start, end, host: primary).canRespond)
    #expect(!appointment("other", start, end, owner: secondary).canRespond)
    #expect(!appointment("shared", start, end, calendar: "shared").canRespond)
    var cancelled = appointment("cancelled", start, end)
    cancelled.status = "cancelled"
    #expect(!cancelled.canRespond)
}

@Test func organizerFiltersCountsAndReminderDates() throws {
    let now = try #require(LocalDay.date("2027-01-12", time: "12:00"))
    let items = [
        Todo(id: 1, title: "First", categoryId: 1, dueDate: "2027-01-12", dueTime: "09:00"),
        Todo(id: 2, title: "Second", dueDate: "2027-01-12"),
        Todo(id: 3, title: "Third", categoryId: 1, dueDate: "2027-01-11", completedAt: "2027-01-10"),
        Todo(id: 4, title: "Fourth", categoryId: 1),
        Todo(id: 5, title: "Fifth", dueDate: "2027-01-13"),
    ]
    let categories = [OrganizerCategory(id: 1, name: "Tasks")]
    let all = TodoListData(items: items, categories: categories, filter: .all)
    #expect(all.sections.map { $0.items.map(\.id) } == [[2, 5], [1, 4]])
    #expect(all.counts[.category(1)] == 2)
    #expect(all.counts[.scheduled] == 3)
    let scheduled = TodoListData(items: items, categories: categories, filter: .scheduled)
    #expect(scheduled.sections.first?.items.map(\.id) == [2, 1, 5])
    #expect(scheduled.completed.map(\.id) == [3])
    #expect(items.map { $0.isOverdue(at: now) } == [true, false, false, false, false])
    #expect(items[1].dueLabel(at: now) == "Today")
    #expect(items[4].dueLabel(at: now) == "Tomorrow")
    let source = TodoSource(account: primary, key: "t:1", message: "m")
    let extracted = ExtractedItem(title: "Review", details: nil, dueAt: nil, remindAt: "2027-02-03")
    #expect(Todo.extracted(extracted, source: source).dueDate == "2027-02-03")
    #expect(Todo.extracted(extracted, source: source).dueTime == nil)
}

@Test func contactGroupingAndSearchUseAllFieldsAndKeepAccountsSeparate() {
    let people = [
        Contact(
            accountEmail: primary, resourceName: "a", displayName: "Éva", emails: ["eva@example.com"],
            phones: [], organization: "Field Press"),
        Contact(
            accountEmail: secondary, resourceName: "a", displayName: "", emails: [], phones: ["+1 555"],
            organization: nil),
        Contact(
            accountEmail: secondary, resourceName: "b", displayName: "", emails: ["hello@example.com"],
            phones: [], organization: "A company"),
    ]
    func groups(_ account: String? = nil, _ search: String = "") -> [ContactGroup] {
        ContactGroup.groups(people, account: account, search: search)
    }
    #expect(groups().map(\.id) == ["A", "E", "#"])
    #expect(groups(nil, "  press ").first?.contacts.first?.name == "Éva")
    #expect(groups(secondary, "555").first?.contacts.first?.id == people[1].id)
    #expect(groups(primary, "hello").isEmpty)
    #expect(groups(nil, "hello").first?.contacts.first?.name == "A company")
}

@Test func organizerSearchAndSelectionsSurviveRestartAndClear() async throws {
    let temp = TemporaryCache()
    let cache = try temp.open()
    let cal = MailCalendar(accountEmail: secondary, calendarId: "primary", summary: "Mine", selected: true)
    let note = Note(
        id: 1, title: "", body: "# Meeting\n\n**Review** the [paper](https://example.org)", categoryId: nil,
        updatedAt: "")
    #expect(note.label == "Meeting Review the paper")
    let library = Library(
        version: "old", start: "", end: "", contacts: [], calendars: [cal], events: [], categories: [],
        notes: [note], todos: [Todo(id: 1, title: "Paper samples")])
    try await cache.saveLibrary(library)
    try await cache.setVisibility(false, calendars: [cal])
    let reopened = try temp.open()
    #expect(await reopened.state.info.calendarVisibility?[cal.id] == false)
    #expect(try await reopened.searchOrganizer("pap") == OrganizerMatches(notes: [1], todos: [1]))
    #expect(try await reopened.searchOrganizer("meet pap").notes == [1])
    #expect(try await reopened.searchOrganizer("\"paper samples\"") == OrganizerMatches(todos: [1]))
    #expect(try await reopened.searchOrganizer("from:paper") == OrganizerMatches())
    try await reopened.clearMail()
    #expect(await reopened.state.info.calendarVisibility == nil)
    #expect(try await reopened.searchOrganizer("paper") == OrganizerMatches())
}
