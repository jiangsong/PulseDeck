import AppKit
import SwiftUI

@available(macOS 13.0, *)
@MainActor
struct PlacesWeatherView: View {
    let location: ForecastLocation
    let astronomy: Bool

    init(location: ForecastLocation, astronomy: Bool = false) {
        self.location = location
        self.astronomy = astronomy
    }

    @AppStorage(WeatherForecastMetric.defaultsKey) private var forecastMetric = WeatherForecastMetric.temperature
    @AppStorage(WeatherForecastMetric.dateKey) private var showForecastDates = true
    @AppStorage(DailyForecastText.defaultsKey) private var dailyForecastText = DailyForecastText.long
    @AppStorage(WeatherTemperatureUnit.defaultsKey) private var temperatureUnit = WeatherTemperatureUnit.celsius
    @AppStorage(WeatherWindUnit.defaultsKey) private var windUnit = WeatherWindUnit.kilometersPerHour
    @AppStorage(WeatherPressureUnit.defaultsKey) private var pressureUnit = WeatherPressureUnit.hectopascals
    @AppStorage(WeatherVisibilityUnit.defaultsKey) private var visibilityUnit = WeatherVisibilityUnit.kilometers
    @AppStorage(WeatherPrecipitationUnit.defaultsKey) private var precipitationUnit = WeatherPrecipitationUnit.metric
    @AppStorage(Self.temperatureDecimalsKey) private var showTemperatureDecimals = false
    @AppStorage(WeatherRefreshInterval.defaultsKey) private var refreshInterval = WeatherRefreshInterval.standard
    @AppStorage(WeatherProvider.defaultsKey) private var weatherProvider = WeatherProvider.automatic
    @AppStorage(PanelLayout.defaultsKey) private var panelLayout = PanelLayout()
    private var panelPreference = WeatherPanelSourcePreference()
    @Environment(\.colorScheme) private var colorScheme
    @State private var optionHeld = false
    @State private var modifierMonitor: Any?
    @State private var loadedForecast: PlacesForecast?
    @State private var loadFailure: String?
    @State private var requestProvider = WeatherProvider.openMeteo
    @State private var requestSource = WeatherPanelSource.shared
    @State private var isLoading = true
    @State private var refreshID = 0
    @State private var lastManualRefresh = 0
    @State private var selectedHour: Int?
    @State private var selectedNight: Date?
    @State private var optics: AstronomyOptics?
    @State private var selectedSkyDay: Int?

    static let temperatureDecimalsKey = "PulseDeck.Weather.showTemperatureDecimals"

    private struct RefreshTrigger: Equatable {
        let interval: WeatherRefreshInterval
        let manual: Int
        let provider: WeatherProvider
        let panelSource: WeatherPanelSource
    }

    private var panelSource: WeatherPanelSource { astronomy ? .shared : panelPreference.selection }
    private var usesAccuWeather: Bool { provider == .accuWeather }
    private var usesWillyWeather: Bool { displayedProvider == .willyWeather }
    private var displayedProvider: WeatherProvider {
        (matchesRequest ? loadedForecast?.resolvedProvider : nil) ?? provider
    }
    private var reportsObservations: Bool {
        usesAccuWeather || usesWillyWeather || displayedProvider == .environmentCanada || displayedProvider == .chinaWeather
    }
    private var provider: WeatherProvider {
        switch panelSource {
        case .accuWeather: return .accuWeather
        case .willyWeather: return .willyWeather
        case .shared: return astronomy ? .openMeteo : weatherProvider
        }
    }
    private var matchesRequest: Bool { requestProvider == provider && requestSource == panelSource }
    private var forecastTimeZone: TimeZone {
        if matchesRequest,
           let zone = loadedForecast?.dailyTimeZone { return zone }
        return location.timeZone
    }

    private var refreshTrigger: RefreshTrigger {
        RefreshTrigger(interval: astronomy ? .quarterHourly : refreshInterval, manual: refreshID,
                       provider: provider, panelSource: panelSource)
    }

