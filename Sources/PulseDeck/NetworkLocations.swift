import SwiftUI
import SystemConfiguration

struct NetworkLocation: Identifiable, Equatable {
    let id: String
    let name: String
}

struct NetworkLocations: Equatable {
    let currentID: String?
    let locations: [NetworkLocation]

    var current: NetworkLocation? { locations.first { $0.id == currentID } }

    static func read() -> Self? {
        guard let preferences = SCPreferencesCreate(nil, "PulseDeck" as CFString, nil) else { return nil }
        return read(preferences)
    }

    static func read(_ preferences: SCPreferences) -> Self? {
        guard let sets = SCNetworkSetCopyAll(preferences) as? [SCNetworkSet] else { return nil }
        let locations = sets.compactMap { set -> NetworkLocation? in
            guard let id = SCNetworkSetGetSetID(set) as String?,
                  let name = SCNetworkSetGetName(set) as String? else { return nil }
            return NetworkLocation(id: id, name: name)
        }.sorted { lhs, rhs in
            let order = lhs.name.localizedStandardCompare(rhs.name)
            return order == .orderedSame ? lhs.id < rhs.id : order == .orderedAscending
        }
        let currentID = SCNetworkSetCopyCurrent(preferences).flatMap { SCNetworkSetGetSetID($0) as String? }
        return Self(currentID: currentID, locations: locations)
    }

    static func activate(_ id: String) throws {
        try activate(id, read: read) { arguments in
            let tool = Process()
            tool.executableURL = URL(fileURLWithPath: "/usr/sbin/scselect")
            tool.arguments = arguments
            tool.standardOutput = FileHandle.nullDevice
            tool.standardError = FileHandle.nullDevice
            try tool.run()
            tool.waitUntilExit()
            return tool.terminationStatus == 0
        }
    }

    static func activate(_ id: String, read: () -> Self?, select: ([String]) throws -> Bool) throws {
        guard let available = read() else { throw ChangeError.access }
        guard available.locations.contains(where: { $0.id == id }) else { throw ChangeError.missing }
        if available.currentID == id { return }
        guard (try? select(["--", id])) == true else { throw ChangeError.switchFailed }
        guard read()?.currentID == id else { throw ChangeError.unconfirmed }
    }

    enum ChangeError: LocalizedError {
        case access, missing, switchFailed, unconfirmed

        var errorDescription: String? {
            switch self {
            case .access: String(localized: "macOS could not read the available network locations.")
            case .missing: String(localized: "This network location is no longer available.")
            case .switchFailed: String(localized: "macOS could not switch the network location. Try switching in System Settings.")
            case .unconfirmed: String(localized: "macOS did not report the selected network location. Check Network in System Settings.")
            }
        }
    }
}

struct NetworkLocationControls: View {
    var read: () -> NetworkLocations? = NetworkLocations.read
    var activate: (String) throws -> Void = NetworkLocations.activate
    @State private var locations: NetworkLocations?
    @State private var requested: NetworkLocation?
    @State private var changing = false
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Network location").font(.headline)
                Spacer()
                if let locations, locations.locations.count > 1 {
                    Menu(changing ? String(localized: "Switching…") : locations.current?.name ?? String(localized: "Choose location")) {
                        ForEach(locations.locations) { location in
                            Button {
                                requested = location
                            } label: {
                                if location.id == locations.currentID {
                                    Label(location.name, systemImage: "checkmark")
                                } else {
                                    Text(location.name)
                                }
                            }
                            .disabled(location.id == locations.currentID)
                        }
                    }
                    .fixedSize()
                    .disabled(changing)
                    .accessibilityLabel("Network location")
                    .accessibilityValue(locations.current?.name ?? String(localized: "Unknown"))
                } else {
                    Text(locations?.current?.name ?? String(localized: "Unavailable")).foregroundStyle(.secondary)
                }
            }
            if let failure { Text(failure).font(.caption).foregroundStyle(.secondary) }
        }
        .confirmationDialog("Switch network location?", isPresented: Binding(
            get: { requested != nil }, set: { if !$0 { requested = nil } }
        ), presenting: requested) { location in
            Button("Switch to \(location.name)") { switchTo(location) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Switching locations can interrupt active connections.")
        }
        .task {
            while !Task.isCancelled {
                if !changing {
                    let latest = read()
                    if latest != locations { locations = latest }
                }
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    private func switchTo(_ location: NetworkLocation) {
        changing = true
        failure = nil
        let activate = activate
        Task {
            failure = await Task.detached(priority: .userInitiated) {
                do { try activate(location.id); return nil as String? }
                catch { return error.localizedDescription }
            }.value
            locations = read()
            changing = false
        }
    }
}
