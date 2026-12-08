import Foundation

struct WeatherAlertForecast: Sendable {
    let current: PlacesForecast.Current?
    let daily: PlacesForecast.Daily?
    let timeZone: TimeZone?
    let resolvedProvider: WeatherProvider?

    init(current: PlacesForecast.Current?, daily: PlacesForecast.Daily?, timeZone: TimeZone?,
         resolvedProvider: WeatherProvider? = nil) {
        self.current = current
        self.daily = daily
        self.timeZone = timeZone
        self.resolvedProvider = resolvedProvider
    }

    init(_ forecast: PlacesForecast) {
        self.init(current: forecast.current, daily: forecast.daily,
                  timeZone: forecast.dailyTimeZone ?? TimeZone(secondsFromGMT: forecast.utcOffsetSeconds),
                  resolvedProvider: forecast.resolvedProvider)
    }
}

@MainActor final class ScheduledAlerts {
    typealias Delivery = (String, String, String, NotificationStyle, URL?) -> Task<Bool, Never>

    private struct ForecastDay: Hashable {
        let location: ForecastLocation
        let start: Date
        let provider: WeatherProvider
    }

    private struct WeatherSchedule: Hashable {
        let ruleID: UUID
        let placeID: UUID
        let timeZone: TimeZone
        let clock: WeatherAlertClock
        let minute: Int
        let content: WeatherAlertContent
        let style: NotificationStyle
    }

    private final class ForecastState {
        var request: Task<Void, Never>?
        var retry = Date.distantPast
        var forecast: (value: WeatherAlertForecast, requestedAt: Date)?
    }

    private final class AdvisoryState {
        var request: Task<Void, Never>?
        var refreshAfter = Date.distantPast
        var advisories: [WeatherAdvisory] = []
    }

    private let settings: UserDefaults
    private let forecast: (ForecastLocation, WeatherProvider) async throws -> WeatherAlertForecast
    private let advisoryFeed: (ForecastLocation) async throws -> [WeatherAdvisory]
    private let enqueueDelivery: Delivery
    private static let deliveryKey = "scheduledAlertDeliveries"
    private static let forecastReuseInterval: TimeInterval = 15 * 60
    private static let weatherDeliveryWindow: TimeInterval = 3 * 3_600
    private var deliveries: [String: Date]
    private var retryAfter: [String: Date] = [:]
    private var pending: Set<String> = []
    private var forecasts: [ForecastDay: ForecastState] = [:]
    private var weatherArmedAt: [WeatherSchedule: Date] = [:]
    private var advisoryStates: [ForecastLocation: AdvisoryState] = [:]

    convenience init(settings: UserDefaults = .standard,
                     forecast: ((ForecastLocation) async throws -> PlacesForecast)? = nil,
                     submit: @escaping (String, String) async -> Bool) {
        self.init(settings: settings, forecast: forecast, submitDetails: { title, body, _, _ in
            await submit(title, body)
        })
    }

    convenience init(settings: UserDefaults = .standard,
                     forecast: ((ForecastLocation) async throws -> PlacesForecast)? = nil,
                     submit: @escaping (String, String, NotificationStyle) async -> Bool) {
        self.init(settings: settings, forecast: forecast, submitDetails: { title, body, style, _ in
            await submit(title, body, style)
        })
    }