    var body: some View {
        let forecast = matchesRequest ? loadedForecast : nil
        let failure = matchesRequest ? loadFailure : nil
        let isLoading = matchesRequest ? self.isLoading : refreshTrigger.interval != .off
        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                if usesAccuWeather {
                    AccuWeatherAttribution()
                } else if usesWillyWeather {
                    WillyWeatherAttribution()
                } else {
                    attribution(forecast?.sourceAttribution)
                }
                Spacer()
                if isLoading && forecast != nil {
                    ProgressView().controlSize(.small).accessibilityLabel("Refreshing forecast")
                }
                if !astronomy {
                    Menu {
                        Picker("Weather panel source", selection: panelPreference.binding) {
                            ForEach(WeatherPanelSource.allCases) { source in
                                Text(source.label).tag(source)
                                    .disabled(source == .willyWeather && !WillyWeatherAttribution.isAvailable)
                            }
                        }
                        if panelSource == .shared {
                            Picker("Weather provider", selection: $weatherProvider) {
                                ForEach(WeatherProvider.allCases) { source in
                                    Text(LocalizedStringKey(source.label)).tag(source)
                                        .disabled(source == .willyWeather && !WillyWeatherAttribution.isAvailable)
                                }
                            }
                        }
                        Picker("Forecast graph", selection: $forecastMetric) {
                            ForEach(WeatherForecastMetric.allCases) { metric in
                                Text(LocalizedStringKey(metric.rawValue)).tag(metric)
                            }
                        }
                        Toggle("Show forecast dates", isOn: $showForecastDates)
                        Picker("Daily forecast text", selection: $dailyForecastText) {
                            ForEach(DailyForecastText.allCases) { mode in
                                Text(LocalizedStringKey(mode.label)).tag(mode)
                            }
                        }
                        Toggle("Show temperature decimals", isOn: $showTemperatureDecimals)
                        Picker("Temperature unit", selection: $temperatureUnit) {
                            ForEach(WeatherTemperatureUnit.allCases) { unit in
                                Text(LocalizedStringKey(unit.label)).tag(unit)
                            }
                        }
                        Picker("Wind speed unit", selection: $windUnit) {
                            ForEach(WeatherWindUnit.allCases, id: \.self) { unit in
                                Text(LocalizedStringKey(unit.rawValue)).tag(unit)
                            }
                        }
                        Picker("Pressure unit", selection: $pressureUnit) {
                            ForEach(WeatherPressureUnit.allCases, id: \.self) { unit in
                                Text(LocalizedStringKey(unit.rawValue)).tag(unit)
                            }
                        }
                        Picker("Visibility unit", selection: $visibilityUnit) {
                            ForEach(WeatherVisibilityUnit.allCases, id: \.self) { unit in
                                Text(LocalizedStringKey(unit.rawValue)).tag(unit)
                            }
                        }
                        Picker("Precipitation unit", selection: $precipitationUnit) {
                            ForEach(WeatherPrecipitationUnit.allCases, id: \.self) { unit in
                                Text(LocalizedStringKey(unit.rawValue)).tag(unit)
                            }
                        }
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                    }
                    .controlSize(.small)
                    .fixedSize()
                    .accessibilityLabel("Forecast display")
                    .help("Forecast display")
                }
                Button {
                    refreshID += 1
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .controlSize(.small)
                .accessibilityLabel("Refresh forecast")
                .help("Refresh forecast")
                .disabled(isLoading)
            }

            if let failure {
                VStack(alignment: .leading, spacing: 7) {
                    let title: LocalizedStringKey = forecast == nil ? "Forecast unavailable" : "Couldn’t refresh forecast"
                    Text(title)
                        .font(.headline)
                    Text(failure).foregroundStyle(.secondary)
                    Button("Try Again") { refreshID += 1 }.disabled(isLoading)
                }
                .placesCard()
            }

            if let forecast {
                TimelineView(.everyMinute) { context in
                    if astronomy {
                        astronomyForecast(forecast, now: context.date, optics: optics)
                    } else {
                        weatherForecast(forecast, now: context.date, metric: forecastMetric,
                                        showDates: showForecastDates,
                                        unit: optionHeld ? temperatureUnit.alternate : temperatureUnit,
                                        temperatureDecimals: showTemperatureDecimals ? 1 : 0, layout: panelLayout,
                                        dailyText: dailyForecastText)
                    }
                }
            } else if isLoading {
                ProgressView("Loading forecast…").placesCard()
            } else if failure == nil {
                Text("Automatic weather updates are off. Use Refresh forecast to load it.")
                    .foregroundStyle(.secondary)
                    .placesCard()
            }

            if astronomy {
                TimelineView(.everyMinute) { context in
                    if forecast == nil {
                        astronomyOpticsForecast(optics, now: context.date)
                    }
                    PlaceSkyCalendar(location: location, date: context.date, showsCurrentDay: false)
                }
            }
        }
        .onAppear {
            guard !astronomy, modifierMonitor == nil else { return }
            optionHeld = NSEvent.modifierFlags.contains(.option)
            modifierMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { event in
                optionHeld = event.modifierFlags.contains(.option)
                return event
            }
        }
        .onDisappear {
            if let modifierMonitor {
                NSEvent.removeMonitor(modifierMonitor)
                self.modifierMonitor = nil
            }
            optionHeld = false
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            optionHeld = false
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            guard modifierMonitor != nil else { return }
            optionHeld = NSEvent.modifierFlags.contains(.option)
        }
        .task(id: refreshTrigger) {
            let trigger = refreshTrigger
            if requestProvider != trigger.provider || requestSource != trigger.panelSource {
                loadedForecast = nil
                loadFailure = nil
                selectedHour = nil
                selectedSkyDay = nil
                requestProvider = trigger.provider
                requestSource = trigger.panelSource
            }
            let manual = trigger.manual != lastManualRefresh
            lastManualRefresh = trigger.manual
            guard manual || trigger.interval != .off else {
                self.isLoading = false
                loadFailure = nil
                return
            }
            while !Task.isCancelled {
                await refresh(trigger)
                guard let seconds = trigger.interval.seconds else { return }
                do {
                    try await Task.sleep(for: .seconds(seconds))
                } catch { return }
            }
        }
        .task(id: refreshID) {
            guard astronomy else { return }
            while !Task.isCancelled {
                if let result = try? await AstronomyOptics.load(location), !Task.isCancelled {
                    optics = result
                }
                do {
                    try await Task.sleep(for: .seconds(60 * 60))
                } catch { return }
            }
        }
    }

    private func refresh(_ trigger: RefreshTrigger) async {
        isLoading = true
        loadFailure = nil
        do {
            let result: PlacesForecast
            if astronomy {
                result = try await PlacesForecast.load(location, astronomy: true)
            } else {
                result = try await trigger.provider.forecast(at: location)
            }
            guard !Task.isCancelled else { return }
            loadedForecast = result
        } catch {
            guard !Task.isCancelled else { return }
            loadFailure = error is DecodingError
                ? String(localized: "The forecast arrived in an unexpected format.")
                : error.localizedDescription
        }
        isLoading = false
    }

    @ViewBuilder private func attribution(_ source: PlacesForecast.SourceAttribution?) -> some View {
        let provider = displayedProvider
        if let url = source?.legalURL ?? provider.attributionURL {
            Link(destination: url) {
                if let source {
                    AsyncImage(url: colorScheme == .dark ? source.lightMarkURL : source.darkMarkURL) { phase in
                        if let mark = phase.image {
                            mark.resizable().scaledToFit().frame(height: 14)
                        } else {
                            Text(LocalizedStringKey(provider.attribution))
                        }
                    }
                    .accessibilityLabel(Text(LocalizedStringKey(provider.attribution)))
                } else {
                    Text(LocalizedStringKey(provider.attribution))
                }
            }
            .font(.caption)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    func weatherForecast(_ forecast: PlacesForecast, now: Date,
                         metric: WeatherForecastMetric, showDates: Bool,
                         unit: WeatherTemperatureUnit = .celsius, temperatureDecimals: Int = 0,
                         layout: PanelLayout = PanelLayout(), dailyText: DailyForecastText = .long) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(layout.visible(.weather)) { section in
                switch section {
                case .currentWeather:
                    current(forecast.current, unit: unit, decimals: temperatureDecimals)
                case .hourlyForecast:
                    hourly(forecast.hourly, now: now, metric: metric, showDates: showDates,
                           unit: unit, decimals: temperatureDecimals)
                case .dailyForecast:
                    daily(forecast, now: now, metric: metric, showDates: showDates, unit: unit,
                          decimals: temperatureDecimals, textMode: dailyText)
                default:
                    EmptyView()
                }
            }
            sky(forecast, now: now)
        }
    }

    private func current(_ conditions: PlacesForecast.Current, unit: WeatherTemperatureUnit, decimals: Int) -> some View {
        let weather = conditions.label
        let temperature = unit.text(conditions.temperature, decimals: decimals)
        return VStack(alignment: .leading, spacing: 9) {
            heading("Current conditions")
            HStack(spacing: 11) {
                Image(systemName: weather.symbol).font(.title2).foregroundStyle(Color.teal)
                    .accessibilityHidden(true)
                Text(temperature)
                    .font(.system(.largeTitle, design: .monospaced).weight(.medium))
                    .accessibilityLabel("Temperature \(temperature)")
                Spacer()
                VStack(alignment: .trailing, spacing: 4) {
                    Text(weather.localizedName).font(.callout.weight(.semibold))
                    Text("Feels like \(unit.text(conditions.feelsLike, decimals: decimals))")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            detail("Humidity", percent(conditions.humidity))
            detail("Wind", wind(conditions.wind, direction: conditions.windDirection))
            detail("Dew point", unit.text(conditions.dewPoint, decimals: decimals))
            detail(reportsObservations ? "Barometric pressure" : "Sea-level pressure",
                   pressureUnit.text(conditions.pressure))
            detail("Visibility", visibilityUnit.text(conditions.visibility))
            detail("UV index", uv(conditions.uvIndex))
            detail(reportsObservations ? "Observation time" : "Model time",
                   time(conditions.time))
        }
        .placesCard()
    }

    private func hourly(_ hours: PlacesForecast.Hourly, now: Date,
                        metric: WeatherForecastMetric, showDates: Bool, unit: WeatherTemperatureUnit,
                        decimals: Int) -> some View {
        let usesModel = displayedProvider == .chinaWeather && !hours.time.isEmpty
        let upcoming = hours.upcoming(from: now)
        let indices = usesModel ? upcoming.filter { Double(hours.time[$0]) < now.timeIntervalSince1970 + 24 * 3600 }
            : Array(upcoming.prefix(24))
        return VStack(alignment: .leading, spacing: 9) {
            heading(usesAccuWeather ? "Next 12 hours" : "Next 24 hours")
            if usesModel {
                Link("7Timer! · 3-hour model estimates", destination: URL(string: "https://www.7timer.info/doc.php")!)
                    .font(.caption)
            }
            if indices.isEmpty {
                Text(displayedProvider == .chinaWeather ? "Hourly weather is unavailable from this source."
                                                            : "No upcoming hours in this forecast.")
                    .foregroundStyle(.secondary)
            } else if let selected = indices.first(where: { hours.time[$0] == selectedHour }) ?? indices.first {
                WeatherForecastChart(series: .hourly(hours, indices: indices, metric: metric, temperatureUnit: unit),
                                     zone: forecastTimeZone, showDates: showDates, temperatureDecimals: decimals)
                ScrollView(.horizontal) {
                    HStack(spacing: 8) {
                        ForEach(indices, id: \.self) { index in
                            let weather = hours.label(at: index)
                            Button {
                                selectedHour = hours.time[index]
                            } label: {
                                VStack(spacing: 6) {
                                    Text(time(hours.time[index])).font(.caption).foregroundStyle(.secondary)
                                    Image(systemName: weather.symbol).foregroundStyle(Color.teal)
                                        .accessibilityLabel(weather.localizedName)
                                    Text(unit.text(hours.temperature[index], decimals: decimals))
                                        .font(.callout.monospacedDigit())
                                    Label(percent(hours.precipitation[index]), systemImage: "drop")
                                        .font(.caption).foregroundStyle(.secondary)
                                        .accessibilityLabel("Precipitation chance \(percent(hours.precipitation[index]))")
                                }
                                .frame(minWidth: 70)
                                .padding(.vertical, 8)
                                .background(selected == index ? Color.teal.opacity(0.18) : Color.primary.opacity(0.045),
                                            in: RoundedRectangle(cornerRadius: 8))
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(selected == index ? .isSelected : [])
                        }
                    }
                    .padding(.bottom, 5)
                }
                detail("Wind", wind(hours.wind?[selected], range: hours.windSpeedRanges?[selected],
                                    direction: hours.windDirection?[selected]))
                detail("Cloud cover", percent(hours.cloudCover[selected]))
                detail("Humidity", percent(hours.humidity?[selected]))
                detail("Dew point", unit.text(hours.dewPoint?[selected], decimals: decimals))
                detail("Sea-level pressure", pressureUnit.text(hours.pressure?[selected]))
                detail("Visibility", visibilityUnit.text(hours.visibility[selected]))
                precipitationDetails(hours.precipitationMillimeters?[selected], snowfall: hours.snowfallCentimeters?[selected])
                detail("UV index", uv(hours.uvIndex?[selected]))
            }
        }
        .placesCard()
    }

    private func daily(_ forecast: PlacesForecast, now: Date, metric: WeatherForecastMetric,
                       showDates: Bool, unit: WeatherTemperatureUnit, decimals: Int,
                       textMode: DailyForecastText) -> some View {
        let days = forecast.daily
        let weekdayStyle = Date.FormatStyle(timeZone: forecastTimeZone).weekday(.abbreviated)
        let dateStyle = weekdayStyle.month(.abbreviated).day()
        return VStack(alignment: .leading, spacing: 9) {
            heading(days.time.count == 7 ? "7-day forecast" : "Daily forecast")
            WeatherForecastChart(series: .daily(forecast, zone: forecastTimeZone, metric: metric, temperatureUnit: unit),
                                 zone: forecastTimeZone, showDates: showDates, temperatureDecimals: decimals)
            ForEach(days.time.indices, id: \.self) { index in
                let weather = days.label(at: index)
                let day = days.time[index]
                // Anchor inside the day so an offset change near midnight cannot shift the date.
                let localDay = date(day).addingTimeInterval(12 * 3_600)
                let low = unit.text(days.low[index], decimals: decimals)
                let high = unit.text(days.high[index], decimals: decimals)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(localDay.formatted(showDates ? dateStyle : weekdayStyle))
                            .accessibilityLabel(localDay.formatted(dateStyle))
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Image(systemName: weather.symbol).foregroundStyle(Color.teal)
                            .accessibilityLabel(weather.localizedName)
                            .help(weather.localizedName)
                        Text("\(low) / \(high)")
                            .font(.callout.monospacedDigit())
                            .accessibilityLabel("Low \(low), high \(high)")
                        Label(percent(days.precipitation[index]), systemImage: "drop")
                            .font(.caption).foregroundStyle(.secondary)
                            .accessibilityLabel("Precipitation chance \(percent(days.precipitation[index]))")
                        Button {
                            selectedSkyDay = selectedSkyDay == day ? nil : day
                        } label: {
                            Image(systemName: selectedSkyDay == day ? "sun.horizon.fill" : "sun.horizon")
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Sun and moon on \(localDay.formatted(dateStyle))")
                        .help("Sun and moon times")
                    }
                    if let text = days.forecastText(at: index, mode: textMode) {
                        Text(verbatim: text)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    precipitationDetails(days.precipitationMillimeters?[index],
                                         rainfall: days.rainfallAmounts?[index], snowfall: days.snowfallCentimeters?[index])
                    if days.windMax?[index] != nil || days.uvMax?[index] != nil {
                        detail("Peak wind", windUnit.text(days.windMax?[index]))
                        detail("Dominant wind direction", windDirection(days.windDirection?[index]) ?? "—")
                        detail("Peak UV index", uv(days.uvMax?[index]))
                    }
                }
                .accessibilityElement(children: .contain)
                if selectedSkyDay == day {
                    SkyDayView(location: location, date: localDay, countdownReference: now)
                        .padding(.vertical, 6)
                }
                if index != days.time.indices.last { Divider() }
            }
        }
        .placesCard()
    }

    @ViewBuilder private func precipitationDetails(_ amount: Double?, rainfall: RainfallAmount? = nil,
                                                    snowfall: Double?) -> some View {
        if let rainfall {
            detail("Precipitation amount", precipitationUnit.rainfall(rainfall))
        } else if let amount, amount.isFinite, amount >= 0 {
            detail("Precipitation amount", precipitationUnit.precipitation(amount))
        }
        if let snowfall, snowfall.isFinite, snowfall > 0 {
            detail("Snowfall", precipitationUnit.snowfall(snowfall))
        }
    }

    private func sky(_ forecast: PlacesForecast, now: Date, night: AstronomyNight? = nil) -> some View {
        let days = forecast.daily
        let hours = forecast.hourly
        let upcoming = hours.upcoming(from: now)
        let darkHours = Array(upcoming.drop(while: { hours.isDay[$0] != 0 })
            .prefix(while: { hours.isDay[$0] == 0 }).prefix(4))

        return VStack(alignment: .leading, spacing: 9) {
            if provider == .environmentCanada {
                SkyDayView(location: location, date: now, countdownReference: now)
            } else if let index = skyDay(in: forecast, now: night?.id ?? now) {
                heading("Sun & moon")
                if night == nil { detail("Sunrise", time(days.sunrise[index])) }
                detail("Sunset", time(days.sunset[index]))
                if night == nil { detail("Daylight", daylight(days.daylight[index])) }
                if night != nil, index + 1 < days.time.count {
                    detail("Next morning’s sunrise", time(days.sunrise[index + 1]))
                }
                detail("Moonrise", time(days.moonrise[index]))
                detail("Moonset", time(days.moonset[index]))
                detail("Moon phase", PlacesMoon.summary(days.moonPhase[index]) ?? String(localized: "Unavailable"))
            } else {
                heading("Sun & moon")
                Text("Sun and moon data unavailable.").foregroundStyle(.secondary)
            }
            if !astronomy {
                Divider().padding(.vertical, 3)
                heading("Stargazing")
                if darkHours.isEmpty {
                    Text("No upcoming nighttime hours are available.").foregroundStyle(.secondary)
                } else {
                    ForEach(darkHours, id: \.self) { index in
                        nightRow(hours, index: index)
                    }
                }
                Text("Weather outlook only. Twilight, local light pollution, and moonlight can affect viewing.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .placesCard()
    }

    func astronomyForecast(_ forecast: PlacesForecast, now: Date, optics: AstronomyOptics? = nil) -> some View {
        let hours = forecast.hourly
        let nights = AstronomyNight.upcoming(in: hours, at: location, now: now)
        let night = nights.first(where: { $0.id == selectedNight }) ?? nights.first
        let dewRisk = night.flatMap { AstronomyDewRisk.peak(hours, indices: $0.indices) }
        return VStack(alignment: .leading, spacing: 14) {
            astronomyHours(nights: nights, night: night, now: now, optics: optics, dewRisk: dewRisk,
                           note: "Hours use local time. Outlook considers cloud cover, surface visibility and precipitation. Moonlight and local light pollution also affect observing.") { index in
                nightRow(hours, index: index, showOptics: true, optics: optics)
            }
            sky(forecast, now: now, night: night)
        }
    }

    @ViewBuilder
    func astronomyOpticsForecast(_ optics: AstronomyOptics?, now: Date) -> some View {
        if let optics, let last = optics.readings.last, last.date >= now {
            let nights = AstronomyNight.upcoming(dates: optics.readings.map(\.date), at: location, now: now)
            let night = nights.first(where: { $0.id == selectedNight }) ?? nights.first
            astronomyHours(nights: nights, night: night, now: now, optics: optics, includesCloud: true,
                           note: "Hours use local time. Moonlight and local light pollution also affect observing.") { index in
                let reading = optics.readings[index]
                let style = Date.FormatStyle(timeZone: location.timeZone).weekday(.abbreviated).hour().minute()
                    .timeZone(.localizedGMT(.short))
                VStack(alignment: .leading, spacing: 3) {
                    detail(reading.date.formatted(style), reading.cloudDescription.map { String(localized: "Cloud \($0)") }
                        ?? String(localized: "Cloud —"))
                    opticsDetail(reading)
                }
                .accessibilityElement(children: .combine)
            }
        } else {
            VStack(alignment: .leading, spacing: 9) {
                heading("Astronomical darkness")
                AstronomyDarknessView(date: AstronomyNight.date(containing: now, at: location),
                                      location: location, now: now)
            }
            .placesCard()
        }
    }

    private func astronomyHours<Row: View>(nights: [AstronomyNight], night: AstronomyNight?, now: Date,
                                          optics: AstronomyOptics?, dewRisk: AstronomyDewRisk? = nil,
                                          includesCloud: Bool = false, note: LocalizedStringKey,
                                          @ViewBuilder row: @escaping (Int) -> Row) -> some View {
        let label = Date.FormatStyle(timeZone: location.timeZone).weekday(.abbreviated).month(.abbreviated).day()
        let attribution: LocalizedStringKey = includesCloud ? "Cloud, seeing and transparency by 7Timer! · 3-hour forecast"
            : "Seeing and transparency by 7Timer! · 3-hour forecast"
        return VStack(alignment: .leading, spacing: 9) {
            heading("Astronomical darkness")
            if let night {
                Text("Night starting")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack(spacing: 6) {
                    ForEach(nights) { item in
                        let isSelected = item.id == night.id
                        Button {
                            selectedNight = item.id
                        } label: {
                            Text(item.id.formatted(label))
                                .font(.caption)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 6)
                                .foregroundStyle(isSelected ? Color.teal : .primary)
                                .background(isSelected ? Color.teal.opacity(0.12) : Color.primary.opacity(0.05),
                                            in: RoundedRectangle(cornerRadius: 6))
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                    }
                }
            }
            AstronomyDarknessView(date: night?.id ?? AstronomyNight.date(containing: now, at: location),
                                  location: location, now: now, optics: optics)
            if let dewRisk {
                detail("Peak dew risk", dewRisk.description(in: temperatureUnit))
            }
            if let night {
                ForEach(night.indices, id: \.self, content: row)
            } else {
                Text("No hours with the Sun at least 18° below the horizon in this forecast.")
                    .foregroundStyle(.secondary)
            }
            if optics != nil {
                Link(attribution, destination: URL(string: "https://7timer.info/doc.php")!)
                    .font(.caption)
            }
            Text(note)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .placesCard()
    }

    private func nightRow(_ hours: PlacesForecast.Hourly, index: Int, showOptics: Bool = false,
                          optics: AstronomyOptics? = nil) -> some View {
        let cloud = hours.cloudCover[index]
        let visibility = visibilityUnit.text(hours.visibility[index], useMetersForShortDistances: false)
        let rain = hours.precipitation[index]
        let timestamp = date(hours.time[index])
        let style = Date.FormatStyle(timeZone: location.timeZone).weekday(.abbreviated).hour().minute()
        let outlook = PlacesSky.outlook(cloud: cloud, visibility: hours.visibility[index], precipitation: rain)
        return VStack(alignment: .leading, spacing: 3) {
            detail(timestamp.formatted(showOptics ? style.timeZone(.localizedGMT(.short)) : style), outlook)
            Text("Cloud \(percent(cloud)) · Visibility \(visibility) · Precip. \(percent(rain))")
                .font(.caption)
                .foregroundStyle(.secondary)
            if showOptics {
                opticsDetail(optics?.reading(at: timestamp))
                if let dewRisk = AstronomyDewRisk.hour(hours, at: index) {
                    Text(dewRisk.description(in: temperatureUnit))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func opticsDetail(_ reading: AstronomyOptics.Reading?) -> some View {
        let seeing = reading?.seeingDescription ?? "—"
        let transparency = reading?.transparencyDescription.map { "\($0) mag/airmass" } ?? "—"
        return Text("Seeing \(seeing) · Transparency \(transparency)")
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    private func skyDay(in forecast: PlacesForecast, now: Date) -> Int? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = location.timeZone
        // Daily stamps mark midnight in the API's fixed offset. Compare by local noon to
        // keep the date stable when the requested week crosses a daylight-saving change.
        return forecast.daily.time.firstIndex {
            calendar.isDate(date($0).addingTimeInterval(12 * 3_600), inSameDayAs: now)
        }
    }

    private func heading(_ title: String) -> some View {
        Text(LocalizedStringKey(title))
            .font(.system(.headline, design: .serif))
            .accessibilityAddTraits(.isHeader)
    }

    private func detail(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(LocalizedStringKey(label)).foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Text(value).multilineTextAlignment(.trailing).monospacedDigit()
        }
        .font(.callout)
        .accessibilityElement(children: .combine)
    }

    private func date(_ timestamp: Int) -> Date { Date(timeIntervalSince1970: Double(timestamp)) }

    private func time(_ timestamp: Int?) -> String {
        guard let timestamp, timestamp > 0 else { return "—" }
        return date(timestamp).formatted(Date.FormatStyle(timeZone: forecastTimeZone).hour().minute())
    }

    private func percent(_ value: Double?) -> String {
        guard let value else { return "—" }
        return (value / 100).formatted(.percent.precision(.fractionLength(0)))
    }

    private func wind(_ speed: Double?, range: WeatherWindRange? = nil, direction: Double?) -> String {
        let speedLabel = range.map { windUnit.text($0) } ?? windUnit.text(speed)
        guard speedLabel != "—", let direction = windDirection(direction) else { return speedLabel }
        return speedLabel + " " + direction
    }

    private func windDirection(_ degrees: Double?) -> String? {
        guard let degrees, (0...360).contains(degrees) else { return nil }
        let compass = ["N", "NE", "E", "SE", "S", "SW", "W", "NW"]
        return compass[Int((degrees / 45).rounded()) % compass.count]
    }

    private func uv(_ index: Double?) -> String {
        index?.formatted(.number.precision(.fractionLength(0...1))) ?? "—"
    }

    private func daylight(_ seconds: Double?) -> String {
        guard let seconds, (0...90_000).contains(seconds) else { return "—" }
        let minutes = Int((seconds / 60).rounded())
        return String(localized: "\(minutes / 60)h \(minutes % 60)m")
    }
}

