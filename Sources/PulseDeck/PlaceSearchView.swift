import SwiftUI

@MainActor
struct PlaceSearchView: View {
    private struct Request: Equatable {
        let id = UUID()
        let query: String
    }

    @State private var query = ""
    @State private var request: Request?
    @State private var results: [PlaceSearchMatch]?
    @State private var failed = false
    @State private var browsingCountries = false
    let isFocused: FocusState<Bool>.Binding
    let offersUTC: Bool
    let onSelectUTC: () -> Void
    let onSelect: (PlaceSearchMatch) -> Void

    private var searchQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var matchesUTC: Bool { offersUTC && searchQuery.caseInsensitiveCompare("UTC") == .orderedSame }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if browsingCountries {
                Button("Back to location search") { browsingCountries = false }
                CountryCityBrowser(isFocused: isFocused) { match in
                    select(match)
                    browsingCountries = false
                }
            } else {
                onlineSearch
                Button("Browse cities by country…") {
                    clearResults()
                    isFocused.wrappedValue = false
                    browsingCountries = true
                }
            }
        }
        .onChange(of: query) { _ in clearResults() }
        .task(id: request) { [request] in
            guard let request else { return }
            do {
                let matches = try await PlaceSearch.load(request.query)
                guard !Task.isCancelled, self.request == request else { return }
                results = matches
            } catch {
                guard !Task.isCancelled, self.request == request else { return }
                failed = true
            }
        }
    }

    @ViewBuilder private var onlineSearch: some View {
        HStack {
            TextField("City, airport, or ZIP code", text: $query)
                .focused(isFocused)
                .onSubmit(search)
                .submitScope()
            Button("Search", action: search)
                .disabled(searchQuery.count < 2 || (request != nil && results == nil && !failed))
        }
        if matchesUTC {
            Button("UTC · Coordinated Universal Time", action: search)
        } else if let results {
            if results.isEmpty {
                Text("No locations found. Try another search or enter the place below.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(results) { match in
                Button {
                    select(match)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(match.name)
                        if !match.subtitle.isEmpty {
                            Text(match.subtitle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        } else if failed {
            Text("Location search failed. Try again or enter the place below.")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else if request != nil {
            ProgressView("Searching locations…")
                .controlSize(.small)
        }
        Link("Search by Open-Meteo · GeoNames", destination: URL(string: "https://open-meteo.com/en/docs/geocoding-api")!)
            .font(.caption2)
    }

    private func select(_ match: PlaceSearchMatch) {
        onSelect(match)
        isFocused.wrappedValue = false
        clearResults()
    }

    private func search() {
        guard searchQuery.count >= 2 else { return }
        clearResults()
        if matchesUTC {
            onSelectUTC()
            isFocused.wrappedValue = false
            query = ""
            return
        }
        request = Request(query: searchQuery)
    }

    private func clearResults() {
        request = nil
        results = nil
        failed = false
    }
}