    init(settings: UserDefaults = .standard,
         forecast: ((ForecastLocation) async throws -> PlacesForecast)? = nil,
         providerForecast: @escaping (ForecastLocation, WeatherProvider) async throws -> WeatherAlertForecast = {
             location, provider in try await provider.alertForecast(at: location)
         },
         advisoryFeed: @escaping (ForecastLocation) async throws -> [WeatherAdvisory] = { location in
             try await NWSWeatherAdvisories.load(latitude: location.latitude, longitude: location.longitude)
         },
         submitDetails: ((String, String, NotificationStyle, URL?) async -> Bool)? = nil,
         enqueueDelivery: Delivery? = nil) {
        self.settings = settings
        if let forecast {
            self.forecast = { location, _ in try await WeatherAlertForecast(forecast(location)) }
        } else {
            self.forecast = providerForecast
        }
        self.advisoryFeed = advisoryFeed
        self.enqueueDelivery = enqueueDelivery ?? { group, title, body, style, detailsURL in
            if let submitDetails { return Task { await submitDetails(title, body, style, detailsURL) } }
            return LocalNotification.enqueueDelivery(group, title: title, body: body, style: style,
                                                     grouped: true, detailsURL: detailsURL)
        }
        let data = settings.data(forKey: Self.deliveryKey) ?? Data()
        deliveries = (try? JSONDecoder().decode([String: Date].self, from: data)) ?? [:]
    }

    func update(rules: [AlertRule], now: Date, timeZone: TimeZone = .current,
                currentPlace: SavedPlace? = nil) {
        let enabled = rules.filter(\.enabled)
        updateDaylightSaving(rules: enabled.filter { $0.metric == .daylightSaving }, now: now, timeZone: timeZone)

        let weatherRules = enabled.filter { $0.metric.usesWeatherLocation }
        guard !weatherRules.isEmpty else {
            cancelRefresh()
            return
        }
        let saved = PlacesPreferences.places(from: settings.data(forKey: PlacesPreferences.placesKey) ?? Data())
        let selected = PlacesPreferences.usesCurrentLocation(settings) ? currentPlace
            : PlacesPreferences.selectedPlace(in: saved, id: settings.string(forKey: PlacesPreferences.selectionKey) ?? "")
        let temperatureUnit = WeatherTemperatureUnit(defaults: settings)
        let temperatureDecimals = settings.bool(forKey: PlacesWeatherView.temperatureDecimalsKey) ? 1 : 0
        let windUnit = settings.string(forKey: WeatherWindUnit.defaultsKey).flatMap(WeatherWindUnit.init(rawValue:))
            ?? .kilometersPerHour
        let provider = WeatherProvider.selection(in: settings)
        var activeDays: Set<ForecastDay> = []
        var armedSchedules: [WeatherSchedule: Date] = [:]
        var advisoryLocations: Set<ForecastLocation> = []
        for rule in weatherRules {
            let place: SavedPlace?
            switch rule.weatherPlace {
            case .selected: place = selected
            case .current: place = currentPlace
            case .saved(let id): place = saved.first { $0.id == id }
            }
            guard let place, let location = place.forecastLocation else { continue }
            if rule.metric == .weatherAdvisory {
                advisoryLocations.insert(location)
                updateAdvisories(for: rule, at: place, location: location, now: now)
                continue
            }
            var forecastCalendar = Calendar(identifier: .gregorian)
            forecastCalendar.timeZone = location.timeZone
            let day = ForecastDay(location: location, start: forecastCalendar.startOfDay(for: now), provider: provider)
            var scheduleCalendar = forecastCalendar
            let clock = rule.weatherScheduleClock
            if clock == .mac { scheduleCalendar.timeZone = timeZone }
            let schedule = WeatherSchedule(ruleID: rule.id, placeID: place.id, timeZone: scheduleCalendar.timeZone,
                                           clock: clock,
                                           minute: rule.weatherMinute, content: rule.weatherReport,
                                           style: rule.deliveryStyle)
            let armedAt = min(weatherArmedAt[schedule] ?? now, now)
            armedSchedules[schedule] = armedAt
            guard let scheduled = Self.weatherOccurrence(minute: schedule.minute, now: now,
                                                          calendar: scheduleCalendar, clock: clock,
                                                          armedAt: armedAt),
                  scheduled >= armedAt else { continue }
            activeDays.insert(day)
            let key: String
            if clock == .mac {
                let format = Date.ISO8601FormatStyle(dateSeparator: .dash, timeZone: scheduleCalendar.timeZone)
                    .year().month().day()
                let localDay = scheduled.formatted(format)
                key = "\(rule.id)/weather/\(place.id)/mac/\(localDay)"
            } else {
                let scheduledDay = scheduleCalendar.startOfDay(for: scheduled)
                key = "\(rule.id)/weather/\(place.id)/\(Int(scheduledDay.timeIntervalSince1970))"
            }
            guard canDeliver(key, now: now) else { continue }
            let state = forecasts[day] ?? ForecastState()
            forecasts[day] = state
            if let cached = state.forecast,
               (0..<Self.forecastReuseInterval).contains(now.timeIntervalSince(cached.requestedAt)),
               let body = Self.weatherSummary(cached.value, report: rule.weatherReport,
                                              now: now, dayStart: day.start, calendar: forecastCalendar,
                                              macCalendar: clock == .mac ? scheduleCalendar : nil,
                                              temperatureUnit: temperatureUnit,
                                              temperatureDecimals: temperatureDecimals, windUnit: windUnit) {
                let attributedBody: String
                let detailsURL: URL?
                let actualProvider = cached.value.resolvedProvider ?? provider
                switch actualProvider {
                case .accuWeather, .willyWeather, .chinaWeather:
                    let attribution = NSLocalizedString(actualProvider.attribution, comment: "Weather provider attribution")
                    attributedBody = "\(body) · \(attribution)"
                    detailsURL = actualProvider.attributionURL
                case .appleWeather:
                    attributedBody = "\(body) · \(actualProvider.attribution)"
                    detailsURL = nil
                default:
                    attributedBody = body
                    detailsURL = nil
                }
                let report = NSLocalizedString(rule.weatherReport.rawValue, comment: "Scheduled weather report title")
                deliver(key: key, title: "\(place.name) · \(report)", body: attributedBody,
                        for: rule, now: now,
                        detailsURL: detailsURL)
            } else {
                refreshForecast(day, state: state, now: now)
            }
        }
        weatherArmedAt = armedSchedules
        for day in Array(forecasts.keys) where !activeDays.contains(day) {
            forecasts.removeValue(forKey: day)?.request?.cancel()
        }
        for location in Array(advisoryStates.keys) where !advisoryLocations.contains(location) {
            advisoryStates.removeValue(forKey: location)?.request?.cancel()
        }
    }

