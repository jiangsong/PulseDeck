import SwiftUI
import Combine
import AppKit
import EventKit

enum PlacesCalendarMode: String, CaseIterable, Identifiable {
    case month = "Month"
    case week = "7 days"
    case fortnight = "14 days"

    static let preferenceKey = "PulseDeck.Places.calendarMode"
    var id: Self { self }

    func rollingDates(from today: Date, calendar: Calendar) -> [Date] {
        let count: Int
        switch self {
        case .month: return []
        case .week: count = 7
        case .fortnight: count = 14
        }
        let start = calendar.startOfDay(for: today)
        return (0..<count).compactMap { offset in
            calendar.date(byAdding: .day, value: offset, to: start).map { calendar.startOfDay(for: $0) }
        }
    }

    func selection(_ date: Date?, today: Date, rollingDates: [Date], calendar: Calendar) -> Date {
        guard let date else { return today }
        if self == .month { return date }
        return rollingDates.first { calendar.isDate(date, inSameDayAs: $0) } ?? today
    }
}

@available(macOS 13.0, *)
@MainActor
struct PlacesCalendarView: View {
    static let accessPromptKey = "PulseDeck.Places.showCalendarAccessPrompt"

    let showsEvents: Bool

    @Environment(\.calendar) private var systemCalendar
    @Environment(\.timeZone) private var timeZone
    @Environment(\.locale) private var locale
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(PlacesCalendarMode.preferenceKey) private var mode = PlacesCalendarMode.month
    @AppStorage(PlacesFirstWeekday.preferenceKey) private var firstWeekday = PlacesFirstWeekday.system
    @AppStorage(PlacesCalendarWeek.visibilityKey) private var showsWeekNumbers = false
    @AppStorage(PlacesWeekNumberFormat.preferenceKey) private var weekNumberFormat = PlacesWeekNumberFormat.iso8601
    @AppStorage(PlacesAgendaScope.preferenceKey) private var agendaScope = PlacesAgendaScope.selectedDay
    @AppStorage(PlacesCalendarView.accessPromptKey) private var showsAccessPrompt = true
    @AppStorage(PlacesCalendarVisibility.preferenceKey) private var calendarVisibility = PlacesCalendarVisibility()
    @State private var selectedDay: Date?
    @State private var showsSettings = false
    @State private var calendarLaunchFailed = false
    @StateObject private var events = PlacesEventAccess()

    var body: some View {
        TimelineView(.everyMinute) { context in
            content(at: context.date)
        }
        .onChange(of: mode) { _ in selectedDay = nil }
        .task(id: showsEvents) {
            if showsEvents { events.refreshAuthorization() }
        }
        .onChange(of: scenePhase) { phase in
            if showsEvents && phase == .active { events.refreshAuthorization() }
        }
    }

