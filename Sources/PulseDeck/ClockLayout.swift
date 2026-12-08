import AppKit
import SwiftUI

enum ClockFormat {
    static let worldKey = "PulseDeck.Clock.worldPattern"
    static let maximumPatternLength = 128
    static let systemOffsetToken = "{offset}"
    static let fuzzyToken = "{fuzzy}"
    static let examples = [
        ("System time", ""),
        ("12-hour time", "h:mm a"),
        ("24-hour time", "HH:mm"),
        ("Time with seconds", "HH:mm:ss"),
        ("Day and time", "EEE HH:mm"),
        ("Date and time zone", "MMM d HH:mm z"),
        ("Time and system offset", "HH:mm ({offset})"),
        ("Fuzzy clock", fuzzyToken),
        ("Day and fuzzy clock", "EEE {fuzzy}"),
        ("Week number", "w")
    ]

    static func showsSeconds(_ pattern: String, automatic: Bool = false) -> Bool {
        if pattern.isEmpty { return automatic }
        return pattern.split(separator: "'", omittingEmptySubsequences: false).enumerated()
            .contains { index, text in
                index.isMultiple(of: 2) &&
                    text.replacingOccurrences(of: systemOffsetToken, with: "").contains { "sSA".contains($0) }
            }
    }

    static func hasFlashingSeparators(_ pattern: String) -> Bool {
        pattern.isEmpty || markedSeparators(in: pattern) != nil
    }

    static func separatorsAreHidden(at date: Date) -> Bool {
        Int(date.timeIntervalSince1970.rounded(.down)) % 2 != 0
    }

    static func menuText(_ date: Date, zone: TimeZone, pattern: String, automaticSeconds: Bool,
                         hideSeparators: Bool, locale: Locale = .autoupdatingCurrent,
                         weekNumberFormat: PlacesWeekNumberFormat = .iso8601) -> AttributedString {
        let marked = hideSeparators ? markedSeparators(in: pattern) : nil
        let formatted = text(date, zone: zone, pattern: marked?.pattern ?? pattern, locale: locale,
                             automaticSeconds: automaticSeconds, weekNumberFormat: weekNumberFormat)
        guard hideSeparators, pattern.isEmpty || marked != nil else { return AttributedString(formatted) }
        var result = AttributedString()
        var start = formatted.startIndex
        for index in formatted.indices {
            let character = formatted[index]
            let separator: Character
            if let replacement = marked?.separators[character] {
                separator = replacement
            } else if pattern.isEmpty, character == ":" || character == ".",
                      index > formatted.startIndex, formatted.index(after: index) < formatted.endIndex,
                      formatted[formatted.index(before: index)].isNumber,
                      formatted[formatted.index(after: index)].isNumber {
                separator = character
            } else {
                continue
            }
            result += AttributedString(formatted[start..<index])
            var hidden = AttributedString(String(separator))
            hidden.foregroundColor = .clear
            result += hidden
            start = formatted.index(after: index)
        }
        result += AttributedString(formatted[start...])
        return result
    }

    private static func markedSeparators(in pattern: String) -> (pattern: String, separators: [Character: Character])? {
        func isTimeSeparator(_ character: Character, after left: Character?, before right: Character?) -> Bool {
            guard character == ":" || character == ".", let left, let right else { return false }
            return ("hHKk".contains(left) && right == "m") || (left == "m" && right == "s") || (left == "s" && right == "S")
        }

        let markers = Array((0xE010...0xF8FF).lazy.compactMap { UnicodeScalar($0).map(Character.init) }
            .filter { !pattern.contains($0) }.prefix(2))
        guard markers.count == 2 else { return nil }
        let replacements: [Character: Character] = [":": markers[0], ".": markers[1]]
        var parts = pattern.split(separator: "'", omittingEmptySubsequences: false).map(Array.init)
        var found = false
        for index in parts.indices {
            if index.isMultiple(of: 2) {
                for offset in parts[index].indices.dropFirst().dropLast() {
                    let character = parts[index][offset]
                    if isTimeSeparator(character, after: parts[index][offset - 1], before: parts[index][offset + 1]),
                       let marker = replacements[character] {
                        parts[index][offset] = marker
                        found = true
                    }
                }
            } else if parts[index].count == 1, index + 1 < parts.count {
                let character = parts[index][0]
                if isTimeSeparator(character, after: parts[index - 1].last, before: parts[index + 1].first),
                   let marker = replacements[character] {
                    parts[index][0] = marker
                    found = true
                }
            }
        }
        guard found else { return nil }
        return (parts.map { String($0) }.joined(separator: "'"), [markers[0]: ":", markers[1]: "."])
    }

