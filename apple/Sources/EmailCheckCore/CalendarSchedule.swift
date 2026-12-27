import Foundation

// Calendar dates and reminder times have no UTC offset. Always store their
// Gregorian components, even when the device uses another display calendar.
enum LocalDay {
    static var calendar: Calendar { Calendar(identifier: .gregorian) }

    static func calendar(in zone: TimeZone) -> Calendar {
        var result = calendar
        result.timeZone = zone
        return result
    }

    static func key(_ date: Date, calendar: Calendar = calendar) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year!, c.month!, c.day!)
    }

    static func time(_ date: Date, calendar: Calendar = calendar) -> String {
        let c = calendar.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", c.hour!, c.minute!)
    }

    static func date(_ day: String, time: String? = nil, calendar: Calendar = calendar) -> Date? {
        let parts = day.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        var components = DateComponents(year: parts[0], month: parts[1], day: parts[2])
        if let time {
            let hm = time.split(separator: ":").compactMap { Int($0) }
            guard hm.count == 2 else { return nil }
            components.hour = hm[0]
            components.minute = hm[1]
        }
        guard let value = calendar.date(from: components), key(value, calendar: calendar) == day else {
            return nil
        }
        return value
    }
}

enum CalendarSpan: String, CaseIterable, Sendable {
    case day = "Day"
    case week = "Week"
    case month = "Month"

    func shift(_ date: Date, by offset: Int, calendar: Calendar = LocalDay.calendar) -> Date {
        switch self {
        case .day: calendar.date(byAdding: .day, value: offset, to: date) ?? date
        case .week: calendar.date(byAdding: .day, value: 7 * offset, to: date) ?? date
        case .month: calendar.date(byAdding: .month, value: offset, to: date) ?? date
        }
    }
}

struct CalendarRange: Equatable, Sendable {
    let start: String
    let end: String
    let days: [Date]

    init(_ span: CalendarSpan, around date: Date, calendar: Calendar = LocalDay.calendar) {
        var first = calendar.startOfDay(for: date)
        var count = 1
        if span == .month {
            first = calendar.dateInterval(of: .month, for: date)!.start
            count = calendar.range(of: .day, in: .month, for: first)!.count
        }
        // The web calendar shows Sunday through Saturday, including complete weeks in a month.
        if span != .day {
            let offset = calendar.component(.weekday, from: first) - 1
            first = calendar.date(byAdding: .day, value: -offset, to: first)!
            count = ((count + offset + 6) / 7) * 7
        }
        days = (0..<count).compactMap { calendar.date(byAdding: .day, value: $0, to: first) }
        start = LocalDay.key(first, calendar: calendar)
        end = LocalDay.key(calendar.date(byAdding: .day, value: count, to: first)!, calendar: calendar)
    }

    func saved(in library: Library) -> Bool { start >= library.start && end <= library.end }
}

extension CalendarEntry {
    var title: String { summary.isEmpty ? "(No title)" : summary }

    func interval(in calendar: Calendar) -> DateInterval? {
        guard status != "cancelled",
            let start = allDay ? LocalDay.date(startAt, calendar: calendar) : start,
            let end = allDay ? LocalDay.date(endAt, calendar: calendar) : end
        else { return nil }
        return DateInterval(start: start, end: max(start, end))
    }

    var canRespond: Bool {
        let owner = accountEmail.lowercased()
        return status != "cancelled" && organizer?.lowercased() != owner
            && (calendarId == "primary" || calendarId.lowercased() == owner)
            && attendees.contains { $0.lowercased() == owner }
    }

    var dateLabel: String {
        guard let start, let end else { return startAt + " – " + endAt }
        let calendar = LocalDay.calendar
        let first = start.formatted(date: .abbreviated, time: allDay ? .omitted : .shortened)
        if allDay {
            guard let last = calendar.date(byAdding: .day, value: -1, to: end), last > start else {
                return first + " · All day"
            }
            return first + " – " + last.formatted(date: .abbreviated, time: .omitted) + " · All day"
        }
        let sameDay = calendar.isDate(start, inSameDayAs: end)
        return first + " – " + end.formatted(date: sameDay ? .omitted : .abbreviated, time: .shortened)
    }
}

struct TimedEvent: Identifiable, Sendable {
    let event: CalendarEntry
    let start: Int
    let end: Int
    let continuesBefore: Bool
    let continuesAfter: Bool
    var column = 0
    var columns = 1
    var id: String { event.id }

    // Give even a zero-duration event a visible place on the grid.
    var displayEnd: Int { max(end, start + 15) }
}

struct ScheduleDay: Identifiable, Sendable {
    let date: Date
    var id: Date { date }
    var allDay: [CalendarEntry] = []
    var timed: [TimedEvent] = []
    var events: [CalendarEntry] { allDay + timed.map(\.event) }

    // Reuse a column as soon as it is free. All members of a connected group of
    // overlapping events share the same column count.
    mutating func arrange() {
        var ends: [Int] = []
        var group = 0
        for i in timed.indices {
            if ends.allSatisfy({ $0 <= timed[i].start }) {
                for j in group..<i { timed[j].columns = ends.count }
                ends.removeAll(keepingCapacity: true)
                group = i
            }
            let column = ends.firstIndex(where: { $0 <= timed[i].start }) ?? ends.count
            if column == ends.count { ends.append(0) }
            ends[column] = timed[i].displayEnd
            timed[i].column = column
        }
        for j in group..<timed.count { timed[j].columns = ends.count }
    }
}

enum CalendarSchedule {
    static func minutes(_ date: Date, calendar: Calendar = LocalDay.calendar) -> Int {
        let parts = calendar.dateComponents([.hour, .minute], from: date)
        return parts.hour! * 60 + parts.minute!
    }

    static func layout(
        events: [CalendarEntry], days: [Date], calendar: Calendar = LocalDay.calendar
    ) -> [ScheduleDay] {
        // Parse each timestamp once per range. Date-only events use local midnight.
        let intervals = events.compactMap { event -> (event: CalendarEntry, start: Date, end: Date)? in
            guard let interval = event.interval(in: calendar) else { return nil }
            return (event, interval.start, interval.end)
        }.sorted {
            if $0.start != $1.start { return $0.start < $1.start }
            if $0.end != $1.end { return $0.end > $1.end }
            return $0.event.title.localizedStandardCompare($1.event.title) == .orderedAscending
        }
        return days.map { day in
            let interval = calendar.dateInterval(of: .day, for: day)!
            var result = ScheduleDay(date: day)
            for (event, start, end) in intervals {
                if start >= interval.end { break }
                guard start >= interval.start || end > interval.start else { continue }
                if event.allDay {
                    result.allDay.append(event)
                } else {
                    let from = start < interval.start ? 0 : minutes(start, calendar: calendar)
                    let to = end >= interval.end ? 1440 : minutes(end, calendar: calendar)
                    result.timed.append(
                        TimedEvent(
                            event: event, start: from, end: max(from, to),
                            continuesBefore: start < interval.start, continuesAfter: end > interval.end))
                }
            }
            result.arrange()
            return result
        }
    }
}
