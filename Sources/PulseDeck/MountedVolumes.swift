import AppKit
import SwiftUI

struct MenuVolumeSelection: RawRepresentable {
    static let defaultsKey = "menuDiskCapacityVolumes"

    struct Capacity: Identifiable {
        let id: String
        let name: String?
        let used: UInt64?
        let available: UInt64?

        var usedFraction: Double? {
            guard let used, let available, used + available > 0 else { return nil }
            return Double(used) / Double(used + available)
        }

        func titled(_ value: String) -> String {
            name.map { "\($0) \(value)" } ?? value
        }
    }

    struct Source: Codable, Identifiable {
        let id: String
        let name: String

        init(_ volume: Volume) {
            id = volume.visibilityID
            name = volume.name
        }
    }

    var sources: [Source] = []

    init() {}

    init?(rawValue: String) {
        guard let sources = try? JSONDecoder().decode([Source].self, from: Data(rawValue.utf8)),
              Set(sources.map(\.id)).count == sources.count,
              sources.allSatisfy({ !$0.id.isEmpty && !$0.name.isEmpty }) else { return nil }
        self.sources = sources
    }

    var rawValue: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(sources) else { return "[]" }
        return String(decoding: data, as: UTF8.self)
    }

    func capacityText(volumes: [Volume], showingFree: Bool, includeReclaimable: Bool) -> String {
        capacities(volumes: volumes, includeReclaimable: includeReclaimable)
            .map { $0.titled(bytes(showingFree ? $0.available : $0.used)) }
            .joined(separator: " · ")
    }

    func capacities(volumes: [Volume], includeReclaimable: Bool) -> [Capacity] {
        func capacity(_ volume: Volume?, id: String, name: String?) -> Capacity {
            guard let volume, volume.capacity > 0 else {
                return Capacity(id: id, name: name, used: nil, available: nil)
            }
            let available = volume.available(includingReclaimable: includeReclaimable)
            return Capacity(id: id, name: name, used: UInt64(volume.capacity - available), available: UInt64(available))
        }

        if sources.isEmpty { return [capacity(volumes.first { $0.id == "/" }, id: "/", name: nil)] }
        return sources.map { source in
            let volume = volumes.first { $0.visibilityID == source.id }
            return capacity(volume, id: source.id, name: volume?.name ?? source.name)
        }
    }
}

struct VolumeCapacityMenuBar: View {
    let name: String
    let capacity: MenuVolumeSelection.Capacity
    let color: Color

    var body: some View {
        let fraction = capacity.usedFraction
        VStack(alignment: .leading, spacing: 1) {
            Text(name).menuBarText(size: 9, weight: .medium).lineLimit(1).truncationMode(.middle)
            Group {
                if let fraction {
                    GeometryReader { geometry in
                        Capsule().fill(.secondary.opacity(0.23))
                            .overlay(alignment: .leading) {
                                Capsule().fill(color).frame(width: geometry.size.width * fraction)
                            }
                    }
                } else {
                    Text("—").menuBarText(size: 9).foregroundStyle(.secondary)
                }
            }
            .frame(height: 6)
        }
        .frame(width: 58, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(name)
        .accessibilityValue(fraction.map { "\(percent($0)) used, \(bytes(capacity.available)) available" }
                            ?? "Capacity unavailable")
        .help(fraction.map { "\(name) · \(percent($0)) used · \(bytes(capacity.available)) available" }
              ?? "\(name) · Capacity unavailable")
    }
}

struct MenuVolumeOptions: View {
    let volumes: [Volume]
    @Binding var selection: MenuVolumeSelection

    var body: some View {
        let mounted = Dictionary(volumes.map { ($0.visibilityID, $0) }, uniquingKeysWith: { first, _ in first })
        let available = mounted.values.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
        let disconnected = selection.sources.filter { mounted[$0.id] == nil }
        DisclosureGroup("Volumes in menu bar") {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(available) { volume in
                    toggle(MenuVolumeSelection.Source(volume), label: volume.name)
                        .help(volume.id)
                }
                ForEach(disconnected) { source in
                    toggle(source, label: source.name + " (unmounted)")
                }
                if selection.sources.isEmpty {
                    Text("Showing the startup volume").foregroundStyle(.secondary)
                } else {
                    Button("Use Startup Volume") { selection = MenuVolumeSelection() }
                }
            }
            .padding(.top, 6)
        }
    }