    static func text(_ date: Date, zone: TimeZone, pattern: String, locale: Locale = .autoupdatingCurrent,
                     automaticSeconds: Bool = false, systemZone: TimeZone = .autoupdatingCurrent,
                     weekNumberFormat: PlacesWeekNumberFormat = .iso8601) -> String {
        if !pattern.isEmpty {
            let formatter = DateFormatter()
            formatter.locale = locale
            formatter.timeZone = zone
            // A temporary ICU literal lets the phrase contain apostrophes without changing the date pattern.
            var fuzzyMarker = "\u{E000}"
            while pattern.contains(fuzzyMarker) { fuzzyMarker += "\u{E001}" }
            let parts = pattern.components(separatedBy: "'").enumerated().map { index, part in
                guard index.isMultiple(of: 2) else { return part }
                var resolved = part.replacingOccurrences(of: fuzzyToken, with: fuzzyMarker)
                if part.contains("w") {
                    // The clock uses UTC for this token, independent of the display time zone.
                    let calendar = weekNumberFormat.calendar(in: .gmt)
                    let number = calendar.component(.weekOfYear, from: date)
                    resolved = resolved.replacingOccurrences(of: "(?<!w)w(?!w)", with: String(number),
                                                             options: .regularExpression)
                }
                if part.contains(systemOffsetToken) {
                    resolved = resolved.replacingOccurrences(of: systemOffsetToken,
                                                               with: offsetText(date, zone: zone, systemZone: systemZone))
                }
                return resolved
            }
            formatter.dateFormat = parts.joined(separator: "'")
            var formatted = formatter.string(from: date)
            if formatted.contains(fuzzyMarker) {
                formatted = formatted.replacingOccurrences(of: fuzzyMarker, with: fuzzyTime(date, zone: zone, locale: locale))
            }
            if !formatted.isEmpty { return formatted }
        }
        let style = Date.FormatStyle(locale: locale, timeZone: zone).hour().minute()
        return date.formatted(automaticSeconds ? style.second() : style)
    }

    static func relativeTime(_ date: Date, zone: TimeZone, systemZone: TimeZone = .autoupdatingCurrent,
                             locale: Locale = .autoupdatingCurrent) -> String {
        let difference = offsetSeconds(date, zone: zone, systemZone: systemZone)
        guard difference != 0 else { return String(localized: "Same time", locale: locale) }

        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = locale
        let formatter = DateComponentsFormatter()
        formatter.calendar = calendar
        formatter.allowedUnits = [.hour, .minute, .second]
        formatter.unitsStyle = .full
        formatter.zeroFormattingBehavior = .dropAll
        let duration = formatter.string(from: TimeInterval(abs(difference))) ?? "\(abs(difference)) s"
        if difference < 0 { return String(localized: "\(duration) behind", locale: locale) }
        return String(localized: "\(duration) ahead", locale: locale)
    }

    private static func offsetSeconds(_ date: Date, zone: TimeZone, systemZone: TimeZone) -> Int {
        zone.secondsFromGMT(for: date) - systemZone.secondsFromGMT(for: date)
    }

    private static func offsetText(_ date: Date, zone: TimeZone, systemZone: TimeZone) -> String {
        let difference = offsetSeconds(date, zone: zone, systemZone: systemZone)
        let magnitude = abs(difference)
        let hours = magnitude / 3600
        let minutes = (magnitude / 60) % 60
        let seconds = magnitude % 60
        var offset = "\(difference < 0 ? "-" : "+")\(hours)"
        if minutes > 0 || seconds > 0 { offset += String(format: ":%02d", minutes) }
        if seconds > 0 { offset += String(format: ":%02d", seconds) }
        return offset
    }