    private func updateAdvisories(for rule: AlertRule, at place: SavedPlace, location: ForecastLocation, now: Date) {
        let state = advisoryStates[location] ?? AdvisoryState()
        advisoryStates[location] = state
        for advisory in state.advisories where advisory.isActive(at: now) {
            let title = "\(place.name) · \(advisory.event)"
            let body = [advisory.headline, advisory.senderName].compactMap { $0 }
                .first { !$0.isEmpty } ?? "National Weather Service"
            let key = "\(rule.id)/nws/\(advisory.id)"
            deliver(key: key, title: title, body: body, for: rule, now: now,
                    detailsURL: advisory.officialURL)
        }
        guard state.request == nil, now >= state.refreshAfter else { return }
        state.refreshAfter = now.addingTimeInterval(300)
        let advisoryFeed = self.advisoryFeed
        state.request = Task { [weak state] in
            let result: [WeatherAdvisory]
            do {
                result = try await advisoryFeed(location)
            } catch NWSWeatherAdvisories.Failure.outsideCoverage {
                guard !Task.isCancelled, let state else { return }
                state.request = nil
                state.refreshAfter = now.addingTimeInterval(3_600)
                state.advisories = []
                return
            } catch {
                result = []
            }
            guard !Task.isCancelled, let state else { return }
            state.request = nil
            state.advisories = result
        }
    }

