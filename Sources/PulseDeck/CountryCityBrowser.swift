import SwiftUI

struct CountryCityDirectory: Sendable {
    struct Country: Identifiable, Sendable {
        let id: String
        let name: String
        let file: URL
    }

    struct City: Sendable {
        let match: PlaceSearchMatch
        let aliases: String

        func matches(_ query: String) -> Bool {
            query.isEmpty || match.name.localizedStandardContains(query)
                || aliases.localizedStandardContains(query)
                || match.admin1?.localizedStandardContains(query) == true
        }
    }

    let countries: [Country]

    static let bundled: CountryCityDirectory? = {
        if let url = Bundle.main.url(forResource: "CityDirectory", withExtension: nil) {
            return try? CountryCityDirectory(directory: url)
        }
        #if SWIFT_PACKAGE
        if let url = Bundle.module.url(forResource: "CityDirectory", withExtension: nil) {
            return try? CountryCityDirectory(directory: url)
        }
        #endif
        return nil
    }()

    init(directory: URL, locale: Locale = .current) throws {
        countries = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "tsv" }
            .map { file in
                let code = file.deletingPathExtension().lastPathComponent
                return Country(id: code, name: locale.localizedString(forRegionCode: code) ?? code, file: file)
            }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    static func cities(in country: Country) async throws -> [City] {
        let records = try String(contentsOf: country.file, encoding: .utf8)
        var cities: [City] = []
        for record in records.split(separator: "\n") {
            try Task.checkCancellation()
            let fields = record.split(separator: "\t", omittingEmptySubsequences: false)
            guard fields.count == 7, let id = Int(fields[0]),
                  let latitude = Double(fields[2]), let longitude = Double(fields[3]),
                  TimeZone(identifier: String(fields[4])) != nil else { continue }
            let match = PlaceSearchMatch(id: id, name: String(fields[1]), latitude: latitude, longitude: longitude,
                                         timezone: String(fields[4]), admin1: String(fields[5]), country: country.name,
                                         countryCode: country.id, featureCode: nil)
            cities.append(City(match: match, aliases: String(fields[6])))
        }
        return cities
    }
}

@MainActor
struct CountryCityBrowser: View {
    let directory: CountryCityDirectory?
    let isFocused: FocusState<Bool>.Binding
    let onSelect: (PlaceSearchMatch) -> Void

    @State private var country: CountryCityDirectory.Country?
    @State private var countriesFilter = ""
    @State private var cityFilter = ""
    @State private var cities: [CountryCityDirectory.City]?
    @State private var loadFailed = false
    @State private var visibleLimit = 50

    private var countryQuery: String { countriesFilter.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var cityQuery: String { cityFilter.trimmingCharacters(in: .whitespacesAndNewlines) }

    init(directory: CountryCityDirectory? = CountryCityDirectory.bundled,
         isFocused: FocusState<Bool>.Binding, onSelect: @escaping (PlaceSearchMatch) -> Void) {
        self.directory = directory
        self.isFocused = isFocused
        self.onSelect = onSelect
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if let country {
                Button("Choose another country or region") { selectCountry(nil) }
                Text(country.name).font(.headline).accessibilityAddTraits(.isHeader)
                TextField("Filter cities", text: $cityFilter)
                    .focused(isFocused)
                    .onChange(of: cityFilter) { _ in visibleLimit = 50 }
                cityList
            } else if let directory, !directory.countries.isEmpty {
                countryList(directory)
            } else {
                Text("City directory unavailable.").font(.caption).foregroundStyle(.secondary)
            }
            Link("City directory by GeoNames · CC BY 4.0", destination: URL(string: "https://www.geonames.org/")!)
                .font(.caption2)
        }
        .task(id: country?.id) { [country] in
            guard let country else { return }
            do {
                let loaded = try await CountryCityDirectory.cities(in: country)
                guard !Task.isCancelled, self.country?.id == country.id else { return }
                cities = loaded
            } catch {
                guard !Task.isCancelled, self.country?.id == country.id else { return }
                loadFailed = true
            }
        }
    }

    @ViewBuilder private func countryList(_ directory: CountryCityDirectory) -> some View {
        let query = countryQuery
        let countries = directory.countries.filter {
            query.isEmpty || $0.name.localizedStandardContains(query)
                || $0.id.caseInsensitiveCompare(query) == .orderedSame
        }
        TextField("Filter countries and regions", text: $countriesFilter).focused(isFocused)
        if countries.isEmpty {
            Text("No matching countries or regions.").font(.caption).foregroundStyle(.secondary)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(countries) { country in
                        Button { selectCountry(country) } label: { row(country.name) }
                    }
                }
            }
            .frame(height: 180)
            .id(query)
        }
    }

    @ViewBuilder private var cityList: some View {
        if let cities {
            let query = cityQuery
            let matches = Array(cities.lazy.filter { $0.matches(query) }.prefix(visibleLimit + 1))
            if matches.isEmpty {
                Text("No matching cities.").font(.caption).foregroundStyle(.secondary)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(matches.prefix(visibleLimit), id: \.match.id) { city in
                            Button { onSelect(city.match) } label: { row(city.match.name, detail: city.match.subtitle) }
                        }
                        if matches.count > visibleLimit {
                            Button("Show more cities") { visibleLimit += 50 }
                        }
                    }
                }
                .frame(height: 180)
                .id(query)
            }
        } else if loadFailed {
            Text("Could not open this city list.").font(.caption).foregroundStyle(.secondary)
        } else {
            ProgressView("Loading cities…").controlSize(.small)
        }
    }

    private func selectCountry(_ selected: CountryCityDirectory.Country?) {
        cities = nil
        loadFailed = false
        cityFilter = ""
        visibleLimit = 50
        country = selected
    }

    private func row(_ name: String, detail: String = "") -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(name)
            if !detail.isEmpty { Text(detail).font(.caption).foregroundStyle(.secondary) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
