import Foundation
import Observation

@MainActor @Observable
final class CalendarNavigation {
    var span: CalendarSpan = .month
    var date: Date
    var selected: CalendarEntry?
    var showingInvitations = false
    var revision = 0
    private var lastToday: Date

    init(now: Date = .now) {
        date = now
        lastToday = now
    }

    func go(to date: Date, span: CalendarSpan? = nil) {
        selected = nil
        showingInvitations = false
        self.date = date
        if let span { self.span = span }
    }

    // Keep a schedule on today across midnight. Leave a chosen day in place.
    func updateToday(_ now: Date, calendar: Calendar) {
        if calendar.isDate(date, inSameDayAs: lastToday), !calendar.isDate(date, inSameDayAs: now) {
            date = now
        }
        lastToday = now
    }
}

// Measure the whole mail window. Measuring the remaining reader width after
// adding the sidebar would cause repeated changes near the width limit.
struct MailSchedulePresentation {
    private(set) var wide = false
    private var showSidebar = true
    var sheet = false

    var sidebar: Bool { wide && showSidebar }

    static func fits(width: Double, compact: Bool) -> Bool { !compact && width >= 1160 }

    mutating func resize(wide: Bool) {
        self.wide = wide
        if wide && sheet {
            sheet = false
            showSidebar = true
        }
    }

    mutating func toggle() {
        if wide { showSidebar.toggle() } else { sheet.toggle() }
    }
}

extension Library {
    func accounts(for account: String?) -> [String] {
        Set(calendars.map(\.accountEmail)).filter { account == nil || $0 == account }.sorted()
    }

    func visibleCalendars(for account: String?, overrides: [String: Bool]?) -> [MailCalendar] {
        calendars.filter { item in
            (account == nil || item.accountEmail == account) && (overrides?[item.id] ?? item.selected)
        }
    }

    func pending(for account: String?, at now: Date, calendar: Calendar = LocalDay.calendar)
        -> [CalendarEntry]
    {
        (invitations ?? []).filter {
            (account == nil || $0.accountEmail == account)
                && ($0.interval(in: calendar)?.end ?? .distantPast) > now
        }
    }
}