    private func refreshForecast(_ day: ForecastDay, state: ForecastState, now: Date) {
        guard state.request == nil, now >= state.retry else { return }
        state.retry = now.addingTimeInterval(300)
        let forecast = self.forecast
        state.request = Task { [weak state] in
            let result = try? await forecast(day.location, day.provider)
            guard !Task.isCancelled, let state else { return }
            state.request = nil
            if let result { state.forecast = (result, now) }
        }
    }

    func cancelRefresh() {
        weatherArmedAt.removeAll()
        for state in forecasts.values { state.request?.cancel() }
        forecasts.removeAll()
        for state in advisoryStates.values { state.request?.cancel() }
        advisoryStates.removeAll()
    }

    private func canDeliver(_ key: String, now: Date) -> Bool {
        deliveries[key] == nil && !pending.contains(key) && now >= retryAfter[key, default: .distantPast]
    }

    private func deliver(key: String, title: String, body: String, for rule: AlertRule, now: Date,
                         detailsURL: URL? = nil) {
        guard canDeliver(key, now: now), let group = rule.notificationGroup else { return }
        pending.insert(key)
        let submission = enqueueDelivery(group, title, body, rule.deliveryStyle, detailsURL)
        Task { [weak self] in
            let accepted = await submission.value
            guard let self else { return }
            self.pending.remove(key)
            if accepted {
                self.deliveries[key] = now
                self.deliveries = self.deliveries.filter { abs(now.timeIntervalSince($0.value)) < 14 * 86_400 }
                if let data = try? JSONEncoder().encode(self.deliveries) {
                    self.settings.set(data, forKey: Self.deliveryKey)
                }
            } else {
                self.retryAfter = self.retryAfter.filter { $0.value > now }
                self.retryAfter[key] = now.addingTimeInterval(300)
            }
        }
    }

    private static func dailyTime(minute: Int, dayStart: Date, calendar: Calendar, clock: WeatherAlertClock,
                                  armedAt: Date) -> Date? {
        let hour = minute / 60
        let minuteOfHour = minute % 60
        let candidate: Date?
        switch clock {
        case .mac:
            candidate = macDailyTime(hour: hour, minute: minuteOfHour, day: dayStart,
                                     calendar: calendar, armedAt: armedAt)
        case .forecastLocation:
            let time = DateComponents(hour: hour, minute: minuteOfHour)
            candidate = calendar.nextDate(after: dayStart.addingTimeInterval(-1), matching: time,
                                          matchingPolicy: .nextTime, repeatedTimePolicy: .first)
        }
        guard let date = candidate, calendar.isDate(date, inSameDayAs: dayStart) else { return nil }
        return date
    }

    private static func macDailyTime(hour: Int, minute: Int, day: Date, calendar: Calendar,
                                     armedAt: Date) -> Date? {
        func wallTime(on date: Date) -> Date? {
            var components = calendar.dateComponents([.year, .month, .day], from: date)
            components.hour = hour
            components.minute = minute
            components.second = 0
            return calendar.date(from: components)
        }

        // A running rule adds a calendar day to the shifted wall time after a daylight-saving gap.
        if armedAt < day,
           let previousDay = calendar.date(byAdding: .day, value: -1, to: day),
           let previousTime = wallTime(on: previousDay) {
            let components = calendar.dateComponents([.hour, .minute], from: previousTime)
            if components.hour != hour || components.minute != minute {
                return calendar.date(byAdding: .day, value: 1, to: previousTime)
            }
        }
        return wallTime(on: day)
    }

    private static func weatherOccurrence(minute: Int, now: Date, calendar: Calendar,
                                          clock: WeatherAlertClock, armedAt: Date) -> Date? {
        let dayStart = calendar.startOfDay(for: now)
        let today = dailyTime(minute: minute, dayStart: dayStart, calendar: calendar, clock: clock, armedAt: armedAt)
        let scheduled: Date?
        if let today, today <= now {
            scheduled = today
        } else if let yesterday = calendar.date(byAdding: .day, value: -1, to: dayStart) {
            scheduled = dailyTime(minute: minute, dayStart: calendar.startOfDay(for: yesterday),
                                  calendar: calendar, clock: clock, armedAt: armedAt)
        } else {
            scheduled = nil
        }
        guard let scheduled, (0...weatherDeliveryWindow).contains(now.timeIntervalSince(scheduled)) else {
            return nil
        }
        return scheduled
    }

