import Foundation

struct WorldClockOrder: RawRepresentable {
    static let defaultsKey = "PulseDeck.Clocks.order"

    enum Mode: String, CaseIterable, Codable, Identifiable {
        case manual = "Manual", name = "Name", timeZone = "Time zone", longitude = "Longitude"

        var id: Self { self }
    }

    private struct Preferences: Codable {
        var mode: Mode = .manual
        var manualIDs: [UUID] = []
    }

    private var preferences = Preferences()

    var mode: Mode {
        get { preferences.mode }
        set { preferences.mode = newValue }
    }

    init() {}

    init?(rawValue: String) {
        guard let value = try? JSONDecoder().decode(Preferences.self, from: Data(rawValue.utf8)),
              Set(value.manualIDs).count == value.manualIDs.count else { return nil }
        preferences = value
    }

    var rawValue: String {
        guard let data = try? JSONEncoder().encode(preferences) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    func sorted(_ places: [SavedPlace], at date: Date) -> [SavedPlace] {
        switch mode {
        case .manual:
            return manuallyOrdered(places)
        case .name:
            return places.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        case .timeZone:
            return places.sorted { $0.timeZone.secondsFromGMT(for: date) < $1.timeZone.secondsFromGMT(for: date) }
        case .longitude:
            return places.sorted { Self.longitude(of: $0) < Self.longitude(of: $1) }
        }
    }

    mutating func move(_ id: UUID, by offset: Int, in places: [SavedPlace]) {
        guard mode == .manual, offset == -1 || offset == 1 else { return }
        var ids = manuallyOrdered(places).map(\.id)
        guard let index = ids.firstIndex(of: id), ids.indices.contains(index + offset) else { return }
        ids.swapAt(index, index + offset)
        preferences.manualIDs = ids
    }

    private func manuallyOrdered(_ places: [SavedPlace]) -> [SavedPlace] {
        let indexes = Dictionary(uniqueKeysWithValues: preferences.manualIDs.enumerated().map { ($1, $0) })
        return places.sorted { (indexes[$0.id] ?? Int.max) < (indexes[$1.id] ?? Int.max) }
    }

    private static func longitude(of place: SavedPlace) -> Double {
        guard let longitude = place.longitude, (-180...180).contains(longitude) else { return .infinity }
        return longitude
    }
}
