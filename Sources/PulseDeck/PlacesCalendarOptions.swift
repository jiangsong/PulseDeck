import EventKit
import Foundation

enum PlacesFirstWeekday: Int, CaseIterable, Identifiable {
    case system, sunday, monday, tuesday, wednesday, thursday, friday, saturday

    static let preferenceKey = "PulseDeck.Places.firstWeekday"
    var id: Self { self }

    func label(in calendar: Calendar) -> String {
        self == .system ? "System Default" : calendar.standaloneWeekdaySymbols[rawValue - 1]
    }

    func calendar(from system: Calendar, timeZone: TimeZone) -> Calendar {
        var calendar = system
        calendar.timeZone = timeZone
        if self != .system { calendar.firstWeekday = rawValue }
        return calendar
    }
}

enum PlacesWeekNumberFormat: String, CaseIterable, Identifiable {
    case iso8601 = "ISO-8601"
    case northAmerica = "North America"

    static let preferenceKey = "PulseDeck.Places.weekNumberFormat"
    var id: Self { self }

    func calendar(in timeZone: TimeZone) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        calendar.firstWeekday = self == .iso8601 ? 2 : 1
        calendar.minimumDaysInFirstWeek = self == .iso8601 ? 4 : 1
        return calendar
    }
}

struct PlacesCalendarWeek {
    static let visibilityKey = "PulseDeck.Places.showWeekNumbers"
    let number: Int
    let days: [Date?]

    static func month(containing date: Date, calendar: Calendar,
                      numberFormat: PlacesWeekNumberFormat? = nil) -> [Self] {
        guard let start = calendar.dateInterval(of: .month, for: date)?.start,
              let days = calendar.range(of: .day, in: .month, for: start) else { return [] }
        let weekday = calendar.component(.weekday, from: start)
        let padding = (weekday - calendar.firstWeekday + 7) % 7
        let dates = Array<Date?>(repeating: nil, count: padding) + (0..<days.count).map {
            calendar.date(byAdding: .day, value: $0, to: start)
        }
        let numberingCalendar = numberFormat?.calendar(in: calendar.timeZone) ?? calendar
        return stride(from: 0, to: dates.count, by: 7).compactMap { index in
            let row = Array(dates[index..<min(index + 7, dates.count)])
            guard let rowStart = calendar.date(byAdding: .day, value: index - padding, to: start) else {
                return nil
            }
            return Self(number: numberingCalendar.component(.weekOfYear, from: rowStart), days: row)
        }
    }
}

enum PlacesCalendarNavigation {
    static func move(from date: Date, by offset: Int, byYear: Bool, calendar: Calendar) -> Date? {
        calendar.date(byAdding: byYear ? .year : .month, value: offset, to: date)
    }
}

struct PlacesCalendarVisibility: RawRepresentable, Equatable {
    static let preferenceKey = "PulseDeck.Places.hiddenCalendars"
    private var hidden: Set<String> = []

    init() {}

    init?(rawValue: String) {
        guard let identifiers = try? JSONDecoder().decode([String].self, from: Data(rawValue.utf8)) else {
            return nil
        }
        hidden = Set(identifiers.filter { !$0.isEmpty })
    }

    var rawValue: String {
        let data = (try? JSONEncoder().encode(hidden.sorted())) ?? Data("[]".utf8)
        return String(decoding: data, as: UTF8.self)
    }

    func includes(_ id: String) -> Bool { !hidden.contains(id) }

    mutating func setIncluded(_ included: Bool, id: String) {
        if included { hidden.remove(id) } else { hidden.insert(id) }
    }
}

enum PlacesAgendaScope: String, CaseIterable, Identifiable {
    case selectedDay = "Selected day"
    case next24Hours = "Next 24 hours"
    case next48Hours = "Next 48 hours"
    case next3Days = "Next 3 days"
    case next5Days = "Next 5 days"

    static let preferenceKey = "PulseDeck.Places.agendaScope"
    var id: Self { self }

    func query(for selection: Date, now: Date, calendar: Calendar,
               selectionIsExplicit: Bool = false) -> PlacesAgendaQuery? {
        let isToday = calendar.isDate(selection, inSameDayAs: now)
        switch self {
        case .next24Hours where isToday && !selectionIsExplicit:
            return PlacesAgendaQuery(interval: DateInterval(start: now, duration: 24 * 3600), scope: self)
        case .next48Hours where isToday:
            return PlacesAgendaQuery(interval: DateInterval(start: now, duration: 48 * 3600), scope: self)
        case .next3Days, .next5Days:
            let start = calendar.startOfDay(for: selection)
            let days = self == .next3Days ? 3 : 5
            guard let lastDay = calendar.date(byAdding: .day, value: days, to: start) else { return nil }
            let end = calendar.startOfDay(for: lastDay)
            return PlacesAgendaQuery(interval: DateInterval(start: start, end: end), scope: self)
        default:
            return calendar.dateInterval(of: .day, for: selection).map {
                PlacesAgendaQuery(interval: $0, scope: .selectedDay)
            }
        }
    }

    var emptyMessage: String {
        switch self {
        case .selectedDay: return "No events on this day."
        case .next24Hours: return "No events in the next 24 hours."
        case .next48Hours: return "No events in the next 48 hours."
        case .next3Days, .next5Days: return "No events in this date range."
        }
    }
}

struct PlacesAgendaQuery: Equatable {
    let interval: DateInterval
    let scope: PlacesAgendaScope

    func sections(for events: [EKEvent], calendar: Calendar, locale: Locale) -> [PlacesAgendaSection] {
        let style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
            .hour().minute()
        let matching = events.filter { event in
            guard event.status != .canceled, let start = event.startDate, let end = event.endDate else { return false }
            if event.attendees?.contains(where: { $0.isCurrentUser && $0.participantStatus == .declined }) == true {
                return false
            }
            return start < interval.end && (end > interval.start || (end == start && start >= interval.start))
        }
        let groupsEachDay = scope == .next3Days || scope == .next5Days
        var eventsByDay: [Date: [EKEvent]] = [:]
        for event in matching {
            var day = calendar.startOfDay(for: max(event.startDate, interval.start))
            eventsByDay[day, default: []].append(event)
            let end = min(event.endDate, interval.end)
            while groupsEachDay, let next = calendar.dateInterval(of: .day, for: day)?.end, next < end {
                eventsByDay[next, default: []].append(event)
                day = next
            }
        }
        return eventsByDay.keys.sorted().map { day in
            let entries = eventsByDay[day, default: []]
                .sorted {
                    if $0.isAllDay != $1.isAllDay { return $0.isAllDay }
                    return $0.compareStartDate(with: $1) == .orderedAscending
                }
                .map { event in
                    let time: String
                    if event.isAllDay { time = "All day" }
                    else if event.startDate < max(day, interval.start) {
                        time = scope == .next24Hours || scope == .next48Hours ? "In progress" : "Continues"
                    }
                    else { time = event.startDate.formatted(style) }
                    return PlacesAgendaSection.Entry(title: event.title ?? "Untitled event", time: time)
                }
            return PlacesAgendaSection(day: day, entries: entries)
        }
    }
}

struct PlacesAgendaSection: Identifiable {
    struct Entry {
        let title: String
        let time: String
    }

    let day: Date
    let entries: [Entry]
    var id: Date { day }
}