    private static func fuzzyTime(_ date: Date, zone: TimeZone, locale: Locale) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let minute = calendar.component(.minute, from: date)
        let roundedMinute = ((minute + 2) / 5) * 5
        let isBeforeHour = roundedMinute > 30 && roundedMinute < 60
        let advancesHour = isBeforeHour || roundedMinute == 60
        let hourOfDay = (calendar.component(.hour, from: date) + (advancesHour ? 1 : 0)) % 24
        let hour = hourOfDay % 12
        let minutes = isBeforeHour ? 60 - roundedMinute : roundedMinute % 60

        switch locale.language.languageCode?.identifier {
        case "en":
            let hours = ["twelve", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven"]
            let name = hours[hour]
            if minutes == 0 { return hourOfDay == 0 ? "midnight" : "\(name) o'clock" }
            let quantities = ["", "five", "ten", "quarter", "twenty", "twenty-five", "half"]
            return "\(quantities[minutes / 5]) \(isBeforeHour ? "to" : "past") \(name)"
        case "zh":
            let hours = ["十二", "一", "兩", "三", "四", "五", "六", "七", "八", "九", "十", "十一"]
            let isTraditional = locale.language.script?.identifier == "Hant"
            let point = isTraditional ? "點" : "点"
            let name = hour == 2 && !isTraditional ? "两" : hours[hour]
            if minutes == 0 { return hourOfDay == 0 ? "午夜" : "\(name)\(point)" }
            if minutes == 30 { return "\(name)\(point)半" }
            let quantities = ["", "五分", "十分", "一刻", "二十分", "二十五分"]
            let quantity = quantities[minutes / 5]
            if isBeforeHour { return "差\(quantity)\(name)\(point)" }
            return "\(name)\(point)\(minutes == 5 ? "零" : "")\(quantity)"
        default:
            let rounded = date.addingTimeInterval(Double(roundedMinute - minute) * 60)
            return rounded.formatted(Date.FormatStyle(locale: locale, timeZone: zone).hour().minute())
        }
    }
}

enum ClockFace: String, Codable, CaseIterable {
    case digital = "Digital"
    case analog = "Analog"
}

enum ClockFont: String, Codable, CaseIterable {
    case light = "Light"
    case regular = "Regular"
    case semibold = "Semibold"
    case bold = "Bold"
    case condensed = "Condensed"

    func apply(to font: Font) -> Font {
        switch self {
        case .light: font.weight(.light)
        case .regular: font
        case .semibold: font.weight(.semibold)
        case .bold: font.weight(.bold)
        case .condensed: font.width(.condensed)
        }
    }
}

enum ClockFontSize: String, Codable, CaseIterable {
    case small = "Small"
    case standard = "Standard"
    case large = "Large"

    func pointSize(stacked: Bool) -> CGFloat? {
        switch self {
        case .small: stacked ? 8 : 11
        case .standard: stacked ? 9 : nil
        case .large: stacked ? 10 : 15
        }
    }
}

struct ClockLine: Codable, Identifiable {
    var id = UUID()
    var label = ""
    var zoneID = ""
    var pattern = ""
    private var face: ClockFace?
    private var savedFont: ClockFont?
    private var savedFontSize: ClockFontSize?
    var rgbColor: UInt32?

    static let maximumLabelLength = 32
    static let maximumZoneLength = 128
    var zone: TimeZone { TimeZone(identifier: zoneID) ?? .autoupdatingCurrent }
    var presentation: ClockFace {
        get { face ?? .digital }
        set { face = newValue == .digital ? nil : newValue }
    }
    var fontStyle: ClockFont {
        get { savedFont ?? .regular }
        set { savedFont = newValue == .regular ? nil : newValue }
    }
    var textSize: ClockFontSize {
        get { savedFontSize ?? .standard }
        set { savedFontSize = newValue == .standard ? nil : newValue }
    }
    var tint: Color {
        guard let rgbColor else { return .primary }
        return Color(.sRGB, red: Double((rgbColor >> 16) & 0xff) / 255,
                     green: Double((rgbColor >> 8) & 0xff) / 255, blue: Double(rgbColor & 0xff) / 255)
    }
    var isValid: Bool {
        label.count <= Self.maximumLabelLength && zoneID.count <= Self.maximumZoneLength &&
            pattern.count <= ClockFormat.maximumPatternLength && (rgbColor ?? 0) <= 0xff_ff_ff
    }

