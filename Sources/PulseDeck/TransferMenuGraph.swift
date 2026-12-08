import SwiftUI

struct StackedMetricStatus: View {
    struct Row {
        let name: String
        let marker: String
        let value: String
        var color: Color? = nil
    }

    let symbol: String?
    let name: String
    let top: Row
    let bottom: Row
    let showMarkers: Bool

    var body: some View {
        HStack(spacing: 4) {
            if let symbol { Image(systemName: symbol) }
            if showMarkers {
                VStack(spacing: 0) {
                    Text(top.marker).foregroundColor(top.color)
                    Text(bottom.marker).foregroundColor(bottom.color)
                }
                .menuBarText(size: 8, weight: .semibold)
            }
            VStack(alignment: .trailing, spacing: 0) {
                Text(top.value).foregroundColor(top.color)
                Text(bottom.value).foregroundColor(bottom.color)
            }
            .menuBarText(size: 9, weight: .medium).monospacedDigit()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(name)
        .accessibilityValue("\(top.name) \(top.value), \(bottom.name) \(bottom.value)")
    }
}

enum TransferActivityIndicatorStyle {
    case arrows, dots

    var diskBackground: MenuGraph { self == .arrows ? .diskActivityArrows : .diskActivityDots }
    var networkBackground: MenuGraph { self == .arrows ? .networkActivityArrows : .networkActivityDots }
}

enum TransferActivityThreshold: String, CaseIterable {
    static let diskKey = "menuDiskActivityThreshold"
    static let networkKey = "menuNetworkActivityThreshold"

    case oneKiB = "1 KiB/s"
    case tenKiB = "10 KiB/s"
    case hundredKiB = "100 KiB/s"
    case oneMiB = "1 MiB/s"

    var bytesPerSecond: Double {
        switch self {
        case .oneKiB: 1_024
        case .tenKiB: 10_240
        case .hundredKiB: 102_400
        case .oneMiB: 1_048_576
        }
    }
}

enum TransferIndicatorColor: String {
    case lightIncoming, lightOutgoing, lightIdle
    case darkIncoming, darkOutgoing, darkIdle

    static func options(for scheme: ColorScheme) -> (incoming: Self, outgoing: Self, idle: Self) {
        scheme == .dark ? (.darkIncoming, .darkOutgoing, .darkIdle) : (.lightIncoming, .lightOutgoing, .lightIdle)
    }
}

typealias TransferIndicatorColors = MenuColorOverrides<TransferIndicatorColor>

extension TransferIndicatorColors {
    static var diskArrowsKey: String { "menuDiskActivityArrowColors" }
    static var diskDotsKey: String { "menuDiskActivityDotColors" }
    static var networkArrowsKey: String { "menuNetworkActivityArrowColors" }
    static var networkDotsKey: String { "menuNetworkActivityDotColors" }
}

struct TransferIndicatorSettings: View {
    var appearance = AppearancePreferences()
    @Binding var threshold: TransferActivityThreshold
    @Binding var colors: TransferIndicatorColors
    let palette: ChartPalette
    let incomingTitle: LocalizedStringKey
    let outgoingTitle: LocalizedStringKey

    var body: some View {
        Picker("Activity threshold", selection: $threshold) {
            ForEach(TransferActivityThreshold.allCases, id: \.self) { choice in
                Text(verbatim: choice.rawValue).tag(choice)
            }
        }
        DisclosureGroup("Activity indicator colors") {
            Text("Light appearance").font(.caption).foregroundStyle(.secondary)
            TransferIndicatorColorControls(scheme: .light, theme: appearance.light, palette: palette,
                                           incomingTitle: incomingTitle, outgoingTitle: outgoingTitle, colors: $colors)
            Text("Dark appearance").font(.caption).foregroundStyle(.secondary)
            TransferIndicatorColorControls(scheme: .dark, theme: appearance.dark, palette: palette,
                                           incomingTitle: incomingTitle, outgoingTitle: outgoingTitle, colors: $colors)
            Button("Reset indicator colors") { colors = TransferIndicatorColors() }.disabled(colors.isEmpty)
        }
    }
}

private struct TransferIndicatorColorControls: View {
    let scheme: ColorScheme
    let theme: MenuBarGraphTheme
    let palette: ChartPalette
    let incomingTitle: LocalizedStringKey
    let outgoingTitle: LocalizedStringKey
    @Binding var colors: TransferIndicatorColors

