import SwiftUI

enum PrincipalMoonPhase: Int {
    case newMoon, firstQuarter, fullMoon, lastQuarter

    var title: String {
        switch self {
        case .newMoon: "New moon"
        case .firstQuarter: "First quarter"
        case .fullMoon: "Full moon"
        case .lastQuarter: "Last quarter"
        }
    }

    var glyph: some View {
        let fraction = (1 - cos(Double(rawValue) * .pi / 2)) / 2
        return MoonPhaseGlyph(fraction: fraction, limbAngle: self == .lastQuarter ? -.pi / 2 : .pi / 2)
    }
}

struct LunarCalendarMonth {
    struct Event {
        let phase: PrincipalMoonPhase
        let date: Date
    }

    let weeks: [[Date]]
    let events: [Date: Event]

    init(containing month: Date, calendar: Calendar) {
        guard let monthStart = calendar.dateInterval(of: .month, for: month)?.start else {
            weeks = []
            events = [:]
            return
        }
        let weekday = calendar.component(.weekday, from: monthStart)
        let leadingDays = (weekday - calendar.firstWeekday + 7) % 7
        weeks = (0..<6).map { row in
            (0..<7).compactMap { column in
                calendar.date(byAdding: .day, value: row * 7 + column - leadingDays, to: monthStart)
                    .map { calendar.startOfDay(for: $0) }
            }
        }
        var events: [Date: Event] = [:]
        for week in weeks {
            for day in week {
                if let interval = calendar.dateInterval(of: .day, for: day),
                   let event = Self.event(in: interval) {
                    events[interval.start] = event
                }
            }
        }
        self.events = events
    }

    private static func event(in day: DateInterval) -> Event? {
        let startPhase = LunarPosition.phase(at: day.start)
        let nextQuarter = Int(ceil(startPhase * 4))
        let threshold = Double(nextQuarter) / 4
        func continuousPhase(_ date: Date) -> Double {
            let phase = LunarPosition.phase(at: date)
            return phase < startPhase ? phase + 1 : phase
        }
        // The day ends at the next local midnight, which belongs to the following day.
        guard continuousPhase(day.end) > threshold,
              let phase = PrincipalMoonPhase(rawValue: nextQuarter % 4) else { return nil }
        if startPhase == threshold { return Event(phase: phase, date: day.start) }
        var lower = day.start
        var upper = day.end
        while upper.timeIntervalSince(lower) > 1 {
            let middle = lower + upper.timeIntervalSince(lower) / 2
            if continuousPhase(middle) < threshold {
                lower = middle
            } else {
                upper = middle
            }
        }
        return Event(phase: phase, date: lower + upper.timeIntervalSince(lower) / 2)
    }
}

struct PlaceSkyCalendar: View {
    let location: ForecastLocation
    let date: Date
    var showsCurrentDay = true

    @State private var showsCalendar = false
    @State private var selectedDay: Date?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            DisclosureGroup("Moon calendar", isExpanded: $showsCalendar) {
                if showsCalendar {
                    LunarCalendarView(today: date, timeZone: location.timeZone, selectedDay: $selectedDay)
                        .padding(.top, 8)
                }
            }
            .placesCard()
            .onChange(of: showsCalendar) { expanded in
                if !expanded { selectedDay = nil }
            }
            .onChange(of: location.timeZone) { _ in
                selectedDay = nil
            }
            if showsCurrentDay || showsCalendar {
                SkyDayView(location: location, date: selectedDay ?? date, countdownReference: selectedDay == nil ? date : nil)
                    .placesCard()
            }
        }
    }
}

struct LunarCalendarView: View {
    let today: Date
    let timeZone: TimeZone
    @Binding var selectedDay: Date?

    @Environment(\.locale) private var locale
    @AppStorage(PlacesFirstWeekday.preferenceKey) private var firstWeekday: PlacesFirstWeekday = .system
    @State private var displayedMonth: Date?