    mutating func setTint(_ color: Color) {
        guard let rgb = NSColor(color).usingColorSpace(.sRGB) else { return }
        func channel(_ component: CGFloat) -> UInt32 {
            UInt32((min(max(component, 0), 1) * 255).rounded())
        }
        rgbColor = channel(rgb.redComponent) << 16 | channel(rgb.greenComponent) << 8 | channel(rgb.blueComponent)
    }

    func title(_ date: Date, automaticSeconds: Bool, hideSeparators: Bool,
               weekNumberFormat: PlacesWeekNumberFormat = .iso8601) -> AttributedString {
        let time = ClockFormat.menuText(date, zone: zone, pattern: pattern, automaticSeconds: automaticSeconds,
                                        hideSeparators: hideSeparators, weekNumberFormat: weekNumberFormat)
        return label.isEmpty ? time : AttributedString(label + " ") + time
    }

    func showsSeconds(automatic: Bool) -> Bool {
        presentation == .analog ? automatic : ClockFormat.showsSeconds(pattern, automatic: automatic)
    }
}

struct ClockColumn: Codable, Identifiable {
    var id = UUID()
    var lines = [ClockLine()]
}

struct MenuClockLayout: RawRepresentable {
    static let defaultsKey = "PulseDeck.Clock.menu.v1"
    static let flashingSeparatorsKey = "PulseDeck.Clock.flashingSeparators"
    static let maximumColumns = 4
    static let maximumLines = 2
    var columns = [ClockColumn()]

    init() {}

    init?(rawValue: String) {
        guard let columns = try? JSONDecoder().decode([ClockColumn].self, from: Data(rawValue.utf8)),
              (1...Self.maximumColumns).contains(columns.count),
              Set(columns.map(\.id)).count == columns.count,
              columns.allSatisfy({ column in
                  (1...Self.maximumLines).contains(column.lines.count) &&
                  Set(column.lines.map(\.id)).count == column.lines.count && column.lines.allSatisfy(\.isValid)
              }) else { return nil }
        self.columns = columns
    }

    var rawValue: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(columns) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    func showsSeconds(automatic: Bool) -> Bool {
        columns.contains { column in
            column.lines.contains { $0.showsSeconds(automatic: automatic) }
        }
    }

    var hasFlashingSeparators: Bool {
        columns.contains { column in
            column.lines.contains { $0.presentation == .digital && ClockFormat.hasFlashingSeparators($0.pattern) }
        }
    }
}

struct ClockTimeline<Content: View>: View {
    let showsSeconds: Bool
    @ViewBuilder var content: (Date) -> Content

    var body: some View {
        if showsSeconds {
            TimelineView(.periodic(from: Date(timeIntervalSince1970: 0), by: 1)) { content($0.date) }
        } else {
            TimelineView(.everyMinute) { content($0.date) }
        }
    }
}