    var body: some View {
        let options = TransferIndicatorColor.options(for: scheme)
        let fallback = theme.colors(for: palette)
        MenuColorPicker(title: incomingTitle, option: options.incoming, fallback: fallback.memory, colors: $colors)
        MenuColorPicker(title: outgoingTitle, option: options.outgoing, fallback: fallback.gpu, colors: $colors)
        MenuColorPicker(title: "Inactive indicator color", option: options.idle,
                        fallback: .secondary, colors: $colors)
    }
}

struct TransferActivityIndicator: View {
    @Environment(\.colorScheme) private var colorScheme

    let style: TransferActivityIndicatorStyle
    let incoming: Double?
    let outgoing: Double?
    let incomingColor: Color
    let outgoingColor: Color
    let label: String
    let value: String
    let showsBackground: Bool
    var minimumActiveReading: Double = 0
    var borderColor: Color? = nil
    var activityColors = TransferIndicatorColors()

    var body: some View {
        let options = TransferIndicatorColor.options(for: colorScheme)
        let idle = activityColors.overrideColor(for: options.idle) ?? borderColor
        VStack(spacing: 1) {
            marker(incoming, color: activityColors.selection(for: options.incoming, fallback: incomingColor),
                   arrow: "arrow.down", idle: idle)
            marker(outgoing, color: activityColors.selection(for: options.outgoing, fallback: outgoingColor),
                   arrow: "arrow.up", idle: idle)
        }
        .frame(width: 13, height: 16)
        .background {
            if colorScheme == .light && showsBackground {
                RoundedRectangle(cornerRadius: 3).fill(.secondary.opacity(0.18))
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(value)
    }

    @ViewBuilder private func marker(_ rate: Double?, color: Color, arrow: String, idle: Color?) -> some View {
        let reading = rate.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        let active = (reading ?? 0) > minimumActiveReading
        let markerColor = active ? color : .secondary.opacity(0.45)
        Group {
            if reading != nil {
                if style == .arrows {
                    Image(systemName: arrow)
                        .font(.system(size: 7, weight: .bold))
                        .foregroundStyle(active ? color : idle ?? markerColor)
                } else if let idle {
                    Group {
                        if active {
                            Circle().fill(color)
                        } else {
                            Circle().strokeBorder(idle, lineWidth: 1)
                        }
                    }
                    .frame(width: 5, height: 5)
                } else {
                    Circle().fill(markerColor).frame(width: 5, height: 5)
                }
            } else {
                Capsule().fill(markerColor).frame(width: 5, height: 1)
            }
        }
        .frame(height: 7)
    }
}

enum TransferMenuGraphStyle: String, CaseIterable {
    static let diskKey = "menuDiskActivityStyle"
    static let networkKey = "menuNetworkActivityStyle"

    case opposed = "Opposed", stacked = "Stacked", centered = "Centered"

    func peak(for sample: TransferMenuSample) -> Double {
        switch self {
        case .opposed: return max(sample.incoming, sample.outgoing)
        case .stacked, .centered: return sample.incoming + sample.outgoing
        }
    }

    func pagingBands(incoming: Double, outgoing: Double) -> (incoming: Range<Double>, outgoing: Range<Double>) {
        switch self {
        case .opposed:
            return (0.5..<(0.5 + incoming / 2), (0.5 - outgoing / 2)..<0.5)
        case .stacked:
            return (outgoing..<(outgoing + incoming), 0..<outgoing)
        case .centered:
            let bottom = (1 - incoming - outgoing) / 2
            return ((bottom + outgoing)..<(bottom + outgoing + incoming), bottom..<(bottom + outgoing))
        }
    }
}

enum TransferMenuGraphScaling {
    case disk, network, paging

    func peaks(for samples: [TransferMenuSample], style: TransferMenuGraphStyle) -> (incoming: Double, outgoing: Double) {
        switch self {
        case .disk, .network:
            let minimum = self == .network ? 1024.0 : 0
            return samples.reduce(into: (incoming: minimum, outgoing: minimum)) { peaks, sample in
                peaks.incoming = max(peaks.incoming, sample.incoming)
                peaks.outgoing = max(peaks.outgoing, sample.outgoing)
            }
        case .paging:
            let peak = samples.reduce(1) { max($0, style.peak(for: $1)) }
            return (peak, peak)
        }
    }

    func bands(for sample: TransferMenuSample, style: TransferMenuGraphStyle,
               peaks: (incoming: Double, outgoing: Double)) -> (incoming: Range<Double>, outgoing: Range<Double>) {
        let incoming = peaks.incoming > 0 ? sample.incoming / peaks.incoming : 0
        let outgoing = peaks.outgoing > 0 ? sample.outgoing / peaks.outgoing : 0
        if self == .paging {
            return style.pagingBands(incoming: incoming, outgoing: outgoing)
        }

        // Reads occupy the lower half for disks, and downloads the upper half for networks.
        let lowerHeight = (self == .disk ? incoming : outgoing) / 2
        let upperHeight = (self == .disk ? outgoing : incoming) / 2
        let lower: Range<Double>
        let upper: Range<Double>
        switch style {
        case .opposed:
            lower = 0..<lowerHeight
            upper = (1 - upperHeight)..<1
        case .centered:
            lower = (0.5 - lowerHeight)..<0.5
            upper = 0.5..<(0.5 + upperHeight)
        case .stacked:
            lower = (0.5 - lowerHeight)..<0.5
            upper = (1 - upperHeight)..<1
        }
        return self == .disk ? (lower, upper) : (upper, lower)
    }
}

enum TransferHistoryGraphWidth {
    static let diskKey = "menuDiskActivityHistoryWidth"
    static let networkKey = "menuNetworkActivityHistoryWidth"
    static let standard = 40
    static let range = 8...100

    static func bounded(_ width: Int) -> Int {
        min(range.upperBound, max(range.lowerBound, width))
    }

    static func resolved(_ override: Int?) -> Int {
        bounded(override ?? standard)
    }
}

enum TransferHistoryGraphColor: String {
    case lightIncoming, lightOutgoing, lightBorder
    case darkIncoming, darkOutgoing, darkBorder

    static func options(for scheme: ColorScheme) -> (incoming: Self, outgoing: Self, border: Self) {
        scheme == .dark ? (.darkIncoming, .darkOutgoing, .darkBorder) : (.lightIncoming, .lightOutgoing, .lightBorder)
    }
}

typealias TransferHistoryGraphColors = MenuColorOverrides<TransferHistoryGraphColor>

extension TransferHistoryGraphColors {
    static var diskKey: String { "menuDiskActivityHistoryColors" }
    static var networkKey: String { "menuNetworkActivityHistoryColors" }
}

struct TransferHistoryGraphSettings: View {
    var appearance = AppearancePreferences()
    @Binding var widthOverride: Int?
    @Binding var colors: TransferHistoryGraphColors
    let palette: ChartPalette
    let incomingTitle: LocalizedStringKey
    let outgoingTitle: LocalizedStringKey

    var body: some View {
        let range = TransferHistoryGraphWidth.range
        let sliderWidth = Binding(
            get: { Double(TransferHistoryGraphWidth.resolved(widthOverride)) },
            set: { widthOverride = TransferHistoryGraphWidth.bounded(Int($0.rounded())) }
        )
        Slider(value: sliderWidth, in: Double(range.lowerBound)...Double(range.upperBound), step: 1) {
            Text("Activity history graph width: \(Int(sliderWidth.wrappedValue)) pt")
        }
        Button("Reset activity history graph width", action: resetWidth)
            .disabled(widthOverride == nil)
        DisclosureGroup("Activity history graph colors") {
            Text("Light appearance").font(.caption).foregroundStyle(.secondary)
            colorControls(scheme: .light, theme: appearance.light)
            Text("Dark appearance").font(.caption).foregroundStyle(.secondary)
            colorControls(scheme: .dark, theme: appearance.dark)
            Button("Reset activity history graph colors") { colors = TransferHistoryGraphColors() }
                .disabled(colors.isEmpty)
        }
    }

    func resetWidth() {
        widthOverride = nil
    }

    @ViewBuilder private func colorControls(scheme: ColorScheme, theme: MenuBarGraphTheme) -> some View {
        let options = TransferHistoryGraphColor.options(for: scheme)
        let fallback = theme.colors(for: palette)
        MenuColorPicker(title: incomingTitle, option: options.incoming, fallback: fallback.memory, colors: $colors)
        MenuColorPicker(title: outgoingTitle, option: options.outgoing, fallback: fallback.gpu, colors: $colors)
        MenuColorPicker(title: "Activity graph border color", option: options.border, fallback: .secondary, colors: $colors)
    }
}

struct TransferMenuSample {
    static let duration = MenuHistoryInterval.duration

    let start: Double
    let end: Double
    let incoming: Double
    let outgoing: Double

    static func recent(_ history: [HistoryPoint], endingAt end: Date,
                       rates: (HistoryPoint) -> (Double?, Double?)) -> [Self] {
        MenuHistoryInterval.recent(history, endingAt: end).compactMap { interval, point in
            let (first, second) = rates(point)
            let incoming = rate(first)
            let outgoing = rate(second)
            guard incoming != nil || outgoing != nil else { return nil }
            return Self(start: interval.start, end: interval.end,
                        incoming: incoming ?? 0, outgoing: outgoing ?? 0)
        }
    }

    private static func rate(_ value: Double?) -> Double? {
        guard let value, value.isFinite, value >= 0 else { return nil }
        return value
    }
}

struct TransferMenuGraph: View {
    @Environment(\.colorScheme) private var colorScheme
    let samples: [TransferMenuSample]
    let style: TransferMenuGraphStyle
    let palette: ChartPalette
    let label: String
    let value: String
    var theme = MenuBarGraphTheme.metricColors
    var showsBackground = true
    let width: Int
    var graphColors = TransferHistoryGraphColors()
    var scaling = TransferMenuGraphScaling.paging

    var body: some View {
        Group {
            if samples.isEmpty {
                Text("—").menuBarText()
            } else {
                let options = TransferHistoryGraphColor.options(for: colorScheme)
                let themeColors = theme.colors(for: palette)
                let incoming = graphColors.selection(for: options.incoming, fallback: themeColors.memory)
                let outgoing = graphColors.selection(for: options.outgoing, fallback: themeColors.gpu)
                Canvas { context, size in
                    let peaks = scaling.peaks(for: samples, style: style)
                    for sample in samples {
                        let bands = scaling.bands(for: sample, style: style, peaks: peaks)
                        let x = size.width * sample.start
                        let width = size.width * (sample.end - sample.start)
                        if !bands.incoming.isEmpty {
                            context.fill(Path(rect(x: x, width: width, band: bands.incoming, size: size)),
                                         with: .color(incoming))
                        }
                        if !bands.outgoing.isEmpty {
                            context.fill(Path(rect(x: x, width: width, band: bands.outgoing, size: size)),
                                         with: .color(outgoing))
                        }
                        if bands.incoming.isEmpty && bands.outgoing.isEmpty {
                            let anchors = bands.incoming.lowerBound == bands.outgoing.lowerBound
                                ? [bands.incoming.lowerBound] : [bands.incoming.lowerBound, bands.outgoing.lowerBound]
                            for anchor in anchors {
                                let baseline = min(size.height - 1, max(0, size.height * (1 - anchor) - 0.5))
                                context.fill(Path(CGRect(x: x, y: baseline, width: width, height: 1)),
                                             with: .color(.secondary.opacity(0.5)))
                            }
                        }
                    }
                }
                .frame(height: 14)
                .background {
                    if colorScheme == .light && showsBackground {
                        RoundedRectangle(cornerRadius: 2).fill(.secondary.opacity(0.18))
                    }
                }
                .overlay {
                    if let border = graphColors.overrideColor(for: options.border) {
                        RoundedRectangle(cornerRadius: 2).strokeBorder(border, lineWidth: 1)
                    }
                }
            }
        }
        .frame(width: CGFloat(TransferHistoryGraphWidth.bounded(width)))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(value)
    }

    private func rect(x: CGFloat, width: CGFloat, band: Range<Double>, size: CGSize) -> CGRect {
        CGRect(x: x, y: size.height * (1 - band.upperBound), width: width,
               height: size.height * (band.upperBound - band.lowerBound))
    }
}