    private func toggle(_ source: MenuVolumeSelection.Source, label: String) -> some View {
        Toggle(label, isOn: Binding(
            get: { selection.sources.contains { $0.id == source.id } },
            set: { show in
                var updated = selection
                updated.sources.removeAll { $0.id == source.id }
                if show { updated.sources.append(source) }
                selection = updated
            }
        ))
    }
}

struct VolumeVisibility: RawRepresentable {
    static let defaultsKey = "PulseDeck.Storage.volumeVisibility"
    static let capacityKey = "PulseDeck.Storage.includeReclaimableSpace"
    static let includesReclaimableSpaceByDefault = true

    static func includesReclaimableSpace(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: capacityKey) as? Bool ?? includesReclaimableSpaceByDefault
    }

    var hidden: Set<String> = []

    init() {}

    init?(rawValue: String) {
        guard let identifiers = try? JSONDecoder().decode([String].self, from: Data(rawValue.utf8))
        else { return nil }
        hidden = Set(identifiers)
    }

    var rawValue: String {
        guard let encoded = try? JSONEncoder().encode(hidden.sorted()) else { return "[]" }
        return String(decoding: encoded, as: UTF8.self)
    }

    func visible(_ volumes: [Volume]) -> [Volume] {
        volumes.filter { !hidden.contains($0.visibilityID) }
    }
}

enum VolumeCategory: Equatable {
    case local, removable, network

    init(_ volume: Volume) {
        if volume.networkID != nil { self = .network }
        else if volume.isRemovable == true { self = .removable }
        else { self = .local }
    }

    var title: String {
        switch self {
        case .local: "Local volumes"
        case .removable: "Removable volumes"
        case .network: "Network volumes"
        }
    }
}

struct MountedVolumeList: View {
    let volumes: [Volume]
    @Binding var visibility: VolumeVisibility
    @Binding var includeReclaimableSpace: Bool
    var onHistory: ((Volume) -> Void)? = nil
    var category: VolumeCategory? = nil
    var showsOptions = true

    var body: some View {
        let matching = category.map { category in volumes.filter { VolumeCategory($0) == category } } ?? volumes
        let visible = visibility.visible(matching)
        VStack(alignment: .leading, spacing: 8) {
            Text(category?.title ?? "Mounted volumes").font(.headline)
            if visible.isEmpty {
                Text(matching.isEmpty ? "No mounted volumes found" : "All mounted volumes are hidden")
                    .foregroundStyle(.secondary)
            }
            ForEach(visible) { volume in
                MountedVolumeReading(volume: volume, includeReclaimableSpace: includeReclaimableSpace,
                                     onHistory: onHistory.map { action in { action(volume) } })
            }
            if category == .removable { UnmountedVolumeList() }
            if showsOptions { volumeOptions }
        }
    }

    private var volumeOptions: some View {
        DisclosureGroup("Volume options") {
            VStack(alignment: .leading, spacing: 8) {
                Toggle("Include reclaimable space in available capacity", isOn: $includeReclaimableSpace)
                    .help("Use the volume’s available capacity estimate for important files when macOS provides it.")
                ForEach(volumes) { volume in
                    let key = volume.visibilityID
                    Toggle(volume.name, isOn: Binding(
                        get: { !visibility.hidden.contains(key) },
                        set: { shown in
                            if shown { visibility.hidden.remove(key) }
                            else { visibility.hidden.insert(key) }
                        }
                    ))
                    .help(volume.id)
                }
                if !visibility.hidden.isEmpty {
                    Button("Show all volumes") { visibility.hidden.removeAll() }
                }
            }
            .padding(.top, 6)
        }
    }
}

struct VolumeCapacitySegments {
    let used: Int64
    let reclaimable: Int64
    let free: Int64

    init?(_ volume: Volume) {
        guard volume.capacity > 0 else { return nil }
        let free = volume.available(includingReclaimable: false)
        let available = volume.available(includingReclaimable: true)
        self.used = volume.capacity - available
        self.reclaimable = available - free
        self.free = free
    }