    private func content(at now: Date) -> some View {
        let today = calendar.startOfDay(for: now)
        let dates = mode.rollingDates(from: today, calendar: calendar)
        let selection = mode.selection(selectedDay, today: today, rollingDates: dates, calendar: calendar)
        let selectionIsExplicit = selectedDay.map { calendar.isDate($0, inSameDayAs: selection) } == true
        return VStack(alignment: .leading, spacing: 14) {
            calendarCard(selection: selection, today: today, rollingDates: dates)
            if showsEvents, events.state.showsAgenda(showingAccessPrompt: showsAccessPrompt),
               let query = agendaScope.query(for: selection, now: now, calendar: calendar,
                                                         selectionIsExplicit: selectionIsExplicit) {
                agenda(for: query, selection: selection)
            }
            HStack {
                Spacer()
                Button {
                    Task {
                        do {
                            try await DefaultCalendarApp.open()
                            calendarLaunchFailed = false
                        } catch {
                            calendarLaunchFailed = true
                        }
                    }
                } label: {
                    Label("Open Calendar", systemImage: "calendar")
                }
                .controlSize(.small)
            }
            if calendarLaunchFailed {
                Text("Couldn’t open the default calendar app.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func calendarCard(selection: Date, today: Date, rollingDates: [Date]) -> some View {
        let displaysWeekNumbers = mode == .month && showsWeekNumbers
        return VStack(alignment: .leading, spacing: 10) {
            Picker("Calendar view", selection: $mode) {
                ForEach(PlacesCalendarMode.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            HStack(spacing: 7) {
                ViewThatFits(in: .horizontal) {
                    Text(calendarTitle(selection: selection, dates: rollingDates)).fixedSize()
                    Text(calendarTitle(selection: selection, dates: rollingDates, month: .abbreviated))
                }
                .font(.system(.title3, design: .serif).weight(.semibold))
                .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 4)
                Button("Today") { selectedDay = nil }
                if mode == .month {
                    monthButton("Previous month", yearTitle: "Previous year", image: "chevron.left",
                                offset: -1, from: selection)
                    monthButton("Next month", yearTitle: "Next year", image: "chevron.right",
                                offset: 1, from: selection)
                }
                Button {
                    showsSettings.toggle()
                } label: {
                    Image(systemName: "gearshape")
                        .frame(width: 20, height: 17)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Calendar options")
                .help("Calendar options")
                .popover(isPresented: $showsSettings) { calendarSettings }
            }
            .controlSize(.small)
            let columns = Array(repeating: GridItem(.flexible(), spacing: 3), count: displaysWeekNumbers ? 8 : 7)
            LazyVGrid(columns: columns, spacing: 4) {
                if mode == .month {
                    if displaysWeekNumbers {
                        Text("#").font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("Week number")
                    }
                    ForEach(0..<7, id: \.self) { offset in
                        let index = (calendar.firstWeekday - 1 + offset) % 7
                        Text(calendar.veryShortStandaloneWeekdaySymbols[index])
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .accessibilityLabel(calendar.standaloneWeekdaySymbols[index])
                    }
                    let weeks = PlacesCalendarWeek.month(containing: selection, calendar: calendar,
                                                        numberFormat: weekNumberFormat)
                    ForEach(weeks.indices, id: \.self) { row in
                        let week = weeks[row]
                        if displaysWeekNumbers {
                            Text(week.number.formatted())
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .accessibilityLabel("Week \(week.number)")
                        }
                        ForEach(week.days.indices, id: \.self) { index in
                            if let date = week.days[index] {
                                dayButton(date, selection: selection, today: today)
                            } else {
                                Color.clear.frame(height: 24).accessibilityHidden(true)
                            }
                        }
                    }
                } else {
                    ForEach(rollingDates, id: \.self) { date in
                        dayButton(date, selection: selection, today: today)
                    }
                }
            }
        }
        .placesCard()
    }

    private var calendarSettings: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("First day of week", selection: $firstWeekday) {
                ForEach(PlacesFirstWeekday.allCases) { Text($0.label(in: calendar)).tag($0) }
            }
            Toggle("Show week numbers", isOn: $showsWeekNumbers)
            Picker("Week number format", selection: $weekNumberFormat) {
                ForEach(PlacesWeekNumberFormat.allCases) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
            }
            .disabled(!showsWeekNumbers)
            if showsEvents {
                Toggle("Show calendar access prompt", isOn: $showsAccessPrompt)
                Picker("Agenda range", selection: $agendaScope) {
                    ForEach(PlacesAgendaScope.allCases) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
                }
                if case .ready = events.state {
                    PlacesCalendarPicker(store: events.store, visibility: $calendarVisibility)
                }
            }
        }
        .padding(14)
        .frame(minWidth: 232)
    }

    private func calendarTitle(selection: Date, dates: [Date], month: Date.FormatStyle.Symbol.Month = .wide) -> String {
        guard let start = dates.first, let end = dates.last else {
            return selection.formatted(dayStyle.month(month).year())
        }
        let shortDate = dayStyle.month(.abbreviated).day()
        return "\(start.formatted(shortDate)) – \(end.formatted(shortDate))"
    }

    private func monthButton(_ title: String, yearTitle: String, image: String,
                             offset: Int, from selection: Date) -> some View {
        func move(byYear: Bool) {
            if let date = PlacesCalendarNavigation.move(from: selection, by: offset, byYear: byYear, calendar: calendar) {
                selectedDay = date
            }
        }
        return Button {
            move(byYear: NSApp.currentEvent?.modifierFlags.contains(.shift) == true)
        } label: {
            Image(systemName: image).frame(width: 20, height: 17)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(title)
        .accessibilityAction(named: Text(yearTitle)) { move(byYear: true) }
        .help("\(title) · Shift-click for \(yearTitle.lowercased())")
    }

    private func dayButton(_ date: Date, selection: Date, today: Date) -> some View {
        let selected = calendar.isDate(date, inSameDayAs: selection)
        let isToday = calendar.isDate(date, inSameDayAs: today)
        return Button {
            selectedDay = date
        } label: {
            VStack(spacing: 2) {
                if mode != .month {
                    Text(date.formatted(dayStyle.weekday(.abbreviated)))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Text(date.formatted(dayStyle.day()))
            }
            .font(.system(.callout, design: .monospaced).weight(isToday || selected ? .bold : .regular))
            .foregroundStyle(selected || isToday ? Color.teal : Color.primary)
            .frame(maxWidth: .infinity, minHeight: mode == .month ? 27 : 41)
            .background(selected ? Color.teal.opacity(0.18) : .clear,
                        in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(date.formatted(dayStyle.weekday(.wide).month(.wide).day().year()))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func agenda(for query: PlacesAgendaQuery, selection: Date) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Group {
                if query.scope == .selectedDay {
                    Text(selection.formatted(dayStyle.weekday(.wide).month(.abbreviated).day()))
                } else {
                    Text(LocalizedStringKey(query.scope.rawValue))
                }
            }
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            switch events.state {
            case .idle, .requesting:
                ProgressView().controlSize(.small).accessibilityLabel("Checking calendar access")
            case .ready:
                PlacesAgenda(store: events.store, query: query, calendar: calendar, locale: locale,
                             visibility: calendarVisibility)
                    .id(selection)
                    .id(query.scope)
            case .needsPermission:
                Text("Show events from your Mac’s calendars.").foregroundStyle(.secondary)
                Button("Enable Calendar Events") { Task { await events.requestAccess() } }
            case .denied:
                Text("Allow calendar access for this app in System Settings → Privacy & Security → Calendars.")
                    .foregroundStyle(.secondary)
            case .unavailable:
                Text("Calendar events are unavailable with this app’s current permissions.")
                    .foregroundStyle(.secondary)
            case .failed(let message):
                Text(message).foregroundStyle(.secondary)
                Button("Try Again") { Task { await events.requestAccess() } }
            }
        }
        .placesCard()
    }

    private var calendar: Calendar {
        firstWeekday.calendar(from: systemCalendar, timeZone: timeZone)
    }

    private var dayStyle: Date.FormatStyle {
        Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
    }
}

@MainActor
enum DefaultCalendarApp {
    private static let subscriptionURL = URL(string: "webcal://localhost")!

    static func applicationURL(in workspace: NSWorkspace = .shared) -> URL? {
        workspace.urlForApplication(toOpen: subscriptionURL)
            ?? workspace.urlForApplication(withBundleIdentifier: "com.apple.iCal")
    }

    static func open(in workspace: NSWorkspace = .shared) async throws {
        guard let application = applicationURL(in: workspace) else { throw CocoaError(.fileNoSuchFile) }
        try await workspace.openApplication(at: application, configuration: NSWorkspace.OpenConfiguration())
    }
}

@available(macOS 13.0, *)
@MainActor
final class PlacesEventAccess: ObservableObject {
    enum State {
        case idle, requesting, ready, needsPermission, denied, unavailable, failed(String)

        func showsAgenda(showingAccessPrompt: Bool) -> Bool {
            if case .ready = self { return true }
            return showingAccessPrompt
        }
    }

    @Published private(set) var state = State.idle
    private(set) lazy var store = EKEventStore()

    func refreshAuthorization() {
        if case .requesting = state { return }
        let status = EKEventStore.authorizationStatus(for: .event)
        if #available(macOS 14, *) {
            switch status {
            case .fullAccess: state = .ready
            case .notDetermined, .writeOnly: state = .needsPermission
            case .denied: state = .denied
            default: state = .unavailable
            }
        } else {
            switch status {
            case .authorized: state = .ready
            case .notDetermined: state = .needsPermission
            case .denied: state = .denied
            default: state = .unavailable
            }
        }
    }

    func requestAccess() async {
        switch state {
        case .needsPermission, .failed: break
        default: return
        }
        let key: String
        if #available(macOS 14, *) { key = "NSCalendarsFullAccessUsageDescription" }
        else { key = "NSCalendarsUsageDescription" }
        guard let description = Bundle.main.object(forInfoDictionaryKey: key) as? String,
              !description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            state = .unavailable
            return
        }

        state = .requesting
        do {
            let granted = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Bool, Error>) in
                let finish: @Sendable (Bool, Error?) -> Void = { granted, error in
                    if let error { continuation.resume(throwing: error) }
                    else { continuation.resume(returning: granted) }
                }
                if #available(macOS 14, *) {
                    store.requestFullAccessToEvents(completion: finish)
                } else {
                    store.requestAccess(to: .event, completion: finish)
                }
            }
            state = .idle
            if granted { store.reset() }
            refreshAuthorization()
            if case .needsPermission = state, !granted { state = .denied }
        } catch {
            state = .idle
            refreshAuthorization()
            if case .needsPermission = state { state = .failed(error.localizedDescription) }
        }
    }
}

@available(macOS 13.0, *)
@MainActor
struct PlacesAgenda: View {
    let store: EKEventStore
    let query: PlacesAgendaQuery
    let calendar: Calendar
    let locale: Locale
    var visibility = PlacesCalendarVisibility()
    @State private var sections: [PlacesAgendaSection]?

