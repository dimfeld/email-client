import SwiftUI

struct CalendarGrid: View {
    let days: [ScheduleDay]
    let span: CalendarSpan
    let date: Date
    let colors: [String: Color]
    let selectedID: String?
    let openDay: (Date) -> Void
    let openEvent: (CalendarEntry) -> Void
    var inMail = false
    @Environment(\.timeZone) private var timeZone

    private var local: Calendar { LocalDay.calendar(in: timeZone) }

    #if os(macOS)
        private let minimumWeekWidth: CGFloat = 320
        private let eventFont = Font.callout
    #else
        private let minimumWeekWidth: CGFloat = 485
        private let eventFont = Font.caption
    #endif

    private var columnDivider: some View {
        Rectangle().fill(.quaternary).frame(width: 1)
    }

    var body: some View {
        GeometryReader { proxy in
            if span == .month {
                month(size: proxy.size)
            } else {
                let width = max(proxy.size.width, days.count == 1 ? 260 : minimumWeekWidth)
                ScrollView(.horizontal) {
                    timeGrid(width: width, height: proxy.size.height)
                        .frame(width: width, height: proxy.size.height)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
        }
    }

    private func month(size: CGSize) -> some View {
        let narrow = size.width < 440
        let rows = max(1, days.count / 7)
        let height = max(narrow ? 56 : 98, (size.height - 30) / CGFloat(rows))
        let columns = Array(repeating: GridItem(.flexible(minimum: 0), spacing: 0), count: 7)
        return VStack(spacing: 0) {
            LazyVGrid(columns: columns, spacing: 0) {
                ForEach(days.prefix(7)) { day in
                    Text(day.date.formatted(.dateTime.weekday(narrow ? .narrow : .abbreviated)))
                        .font(.caption.weight(.medium)).foregroundStyle(.secondary).frame(height: 29)
                }
            }
            Divider()
            ScrollView {
                LazyVGrid(columns: columns, spacing: 0) {
                    ForEach(days) { day in
                        monthCell(day, narrow: narrow, height: height)
                    }
                }
            }.scrollBounceBehavior(.basedOnSize)
        }
    }

    private func monthCell(_ day: ScheduleDay, narrow: Bool, height: CGFloat) -> some View {
        let today = local.isDateInToday(day.date)
        let selected = local.isDate(day.date, inSameDayAs: date)
        let current = local.isDate(day.date, equalTo: date, toGranularity: .month)
        let events = day.events
        let limit = max(1, Int((height - 32) / 22))
        let count = events.count > limit ? limit - 1 : limit
        return VStack(alignment: narrow ? .center : .leading, spacing: 2) {
            Button {
                openDay(day.date)
            } label: {
                Text(day.date.formatted(.dateTime.day()))
                    .font(.callout.weight(today ? .bold : .medium))
                    .frame(minWidth: 24, minHeight: 24)
                    .foregroundStyle(today ? Color.white : current ? Color.primary : Color.secondary)
                    .background(today ? Color.accentColor : .clear, in: Circle())
                    .overlay {
                        if selected && !today { Circle().strokeBorder(Color.accentColor, lineWidth: 1.5) }
                    }
                    .frame(maxWidth: .infinity, alignment: narrow ? .center : .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(day.date.formatted(date: .complete, time: .omitted))
            .accessibilityValue(events.count == 1 ? "1 event" : "\(events.count) events")
            if narrow {
                HStack(spacing: 2) {
                    ForEach(events.prefix(3)) { event in
                        Circle().fill(color(event)).frame(width: 5, height: 5)
                    }
                }.accessibilityHidden(true)
            } else {
                ForEach(events.prefix(count)) { event in
                    chip(event)
                }
                if events.count > limit {
                    Button("+\(events.count - count) more") { openDay(day.date) }
                        .buttonStyle(.borderless).font(.caption)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, narrow ? 1 : 4).padding(.top, 3)
        .frame(maxWidth: .infinity).frame(height: height)
        .background(
            today ? Color.accentColor.opacity(0.06) : current ? .clear : Color.secondary.opacity(0.05)
        )
        .overlay(alignment: .trailing) { columnDivider }
        .overlay(alignment: .bottom) { Divider() }
        .background {
            Color.clear.contentShape(Rectangle()).onTapGesture { openDay(day.date) }
        }
        .clipped()
    }

    private func chip(_ event: CalendarEntry) -> some View {
        Button {
            openEvent(event)
        } label: {
            HStack(spacing: 4) {
                Capsule().fill(color(event)).frame(width: 3)
                ViewThatFits(in: .horizontal) {
                    if !event.allDay, let start = event.start {
                        HStack(spacing: 4) {
                            Text(start, style: .time).foregroundStyle(.secondary)
                            Text(event.title).fontWeight(.medium)
                        }.fixedSize()
                    }
                    Text(event.title).fontWeight(.medium)
                }
            }
            .lineLimit(1).font(eventFont)
            .padding(.trailing, 3)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: 20)
            .background(
                color(event).opacity(event.allDay ? 0.24 : 0.12), in: RoundedRectangle(cornerRadius: 4)
            )
            .overlay { selectedOutline(event) }
        }
        .buttonStyle(.plain)
        .help(event.title + " · " + event.dateLabel)
        .accessibilityLabel(event.title + ", " + event.dateLabel)
    }

    private func color(_ event: CalendarEntry) -> Color { colors[event.calendarKey] ?? .accentColor }

    @ViewBuilder private func selectedOutline(_ event: CalendarEntry) -> some View {
        if event.id == selectedID {
            RoundedRectangle(cornerRadius: 4).strokeBorder(Color.accentColor, lineWidth: 2)
        }
    }

    private let timeWidth: CGFloat = 60
    private let hourHeight: CGFloat = 68

    private struct TimeAnchor: Equatable {
        let dates: [Date]
        let firstEvent: Int?
    }

    private func timeGrid(width: CGFloat, height: CGFloat) -> some View {
        let dayWidth = (width - timeWidth) / CGFloat(max(1, days.count))
        let allDayRows = days.map(\.allDay.count).max() ?? 0
        // Outside the offline range the grid appears before its events arrive.
        let anchor = TimeAnchor(
            dates: days.map(\.date), firstEvent: days.compactMap { $0.timed.first?.start }.min())
        return VStack(spacing: 0) {
            if span == .week {
                HStack(spacing: 0) {
                    Color.clear.frame(width: timeWidth, height: 36)
                    ForEach(days) { day in
                        Button {
                            openDay(day.date)
                        } label: {
                            Group {
                                if dayWidth < 65 {
                                    VStack(spacing: 1) {
                                        Text(day.date.formatted(.dateTime.weekday(.abbreviated))).font(
                                            .caption)
                                        Text(day.date.formatted(.dateTime.day()))
                                    }
                                } else {
                                    Text(day.date.formatted(.dateTime.weekday(.abbreviated).day()))
                                }
                            }
                            .lineLimit(1).minimumScaleFactor(0.8)
                            .font(.callout.bold())
                            .foregroundStyle(local.isDateInToday(day.date) ? Color.accentColor : .primary)
                            .frame(width: dayWidth, height: 36)
                            .contentShape(Rectangle())
                        }.buttonStyle(.plain)
                            .accessibilityLabel(day.date.formatted(date: .complete, time: .omitted))
                    }
                }
                Divider()
            }
            if allDayRows > 0 {
                ScrollView {
                    HStack(alignment: .top, spacing: 0) {
                        Text("All day").foregroundStyle(.secondary).font(.caption).frame(width: timeWidth)
                        ForEach(days) { day in
                            VStack(spacing: 2) {
                                ForEach(day.allDay) { event in chip(event) }
                            }
                            .padding(.horizontal, 2)
                            .frame(width: dayWidth)
                        }
                    }.padding(.vertical, 4)
                }
                .frame(height: min(height * 0.28, CGFloat(allDayRows) * 22 + 8))
                Divider()
            }
            ScrollViewReader { reader in
                ScrollView {
                    HStack(alignment: .top, spacing: 0) {
                        VStack(spacing: 0) {
                            ForEach(0..<24, id: \.self) { hour in
                                Text(hourLabel(hour)).font(.caption).foregroundStyle(.secondary)
                                    .frame(width: timeWidth, height: hourHeight, alignment: .top)
                                    .id(hour)
                            }
                        }
                        ForEach(days) { day in
                            timeColumn(day, width: dayWidth)
                        }
                    }
                }
                .task(id: anchor) {
                    let now = CalendarSchedule.minutes(.now, calendar: local)
                    let first = inMail && local.isDateInToday(date) ? now : (anchor.firstEvent ?? now)
                    reader.scrollTo(max(0, first / 60 - 1), anchor: .top)
                }
            }
        }
    }

    private func hourLabel(_ hour: Int) -> String {
        let sample = LocalDay.calendar.date(from: DateComponents(year: 2000, month: 1, day: 1, hour: hour))!
        return sample.formatted(.dateTime.hour())
    }

    private func timeColumn(_ day: ScheduleDay, width: CGFloat) -> some View {
        let today = local.isDateInToday(day.date)
        return ZStack(alignment: .topLeading) {
            VStack(spacing: 0) {
                ForEach(0..<24, id: \.self) { _ in
                    Divider().frame(height: hourHeight, alignment: .top)
                }
            }
            .frame(width: width)
            .background(today ? Color.accentColor.opacity(0.035) : .clear)
            .overlay(alignment: .leading) { columnDivider }
            if today {
                TimelineView(.periodic(from: .now, by: 60)) { tick in
                    Rectangle().fill(.red).frame(width: width, height: 1)
                        .overlay(alignment: .leading) {
                            Circle().fill(.red).frame(width: 6, height: 6).offset(x: -4)
                        }
                        .offset(
                            y: hourHeight * CGFloat(CalendarSchedule.minutes(tick.date, calendar: local))
                                / 60)
                }.allowsHitTesting(false)
            }
            ForEach(day.timed) { placement in
                eventBlock(placement, width: width)
            }
        }
        .frame(width: width, height: hourHeight * 24, alignment: .topLeading)
    }

    private func eventBlock(_ placement: TimedEvent, width: CGFloat) -> some View {
        let event = placement.event
        let w = width / CGFloat(placement.columns)
        let h = hourHeight * CGFloat(placement.displayEnd - placement.start) / 60
        let compact = w < 66
        return Button {
            openEvent(event)
        } label: {
            VStack(alignment: .leading, spacing: 1) {
                if w >= 34 {
                    Text(event.title).fontWeight(.semibold)
                        .lineLimit(h > 60 && w >= 50 ? 2 : 1)
                        .layoutPriority(1)
                }
                if h >= 34, !compact, let start = event.start {
                    ViewThatFits(in: .horizontal) {
                        if let end = event.end {
                            Text("\(start, style: .time) – \(end, style: .time)").fixedSize()
                        }
                        Text(start, style: .time).lineLimit(1)
                    }
                    .foregroundStyle(.secondary)
                }
                if h > 82, !compact, let location = event.location {
                    Text(location).lineLimit(2).foregroundStyle(.secondary)
                }
            }
            .font(compact ? .caption : eventFont)
            .padding(.leading, 6).padding(.trailing, 2).padding(.vertical, h > 25 ? 2 : 0)
            .frame(width: max(1, w - 2), height: max(1, h - 1), alignment: .topLeading)
            .background(color(event).opacity(0.21))
            .background(.background)
            .overlay(alignment: .leading) { Rectangle().fill(color(event)).frame(width: 3) }
            .clipShape(RoundedRectangle(cornerRadius: 4))
            .contentShape(Rectangle())
            .overlay { selectedOutline(event) }
        }
        .buttonStyle(.plain)
        .help(event.title + " · " + event.dateLabel)
        .accessibilityLabel(event.title + ", " + event.dateLabel)
        .offset(x: w * CGFloat(placement.column) + 1, y: hourHeight * CGFloat(placement.start) / 60)
    }
}