    var total: Double { Double(used + reclaimable + free) }
}

struct VolumeCapacityBreakdown: View {
    let volume: Volume
    let includeReclaimableSpace: Bool
    var onHide: (() -> Void)? = nil
    @State private var showOpenError = false

    var body: some View {
        if let segments = VolumeCapacitySegments(volume) {
            let available = volume.available(includingReclaimable: includeReclaimableSpace)
            VStack(spacing: 4) {
                capacityBar(segments)
                reading("Total capacity", volume.capacity)
                reading("Used", volume.capacity - available)
                reading("Available", available)
                if available > segments.free {
                    reading("Free without reclaiming", segments.free)
                }
                if let estimate = volume.reclaimableEstimate {
                    reading("Estimated reclaimable", estimate)
                        .help("The difference between free space and the capacity macOS reports as available for important files.")
                }
            }
        } else {
            Text("Capacity reading unavailable").foregroundStyle(.secondary)
        }
        if let onHide {
            HStack {
                Button("Open in Finder", systemImage: "folder", action: openVolume)
                Spacer()
                Button("Hide Volume", systemImage: "eye.slash", action: onHide)
            }
            .alert("Couldn’t open \(volume.name)", isPresented: $showOpenError) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Make sure the volume is still mounted and try again.")
            }
        }
    }

    private func capacityBar(_ segments: VolumeCapacitySegments) -> some View {
        GeometryReader { geometry in
            let unit = geometry.size.width / segments.total
            HStack(spacing: 0) {
                Rectangle().fill(Color.accentColor).frame(width: unit * Double(segments.used))
                Rectangle().fill(Color.secondary.opacity(0.58)).frame(width: unit * Double(segments.reclaimable))
                Rectangle().fill(Color.secondary.opacity(0.20)).frame(width: unit * Double(segments.free))
            }
            .clipShape(Capsule())
        }
        .frame(height: 8)
        .accessibilityHidden(true)
        .help("Solid shows used space, shaded shows estimated reclaimable space, and light shows free space.")
    }

    private func reading(_ title: String, _ value: Int64) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(bytes(UInt64(value))).monospacedDigit().foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    private func openVolume() {
        guard let url = volume.finderURL(in: MountedFilesystem.visible()), NSWorkspace.shared.open(url) else {
            showOpenError = true
            return
        }
    }
}

struct MountedVolumeReading: View {
    let volume: Volume
    let includeReclaimableSpace: Bool
    var onHistory: (() -> Void)? = nil
    @State private var ejecting = false
    @State private var showEjectError = false
    @State private var ejectError = ""

    var body: some View {
        let available = volume.available(includingReclaimable: includeReclaimableSpace)
        HStack {
            Text(volume.name)
            if volume.networkID != nil {
                Image(systemName: "network").foregroundStyle(.secondary)
                    .accessibilityLabel("Network volume")
                    .help("Network volume. Uses capacity reported by macOS.")
            }
            Spacer()
            Text(bytes(UInt64(available)) + " free").monospacedDigit().foregroundStyle(.secondary)
            if let onHistory {
                Button(action: onHistory) { Image(systemName: "chart.xyaxis.line") }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Show capacity history for " + volume.name)
                    .help("Show capacity history for " + volume.name)
            }
            if VolumeEjection.isOffered(for: volume) {
                Button(action: eject) { Image(systemName: "eject") }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Eject " + volume.name)
                    .help("Eject " + volume.name)
                    .disabled(ejecting)
            }
        }
        .alert("Couldn’t eject " + volume.name, isPresented: $showEjectError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(ejectError)
        }
        if volume.capacity > 0 {
            ProgressView(value: Double(volume.capacity - available) / Double(volume.capacity))
                .accessibilityLabel(volume.name + " used capacity")
        }
    }

    private func eject() {
        ejecting = true
        Task {
            defer { ejecting = false }
            do {
                try await VolumeEjection.shared.eject(volume)
            } catch {
                ejectError = error.localizedDescription
                showEjectError = true
            }
        }
    }
}