    private func updateDaylightSaving(rules: [AlertRule], now: Date, timeZone: TimeZone) {
        let byZone = Dictionary(grouping: rules) { $0.daylightZone(system: timeZone) }
        for (zone, rules) in byZone {
            guard let zone else { continue }
            let immediate = rules.filter { $0.daylightNotice == .atTransition }
            if !immediate.isEmpty,
               let transition = Self.daylightTransition(after: now.addingTimeInterval(-86_400), through: now, in: zone) {
                deliverDaylightSaving(rules: immediate, transition: transition, zone: zone, now: now, atChange: true)
            }

            let advance = rules.filter { $0.daylightNotice != .atTransition }
            guard let maximum = advance.map(\.daylightNotice.rawValue).max(),
                  let transition = Self.daylightTransition(now: now, in: zone, leadDays: maximum) else { continue }
            let secondsUntilTransition = transition.timeIntervalSince(now)
            let due = advance.filter { secondsUntilTransition <= Double($0.daylightNotice.rawValue) * 86_400 }
            deliverDaylightSaving(rules: due, transition: transition, zone: zone, now: now, atChange: false)
        }
    }

    private func deliverDaylightSaving(rules: [AlertRule], transition: Date, zone: TimeZone, now: Date, atChange: Bool) {
        let after = transition.addingTimeInterval(1)
        let begins = zone.isDaylightSavingTime(for: after)
        let date = transition.formatted(Date.FormatStyle(timeZone: zone).weekday().month().day().hour().minute().timeZone())
        var body: String
        switch (atChange, begins) {
        case (true, true): body = String(localized: "Daylight saving time started \(date).")
        case (true, false): body = String(localized: "Daylight saving time ended \(date).")
        case (false, true): body = String(localized: "Daylight saving time starts \(date).")
        case (false, false): body = String(localized: "Daylight saving time ends \(date).")
        }
        let shift = zone.secondsFromGMT(for: after) - zone.secondsFromGMT(for: transition.addingTimeInterval(-1))
        if atChange, shift != 0 {
            let duration = Duration.seconds(abs(shift)).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide))
            let adjustment = shift > 0
                ? String(localized: "Clocks moved forward \(duration).")
                : String(localized: "Clocks moved back \(duration).")
            body += " " + adjustment
        }
        for rule in rules {
            let key = "\(rule.id)/dst/\(zone.identifier)/\(Int(transition.timeIntervalSince1970))"
            deliver(key: atChange ? key + "/transition" : key, title: rule.metric.localizedTitle,
                    body: body, for: rule, now: now)
        }
    }

    static func daylightTransition(now: Date, in zone: TimeZone, leadDays: Int = 1) -> Date? {
        daylightTransition(after: now, through: now.addingTimeInterval(Double(leadDays) * 86_400), in: zone)
    }

    private static func daylightTransition(after start: Date, through end: Date, in zone: TimeZone) -> Date? {
        var cursor = start
        while let next = zone.nextDaylightSavingTimeTransition(after: cursor), next > cursor, next <= end {
            if zone.isDaylightSavingTime(for: next.addingTimeInterval(-1))
                != zone.isDaylightSavingTime(for: next.addingTimeInterval(1)) { return next }
            cursor = next
        }
        return nil
    }

    static func weatherSummary(_ forecast: PlacesForecast, report: WeatherAlertContent,
                               now: Date, dayStart: Date, calendar: Calendar,
                               temperatureUnit: WeatherTemperatureUnit = .celsius,
                               temperatureDecimals: Int = 0,
                               windUnit: WeatherWindUnit = .kilometersPerHour) -> String? {
        weatherSummary(WeatherAlertForecast(forecast), report: report, now: now, dayStart: dayStart,
                       calendar: calendar, temperatureUnit: temperatureUnit,
                       temperatureDecimals: temperatureDecimals, windUnit: windUnit)
    }

    private static func weatherSummary(_ forecast: WeatherAlertForecast, report: WeatherAlertContent,
                                       now: Date, dayStart: Date, calendar: Calendar,
                                       macCalendar: Calendar? = nil,
                                       temperatureUnit: WeatherTemperatureUnit, temperatureDecimals: Int,
                                       windUnit: WeatherWindUnit) -> String? {
        var reportCalendar = calendar
        if macCalendar != nil, let providerZone = forecast.timeZone {
            reportCalendar.timeZone = providerZone
        }
        switch report {
        case .today:
            let forecastDate = macCalendar == nil ? dayStart : now
            return summary(forecast, dayStart: forecastDate, timeZone: reportCalendar.timeZone,
                           temperatureUnit: temperatureUnit, temperatureDecimals: temperatureDecimals)
        case .tomorrow:
            let dayCalendar = macCalendar ?? calendar
            let start = macCalendar?.startOfDay(for: now) ?? dayStart
            guard let tomorrow = dayCalendar.date(byAdding: .day, value: 1, to: start) else { return nil }
            return summary(forecast, dayStart: tomorrow, timeZone: reportCalendar.timeZone,
                           temperatureUnit: temperatureUnit, temperatureDecimals: temperatureDecimals)
        case .current:
            guard let current = forecast.current else { return nil }
            let age = now.timeIntervalSince1970 - Double(current.time)
            guard (-900...3600).contains(age) else { return nil }
            var parts: [String] = []
            if current.hasCondition { parts.append(current.label.localizedName) }
            if let value = current.temperature { parts.append(temperatureUnit.text(value, decimals: temperatureDecimals)) }
            if let feelsLike = current.feelsLike {
                let temperature = temperatureUnit.text(feelsLike, decimals: temperatureDecimals)
                parts.append(String(localized: "Feels like \(temperature)"))
            }
            if let wind = current.wind, wind >= 0, wind.isFinite {
                parts.append(String(localized: "Wind \(windUnit.text(wind))"))
            }
            return parts.isEmpty ? nil : parts.joined(separator: " · ")
        }
    }

    private static func summary(_ forecast: WeatherAlertForecast, dayStart: Date, timeZone: TimeZone,
                                temperatureUnit: WeatherTemperatureUnit, temperatureDecimals: Int) -> String? {
        guard let daily = forecast.daily else { return nil }
        var actualCalendar = Calendar(identifier: .gregorian)
        actualCalendar.timeZone = timeZone
        var forecastCalendar = actualCalendar
        if let forecastZone = forecast.timeZone {
            forecastCalendar.timeZone = forecastZone
        }
        let dateParts: Set<Calendar.Component> = [.year, .month, .day]
        let day = actualCalendar.dateComponents(dateParts, from: dayStart)
        guard let index = daily.time.firstIndex(where: { timestamp in
            let date = Date(timeIntervalSince1970: Double(timestamp))
            return forecastCalendar.dateComponents(dateParts, from: date) == day
        }) else { return nil }

        var parts: [String] = []
        if daily.hasCondition(at: index) { parts.append(daily.label(at: index).localizedName) }
        if let low = daily.low[index] { parts.append(String(localized: "Low \(temperatureUnit.text(low, decimals: temperatureDecimals))")) }
        if let high = daily.high[index] { parts.append(String(localized: "High \(temperatureUnit.text(high, decimals: temperatureDecimals))")) }
        if let chance = daily.precipitation[index] {
            parts.append(String(localized: "Precipitation \((chance / 100).formatted(.percent.precision(.fractionLength(0))))"))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}