    private var calendar: Calendar {
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.locale = locale
        return firstWeekday.calendar(from: gregorian, timeZone: timeZone)
    }

    private var format: Date.FormatStyle {
        Date.FormatStyle(locale: locale, calendar: calendar, timeZone: timeZone)
    }

    var body: some View {
        let calendar = calendar
        let month = displayedMonth ?? today
        let selection = calendar.startOfDay(for: selectedDay ?? today)
        let data = LunarCalendarMonth(containing: month, calendar: calendar)

        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                monthButton("Previous month", symbol: "chevron.left", offset: -1, from: month, calendar: calendar)
                Text(month.formatted(format.month(.wide).year()))
                    .font(.callout.weight(.semibold))
                    .frame(maxWidth: .infinity)
                monthButton("Next month", symbol: "chevron.right", offset: 1, from: month, calendar: calendar)
                Button("Today") {
                    displayedMonth = nil
                    selectedDay = nil
                }
            }
            .controlSize(.small)

            Grid(horizontalSpacing: 2, verticalSpacing: 3) {
                GridRow {
                    ForEach(0..<7) { column in
                        let weekday = (calendar.firstWeekday - 1 + column) % 7
                        Text(calendar.veryShortStandaloneWeekdaySymbols[weekday])
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                            .accessibilityLabel(calendar.standaloneWeekdaySymbols[weekday])
                    }
                }
                ForEach(data.weeks.indices, id: \.self) { row in
                    GridRow {
                        ForEach(data.weeks[row], id: \.self) { day in
                            dayButton(day, selected: day == selection,
                                      inDisplayedMonth: calendar.isDate(day, equalTo: month, toGranularity: .month),
                                      event: data.events[day], calendar: calendar)
                        }
                    }
                }
            }

            if data.weeks.contains(where: { $0.contains(selection) }) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(selection.formatted(format.weekday(.wide).month(.abbreviated).day()))
                        .font(.caption.weight(.semibold))
                    if let event = data.events[selection] {
                        Text("\(event.phase.title) · Approx. \(event.date.formatted(format.hour().minute()))")
                    } else if let interval = calendar.dateInterval(of: .day, for: selection),
                              let summary = PlacesMoon.summary(LunarPosition.phase(at: interval.start + interval.duration / 2)) {
                        Text(summary)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .onChange(of: timeZone) { _ in
            displayedMonth = nil
        }
    }

    private func monthButton(_ title: String, symbol: String, offset: Int, from month: Date,
                             calendar: Calendar) -> some View {
        Button {
            let anchor = calendar.dateInterval(of: .month, for: month)?.start ?? month
            displayedMonth = PlacesCalendarNavigation.move(from: anchor, by: offset, byYear: false,
                                                           calendar: calendar)
        } label: {
            Image(systemName: symbol).frame(width: 12)
        }
        .accessibilityLabel(title)
        .help(title)
    }

    private func dayButton(_ day: Date, selected: Bool, inDisplayedMonth: Bool, event: LunarCalendarMonth.Event?,
                           calendar: Calendar) -> some View {
        let dayLabel = day.formatted(format.weekday(.wide).month(.wide).day().year())
        return Button {
            selectedDay = day
        } label: {
            HStack(spacing: 2) {
                Text(calendar.component(.day, from: day).formatted(.number.locale(locale)))
                    .font(.caption.monospacedDigit())
                if let event {
                    event.phase.glyph.scaleEffect(0.65)
                        .frame(width: 10, height: 12)
                        .accessibilityHidden(true)
                }
            }
            .foregroundStyle(inDisplayedMonth || selected ? Color.primary : Color.secondary)
            .frame(maxWidth: .infinity, minHeight: 24)
            .background {
                if selected {
                    RoundedRectangle(cornerRadius: 5).fill(Color.accentColor.opacity(0.2))
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(event.map { "\(dayLabel), \($0.phase.title)" } ?? dayLabel)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(event?.phase.title ?? dayLabel)
    }
}
