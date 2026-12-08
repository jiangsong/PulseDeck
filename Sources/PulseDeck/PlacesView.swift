import SwiftUI

/// A self-contained Places panel for a window-style MenuBarExtra or other SwiftUI host.
@available(macOS 13.0, *)
@MainActor
public struct PlacesView: View {
    @AppStorage(PlacesPreferences.placesKey) private var storedPlaces = Data()
    @AppStorage(PlacesPreferences.selectionKey) private var selectedID = ""
    @AppStorage(ClockFormat.worldKey) private var worldClockPattern = ""
    @AppStorage(PlacesWeekNumberFormat.preferenceKey) private var weekNumberFormat = PlacesWeekNumberFormat.iso8601
    @AppStorage(WorldClockOrder.defaultsKey) private var worldClockOrder = WorldClockOrder()
    @StateObject private var weatherLocation: WeatherLocationProvider
    @StateObject private var clockLocation = WeatherLocationProvider()
    @State private var tab: Section
    @State private var editor: PlaceEditor?
    @State private var expandedClockPlace: SavedPlace.ID?
    @State private var showsLocalSky = false
    private let showsCalendarEvents: Bool
    private let keepWeatherLocation: () -> Bool
    private let launchers: PanelAppLaunchers
    private let settingsLaunchers: PanelSettingsLaunchers

    /// Enable calendar events after configuring EventKit permissions in the host app.
    public init(showsCalendarEvents: Bool = false) {
        self.init(showsCalendarEvents: showsCalendarEvents, initialSection: .clocks,
                  weatherLocation: WeatherLocationProvider())
    }

