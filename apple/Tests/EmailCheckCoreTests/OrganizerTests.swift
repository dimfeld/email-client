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

@Test func dailyScheduleUsesLocalDatesAndTheExclusiveAllDayEndAcrossTheDateLine() throws {
    let east = LocalDay.calendar(in: try #require(TimeZone(identifier: "Pacific/Kiritimati")))
    let west = LocalDay.calendar(in: try #require(TimeZone(identifier: "Pacific/Pago_Pago")))
    let events = [
        appointment("east", "2050-01-01T23:10:00-11:00", "2050-01-01T23:20:00-11:00"),
        appointment("west", "2050-01-05T00:10:00+14:00", "2050-01-05T00:20:00+14:00"),
        appointment("all day", "2050-01-03", "2050-01-04", allDay: true),
    ]
    for calendar in [east, west] {
        let day = try #require(LocalDay.date("2050-01-03", calendar: calendar))
        let range = CalendarRange(.day, around: day, calendar: calendar)
        #expect(range.start == "2050-01-03" && range.end == "2050-01-04")
        let days = CalendarSchedule.layout(events: events, days: range.days, calendar: calendar)
        let result = try #require(days.first)
        #expect(result.allDay.map(\.title) == ["all day"])
        #expect(result.timed.map(\.start) == (calendar == east ? [10] : [1390]))
        #expect(result.timed.map(\.event.title) == (calendar == east ? ["east"] : ["west"]))
        #expect(events[2].occurs(on: day, calendar: calendar))
        let tomorrow = CalendarSpan.day.shift(day, by: 1, calendar: calendar)
        #expect(!events[2].occurs(on: tomorrow, calendar: calendar))
    }
}

@Test @MainActor
func scheduleAdaptsToTheWindowAndKeepsTheSelectedDayAndEvent() throws {
    let zone = LocalDay.calendar(in: try #require(TimeZone(identifier: "America/Los_Angeles")))
    let start = try #require(LocalDay.date("2026-03-08", calendar: zone))
    let tomorrow = CalendarSpan.day.shift(start, by: 1, calendar: zone)
    let navigation = CalendarNavigation(now: start)
    navigation.updateToday(tomorrow, calendar: zone)
    #expect(navigation.date == tomorrow)
    navigation.go(to: start, span: .day)
    navigation.selected = appointment("meeting", "2026-03-08", "2026-03-09", allDay: true)
    navigation.updateToday(CalendarSpan.day.shift(tomorrow, by: 1, calendar: zone), calendar: zone)
    #expect(navigation.date == start)
    var presentation = MailSchedulePresentation()
    #expect(!MailSchedulePresentation.fits(width: 1366, compact: true))
    for width in [1240.0, 960, 390, 1366] {
        presentation.resize(wide: MailSchedulePresentation.fits(width: width, compact: false))
        if width == 1240 {
            #expect(presentation.sidebar)
            presentation.toggle()
            #expect(!presentation.sidebar)
        } else if width == 960 {
            #expect(!presentation.sidebar && !presentation.sheet)
            presentation.toggle()
        } else if width == 390 {
            #expect(presentation.sheet && !presentation.sidebar)
        } else {
            #expect(presentation.sidebar && !presentation.sheet)
        }
        #expect(navigation.selected?.title == "meeting" && navigation.date == start)
    }
    navigation.showingInvitations = true
    navigation.go(to: tomorrow)
    #expect(navigation.selected == nil && !navigation.showingInvitations)
    #expect(navigation.span == .day)
}

@Test @MainActor
func offlineScheduleSharesCalendarVisibilityAndScopesInvitationsToTheAccount() async throws {
    let disk = TemporaryCache()
    let cache = try disk.open()
    let first = MailCalendar(accountEmail: primary, calendarId: "primary", summary: "Home", selected: true)
    let second = MailCalendar(accountEmail: secondary, calendarId: "primary", summary: "Work", selected: false)
    let events = [
        appointment("review", "2026-03-08", "2026-03-09", allDay: true),
        appointment("review", "2026-03-08", "2026-03-09", allDay: true, owner: secondary),
    ]
    let expired = appointment("expired", "2026-03-07", "2026-03-08", allDay: true)
    let source = Library(version: "1", start: "2026-03-08", end: "2026-03-09", contacts: [],
        calendars: [first, second], events: events, invitations: events + [expired], categories: [], notes: [], todos: [])
    try await cache.saveLibrary(source)
    try await cache.setOptions(limit: 100, workOffline: true)
    let box = try await Mailbox(cache: cache, service: FixtureService([]))
    #expect(source.visibleCalendars(for: nil, overrides: nil).map(\.id) == [first.id])
    await box.setVisibility(false, calendars: [first])
    await box.setVisibility(true, calendars: [second])
    let saved = try await disk.open().state
    let library = try #require(saved.library)
    let overrides = saved.info.calendarVisibility
    #expect(library.visibleCalendars(for: primary, overrides: overrides).isEmpty)
    let visible = library.visibleCalendars(for: nil, overrides: overrides).map(\.id)
    #expect(visible == [second.id])
    let today = try #require(LocalDay.date("2026-03-08"))
    let range = CalendarRange(.day, around: today)
    #expect(range.saved(in: library))
    let days = CalendarSchedule.layout(
        events: library.events.filter { visible.contains($0.calendarKey) }, days: range.days)
    #expect(days.first?.allDay.map(\.accountEmail) == [secondary])
    #expect(library.pending(for: primary, at: today).map(\.id) == [events[0].id])
    #expect(library.pending(for: nil, at: today).count == 2)
    let next = CalendarRange(.day, around: CalendarSpan.day.shift(today, by: 1))
    #expect(!next.saved(in: library))
    await #expect(throws: MailError.offline) { try await box.calendarEvents(start: next.start, end: next.end) }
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

@Test func todoPreviewUsesTheDescriptionWithoutMarkdownFormatting() {
    let todo = Todo(
        id: 1, title: "Proofs", description: "- **Check** the [cover](https://example.org)\n- Call Maya")
    #expect(todo.preview == "Check the cover Call Maya")
    #expect(Todo(id: 2, title: "Print").preview.isEmpty)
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
    var changes = library
    changes.notes[0].body = "Choose the ink"
    changes.todos.removeAll()
    try await reopened.saveLibrary(changes)
    #expect(try await reopened.searchOrganizer("paper") == OrganizerMatches())
    #expect(try await reopened.searchOrganizer("ink") == OrganizerMatches(notes: [1]))
    try await reopened.clearMail()
    #expect(await reopened.state.info.calendarVisibility == nil)
    #expect(try await reopened.searchOrganizer("ink") == OrganizerMatches())
}

@Test func markdownToolsUseUTF16SelectionsAndWebSyntax() throws {
    let input = "🍀 Draft"
    let selected = (input as NSString).range(of: "Draft")
    let underline = try #require(MarkdownEdit.make(.underline, in: input, selection: selected))
    #expect(underline.replacement == "++Draft++")
    let output = (input as NSString).replacingCharacters(in: underline.range, with: underline.replacement)
    #expect((output as NSString).substring(with: underline.selection) == "Draft")
    let clear = try #require(MarkdownEdit.make(.underline, in: output, selection: underline.selection))
    #expect((output as NSString).replacingCharacters(in: clear.range, with: clear.replacement) == input)
    let list = try #require(
        MarkdownEdit.make(.ordered, in: "- First\n- Second\n", selection: NSRange(location: 2, length: 12)))
    #expect(list.replacement == "1. First\n2. Second")
    let title = try #require(
        MarkdownEdit.make(.heading(2), in: "Title", selection: NSRange(location: 5, length: 0)))
    #expect(title.replacement == "## Title")
    #expect(title.selection.location == 8)
    #expect(MarkdownEdit.make(.link("file:///test"), in: input, selection: selected) == nil)
}

@Test func codeBlocksWrapWholeLinesAndToggleOff() throws {
    let input = "Intro\nlet a = 1\nlet b = 2\nSummary"
    let start = (input as NSString).range(of: "a =").location
    for length in [0, 3, 16] {
        let selection = NSRange(location: start, length: length)
        let edit = try #require(MarkdownEdit.make(.code, in: input, selection: selection))
        let block = length == 16 ? "let a = 1\nlet b = 2" : "let a = 1"
        #expect(edit.replacement == "```\n\(block)\n```")
        let output = (input as NSString).replacingCharacters(in: edit.range, with: edit.replacement)
        #expect((output as NSString).substring(with: edit.selection) == block)
        let clear = try #require(MarkdownEdit.make(.code, in: output, selection: edit.selection))
        #expect((output as NSString).replacingCharacters(in: clear.range, with: clear.replacement) == input)
    }
    let empty = try #require(MarkdownEdit.make(.code, in: "", selection: NSRange(location: 0, length: 0)))
    #expect(empty.replacement == "```\ncode\n```")
}

@Test func toDoEditorKeepsIndependentChanges() throws {
    let item = Todo(id: 2, title: "Original", description: "Description", categoryId: 3, createdAt: "test")
    var edited = item
    edited.description = "New description"
    var elsewhere = item
    elsewhere.completed = true
    elsewhere.dueDate = "2028-11-22"
    elsewhere.dueTime = "15:40"
    let combined = edited.mergingEdits(since: item, into: elsewhere)
    #expect(combined.description == edited.description)
    #expect(combined.completed)
    #expect(combined.dueTime == "15:40")
    edited = combined
    edited.categoryId = nil
    edited.dueDate = nil
    edited.dueTime = nil
    let data = try JSONEncoder().encode(edited.update(from: combined))
    let fields = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(fields["categoryId"] is NSNull)
    #expect(fields["dueDate"] is NSNull)
    #expect(fields["dueTime"] is NSNull)
    #expect(fields["title"] == nil)
    #expect(fields["completed"] == nil)
}

@Test @MainActor
func noteEditorRefreshesCleanCopiesAndProtectsUnsavedText() async throws {
    let disk = TemporaryCache()
    let box = try await Mailbox(cache: disk.open(), service: FixtureService([]))
    var note = Note(
        id: 7, title: "Proof", body: "Old text", categoryId: nil, updatedAt: "",
        createdAt: "today", revision: 1)
    let editor = OrganizerEditor(note)
    note.body = "New text"
    note.revision = 2
    editor.receive(note)
    #expect(editor.item == note)
    #expect(!editor.conflict)

    var mine = note
    mine.title = "Proof\n review"
    editor.edit(mine, in: box)
    #expect(editor.item.title == "Proof review")
    var theirs = note
    theirs.body = "Changed on the web"
    theirs.revision = 3
    editor.receive(theirs)
    #expect(editor.conflict && editor.dirty)
    #expect(editor.item.body == mine.body)
    #expect(editor.original == note)
    editor.receive(nil)
    #expect(editor.conflict && !editor.removed)
    let other = OrganizerEditor(note)
    var replacement = note
    replacement.createdAt = "tomorrow"
    other.receive(replacement)
    #expect(other.removed)
}

@Test @MainActor
func editorRetainsFailedChangesAndDoesNotSaveInvalidTitles() async throws {
    let disk = TemporaryCache()
    let service = FixtureService([])
    let box = try await Mailbox(cache: disk.open(), service: service)
    await box.refresh()
    await service.goOffline(true)
    var todo = Todo(id: 1, title: "Check", createdAt: "today")
    let editor = OrganizerEditor(todo)
    todo.title = "   "
    editor.edit(todo, in: box)
    await editor.save(in: box)
    #expect(editor.item.validation != nil && editor.issue == nil)
    todo.title = "Check the proof"
    editor.edit(todo, in: box)
    await editor.save(in: box)
    #expect(editor.item == todo)
    #expect(editor.issue != nil && editor.dirty && !editor.saving)
    editor.edit(editor.original, in: box)
    #expect(!editor.needsAttention)
}