    private struct LoadID: Equatable {
        let query: PlacesAgendaQuery
        let visibility: PlacesCalendarVisibility
    }

    var body: some View {
        Group {
            if let sections {
                content(sections)
            } else {
                ProgressView().controlSize(.small).accessibilityLabel("Loading events")
            }
        }
        .task(id: LoadID(query: query, visibility: visibility)) { reload() }
        .onReceive(NotificationCenter.default.publisher(for: .EKEventStoreChanged)
            .receive(on: RunLoop.main)) { _ in reload() }
    }

    @ViewBuilder func content(_ sections: [PlacesAgendaSection]) -> some View {
        if sections.isEmpty {
            Text(LocalizedStringKey(query.scope.emptyMessage))
                .foregroundStyle(.secondary)
        }
        ForEach(sections) { section in
            if query.scope != .selectedDay {
                let style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
                    .weekday(.wide).month(.abbreviated).day()
                Text(section.day.formatted(style))
                    .font(.caption.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
            }
            ForEach(section.entries.indices, id: \.self) { index in
                let entry = section.entries[index]
                HStack(alignment: .top) {
                    Text(entry.title)
                    Spacer()
                    Text(entry.time).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func reload() {
        let calendars = store.calendars(for: .event).filter { visibility.includes($0.calendarIdentifier) }
        guard !calendars.isEmpty else {
            sections = []
            return
        }
        let predicate = store.predicateForEvents(withStart: query.interval.start, end: query.interval.end, calendars: calendars)
        sections = query.sections(for: store.events(matching: predicate), calendar: calendar, locale: locale)
    }
}

@MainActor
struct PlacesCalendarPicker: View {
    let store: EKEventStore
    @Binding var visibility: PlacesCalendarVisibility
    @State private var calendars: [EKCalendar] = []

    var body: some View {
        DisclosureGroup("Calendars in agenda") {
            if calendars.isEmpty {
                Text("No calendars available.").font(.caption).foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(calendars, id: \.calendarIdentifier) { calendar in
                            let id = calendar.calendarIdentifier
                            Toggle(isOn: Binding(
                                get: { visibility.includes(id) },
                                set: { visibility.setIncluded($0, id: id) }
                            )) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(calendar.title)
                                    Text(calendar.source.title).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 5)
                }
                .frame(maxHeight: 165)
            }
        }
        .onAppear(perform: refresh)
        .onReceive(NotificationCenter.default.publisher(for: .EKEventStoreChanged)
            .receive(on: RunLoop.main)) { _ in refresh() }
    }

    private func refresh() {
        calendars = store.calendars(for: .event).sorted {
            ($0.source.title, $0.title, $0.calendarIdentifier) < ($1.source.title, $1.title, $1.calendarIdentifier)
        }
    }
}