struct MenuClockStatus: View {
    @AppStorage(PlacesWeekNumberFormat.preferenceKey) private var weekNumberFormat = PlacesWeekNumberFormat.iso8601
    let layout: MenuClockLayout
    let automaticSeconds: Bool
    let style: StatusStyle
    var flashSeparators = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.menuBarTypography) private var typography

    private var flashes: Bool { flashSeparators && !reduceMotion && layout.hasFlashingSeparators }

    var body: some View {
        if style == .icon {
            Image(systemName: "clock").accessibilityLabel("Clock")
        } else {
            ClockTimeline(showsSeconds: flashes || layout.showsSeconds(automatic: automaticSeconds)) { date in
                faceRows(at: date)
            }
        }
    }

    func faceRows(at date: Date) -> some View {
        let includesDigital = layout.columns.contains { $0.lines.contains { $0.presentation == .digital } }
        let hideSeparators = flashes && ClockFormat.separatorsAreHidden(at: date)
        return HStack(spacing: 6) {
            if style == .iconAndValue && includesDigital {
                Image(systemName: "clock").accessibilityHidden(true)
            }
            ForEach(layout.columns) { column in
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(column.lines) { line in
                        let stacked = column.lines.count == 2
                        Group {
                            if line.presentation == .analog {
                                AnalogMenuClock(line: line, date: date, showsSeconds: automaticSeconds, stacked: stacked)
                            } else {
                                Text(line.title(date, automaticSeconds: automaticSeconds, hideSeparators: hideSeparators,
                                                weekNumberFormat: weekNumberFormat))
                                    .font(typography.clockFont(style: line.fontStyle, size: line.textSize, stacked: stacked))
                            }
                        }
                        .foregroundStyle(line.tint)
                        .monospacedDigit()
                        .lineLimit(1)
                    }
                }
            }
        }
        .accessibilityElement(children: .combine)
    }
}

struct AnalogClockHands {
    let hour: Double
    let minute: Double
    let second: Double

    init(date: Date, zone: TimeZone, showsSeconds: Bool) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let time = calendar.dateComponents([.hour, .minute, .second], from: date)
        second = Double(time.second ?? 0) / 60
        minute = (Double(time.minute ?? 0) + (showsSeconds ? second : 0)) / 60
        hour = (Double((time.hour ?? 0) % 12) + minute) / 12
    }
}

private struct AnalogMenuClock: View {
    let line: ClockLine
    let date: Date
    let showsSeconds: Bool
    let stacked: Bool

    var body: some View {
        let hands = AnalogClockHands(date: date, zone: line.zone, showsSeconds: showsSeconds)
        let diameter: CGFloat = stacked ? 10 : 16
        HStack(spacing: 3) {
            Canvas { context, size in
                let width = stacked ? 0.75 : 1.15
                let center = CGPoint(x: size.width / 2, y: size.height / 2)
                let radius = size.width / 2 - width / 2
                let dial = Path(ellipseIn: CGRect(origin: .zero, size: size).insetBy(dx: width / 2, dy: width / 2))
                context.stroke(dial, with: .foreground, lineWidth: width)
                func hand(_ turn: Double, reach: Double, stroke: Double) {
                    let radians = turn * 2 * .pi
                    let end = CGPoint(x: center.x + sin(radians) * radius * reach,
                                      y: center.y - cos(radians) * radius * reach)
                    var path = Path()
                    path.move(to: center)
                    path.addLine(to: end)
                    context.stroke(path, with: .foreground, style: StrokeStyle(lineWidth: stroke, lineCap: .round))
                }
                hand(hands.hour, reach: 0.53, stroke: width * 1.3)
                hand(hands.minute, reach: 0.76, stroke: width)
                if showsSeconds { hand(hands.second, reach: 0.88, stroke: width * 0.6) }
            }
            .frame(width: diameter, height: diameter)
            if !line.label.isEmpty { Text(line.label) }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(line.label.isEmpty ? "Clock" : line.label)
        .accessibilityValue(ClockFormat.text(date, zone: line.zone, pattern: "", automaticSeconds: showsSeconds))
    }
}

struct ClockSettings: View {
    @Binding var layout: MenuClockLayout
    @Binding var automaticSeconds: Bool
    @Binding var flashSeparators: Bool
    var includesWorldClockFormat = true
    @AppStorage(ClockFormat.worldKey) private var worldPattern = ""
    @AppStorage(PlacesWeekNumberFormat.preferenceKey) private var weekNumberFormat = PlacesWeekNumberFormat.iso8601
    @AppStorage(PlacesPreferences.placesKey) private var storedPlaces = Data()