    init(showsCalendarEvents: Bool, initialSection: Section, weatherLocation: WeatherLocationProvider,
         keepWeatherLocation: @escaping () -> Bool = { false }, launchers: PanelAppLaunchers = .init(),
         settingsLaunchers: PanelSettingsLaunchers = .init()) {
        self.showsCalendarEvents = showsCalendarEvents
        self.keepWeatherLocation = keepWeatherLocation
        self.launchers = launchers
        self.settingsLaunchers = settingsLaunchers
        _weatherLocation = StateObject(wrappedValue: weatherLocation)
        _tab = State(initialValue: initialSection)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let editor {
                        PlaceForm(editor: editor, onSave: save, onRemove: remove) {
                            self.editor = nil
                        }
                        .id(editor.id)
                    } else {
                        if let section = tab.launcherSection {
                            if let application = launchers[section] { PanelAppLauncherRow(application: application) }
                            if let destination = settingsLaunchers[section] { PanelSettingsLauncherRow(destination: destination) }
                        }
                        switch tab {
                        case .clocks: clocks
                        case .weather, .astronomy: forecast
                        case .calendar: PlacesCalendarView(showsEvents: showsCalendarEvents)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .padding(16)
            }
            .frame(maxHeight: .infinity, alignment: .top)
        }
        .frame(minWidth: 290, idealWidth: 374, minHeight: 290, idealHeight: 505, alignment: .topLeading)
        .background(.background)
        .onChange(of: usesCurrentLocation) { usesCurrentLocation in
            if !usesCurrentLocation && !keepWeatherLocation() { weatherLocation.discard() }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Places", systemImage: "globe.europe.africa")
                    .font(.system(.title2, design: .serif).weight(.semibold))
                    .foregroundStyle(Color.teal)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if editor == nil && tab != .calendar {
                    Button {
                        editor = PlaceEditor()
                    } label: {
                        Label("Add Place", systemImage: "plus")
                    }
                    .controlSize(.small)
                }
            }
            if editor == nil {
                Picker("Places section", selection: $tab) {
                    ForEach(Section.allCases, id: \.self) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
    }

    private var clocks: some View {
        let savedClocks = places
        return ClockTimeline(showsSeconds: ClockFormat.showsSeconds(worldClockPattern)) { date in
            let ordered = worldClockOrder.sorted(savedClocks, at: date)
            VStack(spacing: 8) {
                if ordered.count > 1 {
                    Picker("Sort clocks", selection: $worldClockOrder.mode) {
                        ForEach(WorldClockOrder.Mode.allCases) { mode in Text(mode.rawValue).tag(mode) }
                    }
                }
                clockRow("Here", zone: .autoupdatingCurrent, date: date, place: nil, ordered: ordered)
                if showsLocalSky {
                    localSky(at: date)
                }
                ForEach(ordered) { place in
                    clockRow(place.name, zone: place.timeZone, date: date, place: place, ordered: ordered)
                    if expandedClockPlace == place.id {
                        WorldClockDifferenceRow(date: date, zone: place.timeZone)
                        if let location = place.forecastLocation {
                            WorldDaylightMap(location: location).placesCard()
                            PlaceSkyCalendar(location: location, date: date)
                        }
                    }
                }
                if savedClocks.isEmpty {
                    Text("Add a place to follow its time and weather.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    private func clockRow(_ name: String, zone: TimeZone, date: Date, place: SavedPlace?, ordered: [SavedPlace]) -> some View {
        let style = Date.FormatStyle(timeZone: zone)
        return HStack(alignment: .center, spacing: 10) {
            if let flag = place?.countryFlag {
                Text(flag).accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(name).font(.headline).lineLimit(1)
                Text(date.formatted(style.weekday(.abbreviated).month(.abbreviated).day().timeZone(.localizedGMT(.short))))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            Text(ClockFormat.text(date, zone: zone, pattern: worldClockPattern, weekNumberFormat: weekNumberFormat))
                .font(.system(.title3, design: .monospaced))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            let expanded = place.map { expandedClockPlace == $0.id } ?? showsLocalSky
            let detailsLabel = place == nil ? "Sun and moon for \(name)" : "Clock details for \(name)"
            Button {
                if let place {
                    showsLocalSky = false
                    expandedClockPlace = expandedClockPlace == place.id ? nil : place.id
                } else {
                    showsLocalSky.toggle()
                    expandedClockPlace = nil
                }
            } label: {
                let icon = place == nil || place?.forecastLocation != nil
                    ? (expanded ? "sun.horizon.fill" : "sun.horizon")
                    : (expanded ? "clock.fill" : "clock")
                Image(systemName: icon)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(expanded ? "Hide \(detailsLabel)" : "Show \(detailsLabel)")
            .help(detailsLabel)
            if let place {
                Menu {
                    Button("View Weather") {
                        selectedID = place.id.uuidString
                        tab = .weather
                    }
                    Button("Edit Place") { editor = PlaceEditor(place) }
                    if worldClockOrder.mode == .manual && ordered.count > 1 {
                        Divider()
                        Button("Move Up") { worldClockOrder.move(place.id, by: -1, in: places) }
                            .disabled(ordered.first?.id == place.id)
                        Button("Move Down") { worldClockOrder.move(place.id, by: 1, in: places) }
                            .disabled(ordered.last?.id == place.id)
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuIndicator(.hidden)
                .menuStyle(.button)
                .buttonStyle(.borderless)
                .fixedSize()
                .accessibilityLabel("Actions for \(name)")
            }
        }
        .placesCard()
    }

    private func localSky(at date: Date) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if let location = clockLocation.place?.forecastLocation {
                WorldDaylightMap(location: location).placesCard()
                PlaceSkyCalendar(location: location, date: date)
            } else {
                locationStatus(for: clockLocation, purpose: "to calculate local sun and moon times")
            }
        }
        .task {
            while !Task.isCancelled {
                clockLocation.refreshIfNeeded()
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
            }
        }
        .onDisappear { clockLocation.discard() }
    }

    @ViewBuilder private var forecast: some View {
        HStack {
            Picker("Forecast location", selection: Binding(
                get: { usesCurrentLocation ? PlacesPreferences.currentLocationID : selectedPlace?.id.uuidString ?? "" },
                set: { selectedID = $0 }
            )) {
                if places.isEmpty && !usesCurrentLocation { Text("Choose a place").tag("") }
                Text("Current Location").tag(PlacesPreferences.currentLocationID)
                ForEach(places) { Text($0.name).tag($0.id.uuidString) }
            }
            if !usesCurrentLocation, let selectedPlace, selectedPlace.forecastLocation != nil {
                Button {
                    editor = PlaceEditor(selectedPlace)
                } label: {
                    Image(systemName: "pencil")
                }
                .accessibilityLabel("Edit \(selectedPlace.name)")
            }
        }
        if usesCurrentLocation {
            currentForecast
                .task {
                    while !Task.isCancelled {
                        weatherLocation.refreshIfNeeded()
                        try? await Task.sleep(for: .seconds(60))
                    }
                }
        } else if let selectedPlace {
            if let location = selectedPlace.forecastLocation {
                PlacesWeatherView(location: location, astronomy: tab == .astronomy)
                    .id(location)
                    .id(tab)
            } else {
                VStack(alignment: .leading, spacing: 9) {
                    Text("Coordinates needed").font(.headline)
                    Text("Add a latitude and longitude to see weather and sky conditions.")
                        .foregroundStyle(.secondary)
                    Button("Edit \(selectedPlace.name)") { editor = PlaceEditor(selectedPlace) }
                }
                .placesCard()
            }
        } else {
            VStack(alignment: .leading, spacing: 9) {
                Text("Choose a forecast location").font(.headline)
                Text("Add a place with coordinates to see its forecast.").foregroundStyle(.secondary)
            }
            .placesCard()
        }
    }

    @ViewBuilder private var currentForecast: some View {
        if let location = weatherLocation.place?.forecastLocation {
            PlacesWeatherView(location: location, astronomy: tab == .astronomy).id(location).id(tab)
        } else {
            locationStatus(for: weatherLocation, purpose: "for the forecast")
        }
    }

    private func locationStatus(for provider: WeatherLocationProvider, purpose: String) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("Current Location").font(.headline)
            switch provider.status {
            case .needsPermission:
                Text("Allow PulseDeck to use your Mac’s approximate location \(purpose).")
                    .foregroundStyle(.secondary)
                Button("Allow Location Access") { provider.requestExplicitly() }
            case .locating, .available:
                ProgressView().controlSize(.small).accessibilityLabel("Finding current location")
            case .denied:
                Text("Enable PulseDeck under System Settings → Privacy & Security → Location Services.")
                    .foregroundStyle(.secondary)
            case .unavailable:
                Text("Your Mac couldn’t provide a recent location.").foregroundStyle(.secondary)
                Button("Retry Location") { provider.requestExplicitly() }
            }
        }
        .placesCard()
    }

    private var usesCurrentLocation: Bool { selectedID == PlacesPreferences.currentLocationID }

    private var places: [SavedPlace] {
        PlacesPreferences.places(from: storedPlaces)
    }

    private var selectedPlace: SavedPlace? {
        PlacesPreferences.selectedPlace(in: places, id: selectedID)
    }

    private func save(_ place: SavedPlace) {
        var updated = places
        if let index = updated.firstIndex(where: { $0.id == place.id }) {
            updated[index] = place
        } else {
            updated.append(place)
        }
        guard let data = try? JSONEncoder().encode(updated) else { return }
        storedPlaces = data
        if tab == .weather || tab == .astronomy { selectedID = place.id.uuidString }
        editor = nil
    }

    private func remove(_ id: UUID) {
        let updated = places.filter { $0.id != id }
        guard let data = try? JSONEncoder().encode(updated) else { return }
        storedPlaces = data
        if selectedID == id.uuidString { selectedID = "" }
        editor = nil
    }

    enum Section: String, CaseIterable {
        case clocks = "Clocks"
        case weather = "Weather & Sky"
        case astronomy = "Astronomy"
        case calendar = "Calendar"

        var launcherSection: LauncherSection? {
            switch self {
            case .clocks: return .clocks
            case .weather: return .weather
            case .astronomy: return .astronomy
            case .calendar: return nil
            }
        }

        init(metric: MenuMetric?) {
            switch metric {
            case .weather: self = .weather
            case .astronomy: self = .astronomy
            default: self = .clocks
            }
        }
    }
}

struct WorldClockDifferenceRow: View {
    let date: Date
    let zone: TimeZone
    var systemZone: TimeZone = .autoupdatingCurrent
    @Environment(\.locale) private var locale

    var body: some View {
        HStack(spacing: 10) {
            Text("Time difference from this Mac")
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Text(ClockFormat.relativeTime(date, zone: zone, systemZone: systemZone, locale: locale))
                .multilineTextAlignment(.trailing)
                .monospacedDigit()
        }
        .font(.callout)
        .accessibilityElement(children: .combine)
        .placesCard()
    }
}

struct PlaceEditor: Identifiable {
    let id: UUID
    let isNew: Bool
    var name: String
    var timeZoneID: String
    var latitude: String
    var longitude: String
    private var region: (code: String, zone: String)?

    init(_ place: SavedPlace? = nil) {
        id = place?.id ?? UUID()
        isNew = place == nil
        name = place?.name ?? ""
        timeZoneID = place?.timeZoneID ?? TimeZone.current.identifier
        latitude = place?.latitude.map { String($0) } ?? ""
        longitude = place?.longitude.map { String($0) } ?? ""
        if let place, let code = place.countryCode {
            region = (code, place.timeZoneID)
        }
    }

    mutating func apply(_ match: PlaceSearchMatch) {
        guard let zone = match.timezone else { return }
        name = match.name
        timeZoneID = zone
        latitude = String(match.latitude)
        longitude = String(match.longitude)
        region = match.countryCode.map { (code: $0, zone: zone) }
    }

    mutating func applyUTC() {
        name = "UTC"
        timeZoneID = "UTC"
        latitude = ""
        longitude = ""
        region = nil
    }

    var result: SavedPlace? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let latitude = latitude.trimmingCharacters(in: .whitespacesAndNewlines)
        let longitude = longitude.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, TimeZone(identifier: timeZoneID) != nil else { return nil }
        let countryCode = region?.zone == timeZoneID ? region?.code : nil
        if latitude.isEmpty && longitude.isEmpty {
            return SavedPlace(id: id, name: name, timeZoneID: timeZoneID, latitude: nil, longitude: nil,
                              countryCode: countryCode)
        }
        guard let lat = coordinate(latitude), let lon = coordinate(longitude),
              (-90...90).contains(lat), (-180...180).contains(lon) else { return nil }
        return SavedPlace(id: id, name: name, timeZoneID: timeZoneID, latitude: lat, longitude: lon,
                          countryCode: countryCode)
    }

    private func coordinate(_ input: String) -> Double? {
        Double(input.replacingOccurrences(of: ",", with: "."))
    }
}

@MainActor
struct PlaceForm: View {
    @State private var editor: PlaceEditor
    @State private var zoneFilter = ""
    @State private var confirmsRemoval = false
    @FocusState private var searchFocused: Bool
    let onSave: (SavedPlace) -> Void
    let onRemove: (UUID) -> Void
    let onCancel: () -> Void

    private static let zoneIDs = TimeZone.knownTimeZoneIdentifiers.sorted()

    init(
        editor: PlaceEditor,
        onSave: @escaping (SavedPlace) -> Void,
        onRemove: @escaping (UUID) -> Void,
        onCancel: @escaping () -> Void
    ) {
        _editor = State(initialValue: editor)
        self.onSave = onSave
        self.onRemove = onRemove
        self.onCancel = onCancel
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(editor.isNew ? "Add Place" : "Edit Place")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            PlaceSearchView(isFocused: $searchFocused, offersUTC: editor.isNew, onSelectUTC: applyUTC) { match in
                editor.apply(match)
                zoneFilter = ""
            }
            Divider()
            TextField("Place name", text: $editor.name)
            HStack {
                TextField("Filter time zones", text: $zoneFilter)
                if editor.isNew {
                    Button("Use UTC", action: applyUTC)
                }
            }
            Picker("Time zone", selection: $editor.timeZoneID) {
                ForEach(matchingZones, id: \.self) { zone in
                    Text(zone.replacingOccurrences(of: "_", with: " ")).tag(zone)
                }
            }
            Text("Weather coordinates are optional.").font(.caption).foregroundStyle(.secondary)
            HStack {
                TextField("Latitude", text: $editor.latitude)
                TextField("Longitude", text: $editor.longitude)
            }
            if editor.result == nil && (!editor.latitude.isEmpty || !editor.longitude.isEmpty) {
                Text("Enter a name and both coordinates. Latitude ranges from −90 to 90 and longitude from −180 to 180.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack {
                if !editor.isNew {
                    Button("Remove…", role: .destructive) { confirmsRemoval = true }
                }
                Spacer()
                Button("Cancel", action: onCancel).keyboardShortcut(.cancelAction)
                Button("Save") {
                    if let place = editor.result { onSave(place) }
                }
                .keyboardShortcut(searchFocused ? nil : .defaultAction)
                .disabled(editor.result == nil)
            }
        }
        .textFieldStyle(.roundedBorder)
        .placesCard()
        .confirmationDialog("Remove \(editor.name)?", isPresented: $confirmsRemoval) {
            Button("Remove Place", role: .destructive) { onRemove(editor.id) }
        }
    }

    private func applyUTC() {
        editor.applyUTC()
        zoneFilter = ""
    }

    private var matchingZones: [String] {
        let query = zoneFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = Self.zoneIDs.filter {
            query.isEmpty || $0.replacingOccurrences(of: "_", with: " ").localizedCaseInsensitiveContains(query)
        }
        return matches.contains(editor.timeZoneID) ? matches : [editor.timeZoneID] + matches
    }
}

extension View {
    func placesCard() -> some View {
        padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 12))
            .overlay {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(.primary.opacity(0.08))
                    .allowsHitTesting(false)
            }
    }
}