    var body: some View {
        DisclosureGroup("Clocks") {
            VStack(alignment: .leading, spacing: 10) {
                Toggle("Show seconds on analog and system-format clocks", isOn: $automaticSeconds)
                Toggle("Flash time separators", isOn: $flashSeparators)
                Picker("Week number format", selection: $weekNumberFormat) {
                    ForEach(PlacesWeekNumberFormat.allCases) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
                }
                ForEach($layout.columns) { $column in
                    let columnID = column.id
                    GroupBox {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach($column.lines) { $line in
                                let lineID = line.id
                                HStack {
                                    TextField("Label", text: limited($line.label, to: ClockLine.maximumLabelLength),
                                              prompt: Text("Optional label"))
                                    if layout.columns.count > 1 || column.lines.count > 1 {
                                        Button {
                                            remove(lineID, from: columnID)
                                        } label: {
                                            Image(systemName: "minus.circle")
                                        }
                                        .help("Remove this clock")
                                        .accessibilityLabel("Remove clock")
                                    }
                                }
                                HStack {
                                    TextField("Time zone", text: limited($line.zoneID, to: ClockLine.maximumZoneLength),
                                              prompt: Text("System time zone"))
                                        .help("Enter an IANA time zone such as Asia/Shanghai.")
                                    Menu("Time Zones") {
                                        Button("System Time Zone") { line.zoneID = "" }
                                        Button("UTC") { line.zoneID = "UTC" }
                                        ForEach(PlacesPreferences.places(from: storedPlaces)) { place in
                                            Button(place.name) { line.zoneID = place.timeZoneID }
                                        }
                                    }
                                }
                                if !line.zoneID.isEmpty && TimeZone(identifier: line.zoneID) == nil {
                                    Text("Unknown time zone. Showing system time.").font(.caption).foregroundStyle(.secondary)
                                }
                                Picker("Clock face", selection: $line.presentation) {
                                    ForEach(ClockFace.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                                }
                                if line.presentation == .digital {
                                    formatField("Menu bar format", pattern: $line.pattern)
                                }
                                DisclosureGroup("Clock appearance") {
                                    VStack(alignment: .leading, spacing: 6) {
                                        Picker("Font", selection: $line.fontStyle) {
                                            ForEach(ClockFont.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                                        }
                                        Picker("Font size", selection: $line.textSize) {
                                            ForEach(ClockFontSize.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                                        }
                                        HStack {
                                            ColorPicker("Clock color", selection: Binding(get: { line.tint },
                                                                                          set: { line.setTint($0) }),
                                                        supportsOpacity: false)
                                            if line.rgbColor != nil {
                                                Button("Use System Color") { line.rgbColor = nil }
                                            }
                                        }
                                    }
                                    .padding(.top, 6)
                                }
                            }
                            if column.lines.count < MenuClockLayout.maximumLines {
                                Button("Add Clock Below") { column.lines.append(ClockLine()) }
                            }
                        }
                    }
                }
                if layout.columns.count < MenuClockLayout.maximumColumns {
                    Button("Add Clock Beside") { layout.columns.append(ClockColumn()) }
                }
                if includesWorldClockFormat { formatField("World clock format", pattern: $worldPattern) }
                Text("Use date patterns such as HH:mm or EEE HH:mm z. Add w for the UTC week number, {fuzzy} for time in words or {offset} for the difference from your Mac’s time. Put literal text in single quotes.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(.top, 6)
        }
    }

    private func formatField(_ title: String, pattern: Binding<String>) -> some View {
        HStack {
            TextField(title, text: limited(pattern, to: ClockFormat.maximumPatternLength), prompt: Text("System time"))
            Menu("Formats") {
                ForEach(ClockFormat.examples, id: \.1) { label, format in
                    Button(LocalizedStringKey(label)) { pattern.wrappedValue = format }
                }
            }
        }
    }

    private func limited(_ text: Binding<String>, to length: Int) -> Binding<String> {
        Binding(get: { text.wrappedValue }, set: { text.wrappedValue = String($0.prefix(length)) })
    }

    private func remove(_ line: UUID, from column: UUID) {
        guard let index = layout.columns.firstIndex(where: { $0.id == column }) else { return }
        if layout.columns[index].lines.count > 1 {
            layout.columns[index].lines.removeAll { $0.id == line }
        } else if layout.columns.count > 1 {
            layout.columns.remove(at: index)
        }
    }
}
