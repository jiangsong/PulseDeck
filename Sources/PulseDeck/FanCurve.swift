import AppKit
import Charts
import SwiftUI
import Telemetry

struct FanCurve: Equatable, RawRepresentable {
    static let defaultsKey = "PulseDeck.Sensors.fanCurve"

    struct Ramp: Codable, Equatable {
        struct Point: Codable, Equatable {
            var temperature: Int
            var speed: Int
        }

        static let temperatureRange = 20...110
        static let speedRange = 0...100
        private var start: Int
        private var full: Int
        private var points: [Point]?

        init(start: Int = 55, full: Int = 95) {
            self.start = start
            self.full = full
        }

        var controlPoints: [Point] {
            if let points { return points }
            let lower = Self.temperatureRange.lowerBound
            let upper = Self.temperatureRange.upperBound
            return [
                start > lower ? Point(temperature: lower, speed: 0) : nil,
                Point(temperature: start, speed: 0),
                Point(temperature: full, speed: 100),
                full < upper ? Point(temperature: upper, speed: 100) : nil
            ].compactMap { $0 }
        }

        var isValid: Bool {
            guard Self.temperatureRange.contains(start), Self.temperatureRange.contains(full), start < full else {
                return false
            }
            let points = controlPoints
            return points.first?.temperature == Self.temperatureRange.lowerBound
                && points.last == Point(temperature: Self.temperatureRange.upperBound, speed: 100)
                && points.allSatisfy { Self.speedRange.contains($0.speed) }
                && zip(points, points.dropFirst()).allSatisfy { $0.0.temperature < $0.1.temperature }
        }

        func fraction(at temperature: Double) -> Double {
            guard temperature.isFinite else { return 0 }
            let points = controlPoints
            guard let right = points.firstIndex(where: { Double($0.temperature) > temperature }) else { return 1 }
            guard right > 0 else { return Double(points[0].speed) / 100 }
            let a = points[right - 1]
            let b = points[right]
            let progress = (temperature - Double(a.temperature)) / Double(b.temperature - a.temperature)
            return (Double(a.speed) + Double(b.speed - a.speed) * progress) / 100
        }

        func temperatureBounds(for index: Int) -> ClosedRange<Int> {
            let points = controlPoints
            let temperature = points[index].temperature
            guard canRemove(index) else { return temperature...temperature }
            return (points[index - 1].temperature + 1)...(points[index + 1].temperature - 1)
        }

        func canRemove(_ index: Int) -> Bool {
            index > 0 && index < controlPoints.count - 1
        }

        mutating func move(_ index: Int, temperature: Double, speed: Double) {
            var points = controlPoints
            guard points.indices.contains(index), index < points.count - 1,
                  temperature.isFinite, speed.isFinite else { return }
            let bounds = temperatureBounds(for: index)
            let point = Point(temperature: Self.clamp(temperature, to: bounds),
                              speed: Self.clamp(speed, to: Self.speedRange))
            guard points[index] != point else { return }
            points[index] = point
            self.points = points
        }

        @discardableResult
        mutating func insert(at temperature: Double) -> Int? {
            guard temperature.isFinite else { return nil }
            let temperature = Self.clamp(temperature, to: Self.temperatureRange)
            var points = controlPoints
            guard let index = points.firstIndex(where: { $0.temperature >= temperature }),
                  points[index].temperature != temperature else { return nil }
            let speed = Int((fraction(at: Double(temperature)) * 100).rounded())
            points.insert(Point(temperature: temperature, speed: speed), at: index)
            self.points = points
            return index
        }

        mutating func remove(_ index: Int) {
            guard canRemove(index) else { return }
            var points = controlPoints
            points.remove(at: index)
            self.points = points
        }

        var largestGapMidpoint: Int? {
            let points = controlPoints
            let gaps = zip(points, points.dropFirst())
            guard let widest = gaps.max(by: {
                $0.1.temperature - $0.0.temperature < $1.1.temperature - $1.0.temperature
            }), widest.1.temperature - widest.0.temperature > 1 else { return nil }
            return (widest.0.temperature + widest.1.temperature) / 2
        }

        private static func clamp(_ value: Double, to range: ClosedRange<Int>) -> Int {
            Int(min(Double(range.upperBound), max(Double(range.lowerBound), value.rounded())))
        }
    }

    enum Demand: Equatable {
        case system, raiseFloor(Int), unavailable
    }

    private struct Configuration: Codable, Equatable {
        var sensor: String?
        var sync = true
        var shared = Ramp()
        var individual: [Int: Ramp] = [:]

        var isValid: Bool {
            (sensor.map { !$0.isEmpty } ?? true) && shared.isValid && individual.allSatisfy {
                (0..<Int(PDMaxFans)).contains($0.key) && $0.value.isValid
            }
        }
    }

    private var configuration = Configuration()

    init() {}

    init?(rawValue: String) {
        guard let stored = try? JSONDecoder().decode(Configuration.self, from: Data(rawValue.utf8)),
              stored.isValid else { return nil }
        configuration = stored
    }

    var rawValue: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return (try? encoder.encode(configuration)).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    var sensor: String? {
        get { configuration.sensor }
        set { configuration.sensor = newValue }
    }

    var synced: Bool {
        get { configuration.sync }
        set { configuration.sync = newValue }
    }

    func ramp(for fan: Int?) -> Ramp {
        fan.flatMap { configuration.individual[$0] } ?? configuration.shared
    }

    mutating func setRamp(_ ramp: Ramp, for fan: Int?) {
        guard ramp.isValid else { return }
        if let fan {
            guard (0..<Int(PDMaxFans)).contains(fan) else { return }
            configuration.individual[fan] = ramp
        } else {
            configuration.shared = ramp
        }
    }

    static func temperatures(from sensors: [Sensor]) -> [String: Double] {
        sensors.reduce(into: [:]) { temperatures, reading in
            guard reading.category == .temperature, (-20...150).contains(reading.value) else { return }
            temperatures[reading.name] = max(reading.value, temperatures[reading.name] ?? reading.value)
        }
    }

    func temperature(in readings: [String: Double]) -> Double? {
        if let sensor { return readings[sensor] }
        return readings.values.max()
    }

    func demand(for fan: FanReading, at temperature: Double?) -> Demand {
        guard let temperature, temperature.isFinite else { return .unavailable }
        guard ramp(for: synced ? nil : fan.id).fraction(at: temperature) > 0 else { return .system }
        guard fan.firmwareMode == .automatic || fan.firmwareMode == .system,
              let systemTarget = fan.targetRPM, let minimum = fan.minimumRPM,
              let maximum = fan.maximumRPM,
              let requested = requestedFloor(for: fan.id, baseline: minimum, maximum: maximum, at: temperature),
              (0...maximum).contains(systemTarget) else { return .unavailable }
        return Double(requested) > systemTarget ? .raiseFloor(requested) : .system
    }

    func requestedFloor(for fan: Int, baseline: Double, maximum: Double, at temperature: Double) -> Int? {
        guard temperature.isFinite, baseline >= 0, maximum <= 30_000, maximum > baseline else { return nil }
        let fraction = ramp(for: synced ? nil : fan).fraction(at: temperature)
        guard fraction > 0 else { return nil }
        return min(Int(maximum.rounded(.down)), Int((baseline + (maximum - baseline) * fraction).rounded(.up)))
    }
}

struct FanCurveSettings: View {
    let sensors: [Sensor]
    let fans: [FanReading]?
    var isPreview = true
    @AppStorage(FanCurve.defaultsKey) private var curve = FanCurve()
    @AppStorage(SensorPreferences.temperatureUnitKey) private var temperatureUnit = TemperatureUnit.celsius
    @State private var editedFan: Int?
    @State private var selectedPoint = 1
    @State private var draft: (fan: Int?, ramp: FanCurve.Ramp)?

    var body: some View {
        let readings = FanCurve.temperatures(from: sensors)
        let temperature = curve.temperature(in: readings)
        let availableFans = fans ?? []
        let selectedFan = curve.synced ? nil : availableFans.first { $0.id == editedFan }?.id ?? availableFans.first?.id
        let ramp = draft.flatMap { $0.fan == selectedFan ? $0.ramp : nil } ?? curve.ramp(for: selectedFan)
        VStack(alignment: .leading, spacing: 8) {
            if availableFans.count > 1 {
                Toggle("Use the same curve for all fans", isOn: $curve.synced)
                if !curve.synced {
                    Picker("Edit curve for", selection: Binding(get: { selectedFan }, set: { editedFan = $0 })) {
                        ForEach(availableFans) { Text($0.name).tag(Optional($0.id)) }
                    }
                }
            }
            Picker("Temperature source", selection: $curve.sensor) {
                Text("Hottest available sensor").tag(String?.none)
                ForEach(readings.keys.sorted(), id: \.self) { name in
                    Text(name).tag(Optional(name))
                }
                if let sensor = curve.sensor, readings[sensor] == nil {
                    Text("\(sensor) (unavailable)").tag(Optional(sensor))
                }
            }
            chart(ramp, temperature: temperature, fan: selectedFan)
                .id(selectedFan)
            pointControls(ramp, fan: selectedFan)
            Text(temperature.map { "Current temperature \(temperatureUnit.text($0, decimals: 1))" }
                 ?? "Temperature reading unavailable")
                .foregroundStyle(.secondary)
            ForEach(availableFans) { fan in
                LabeledContent(fan.name, value: demandLabel(curve.demand(for: fan, at: temperature)))
            }
            HStack {
                if isPreview {
                    Text("Preview only. macOS controls the fans.").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Reset curve") {
                    curve.setRamp(FanCurve.Ramp(), for: selectedFan)
                    selectedPoint = 1
                }
            }
        }
        .onChange(of: selectedFan) { _ in
            draft = nil
            selectedPoint = 1
        }
    }

    private func pointControls(_ ramp: FanCurve.Ramp, fan: Int?) -> some View {
        let points = ramp.controlPoints
        let index = min(selectedPoint, points.count - 1)
        let point = points[index]
        let bounds = ramp.temperatureBounds(for: index)
        return VStack(alignment: .leading, spacing: 6) {
            Picker("Control point", selection: Binding(get: { index }, set: { selectedPoint = $0 })) {
                ForEach(points.indices, id: \.self) { index in
                    let point = points[index]
                    Text("\(temperatureUnit.text(Double(point.temperature))), \(point.speed)%").tag(index)
                }
            }
            Stepper("Temperature \(temperatureUnit.text(Double(point.temperature)))", value: Binding(
                get: { point.temperature },
                set: { commitPoint(index, temperature: $0, speed: point.speed, fan: fan) }
            ), in: bounds)
            .disabled(bounds.lowerBound == bounds.upperBound)
            Stepper("Fan speed \(point.speed)%", value: Binding(
                get: { point.speed },
                set: { commitPoint(index, temperature: point.temperature, speed: $0, fan: fan) }
            ), in: FanCurve.Ramp.speedRange)
            .disabled(index == points.count - 1)
            HStack {
                Button("Add point") {
                    var updated = ramp
                    if let temperature = ramp.largestGapMidpoint, let inserted = updated.insert(at: Double(temperature)) {
                        selectedPoint = inserted
                        curve.setRamp(updated, for: fan)
                    }
                }
                .disabled(ramp.largestGapMidpoint == nil)
                Button("Remove point") {
                    var updated = ramp
                    updated.remove(index)
                    selectedPoint = index - 1
                    curve.setRamp(updated, for: fan)
                }
                .disabled(!ramp.canRemove(index))
            }
        }
    }

    private func commitPoint(_ index: Int, temperature: Int, speed: Int, fan: Int?) {
        var updated = curve.ramp(for: fan)
        updated.move(index, temperature: Double(temperature), speed: Double(speed))
        curve.setRamp(updated, for: fan)
    }

    private func chart(_ ramp: FanCurve.Ramp, temperature: Double?, fan: Int?) -> some View {
        let range = FanCurve.Ramp.temperatureRange
        let points = ramp.controlPoints
        return Chart {
            ForEach(points.indices, id: \.self) { index in
                let point = points[index]
                LineMark(x: .value("Temperature", point.temperature), y: .value("Curve percentage", point.speed))
                    .foregroundStyle(Color.teal)
                PointMark(x: .value("Temperature", point.temperature), y: .value("Curve percentage", point.speed))
                    .symbolSize(index == selectedPoint ? 100 : 42)
                    .foregroundStyle(Color.teal)
            }
            if let temperature, (Double(range.lowerBound)...Double(range.upperBound)).contains(temperature) {
                PointMark(x: .value("Temperature", temperature),
                          y: .value("Curve percentage", ramp.fraction(at: temperature) * 100))
                    .symbolSize(38)
                    .foregroundStyle(Color.orange)
                    .accessibilityLabel("Current temperature")
            }
        }
        .chartXScale(domain: range, range: .plotDimension(padding: 0))
        .chartYScale(domain: FanCurve.Ramp.speedRange, range: .plotDimension(padding: 0))
        .chartXAxis {
            AxisMarks(values: [20, 40, 60, 80, 100]) { tick in
                AxisGridLine()
                if let value = tick.as(Int.self) {
                    AxisValueLabel { Text(temperatureUnit.text(Double(value))) }
                }
            }
        }
        .chartYAxis {
            AxisMarks(values: [0, 50, 100]) { tick in
                AxisGridLine()
                if let value = tick.as(Int.self) { AxisValueLabel { Text("\(value)%") } }
            }
        }
        .chartOverlay { proxy in
            GeometryReader { geometry in
                if let plot = proxy.plotBounds(in: geometry), plot.width > 0, plot.height > 0 {
                    let padding = FanCurvePlotView.hitRadius
                    FanCurvePlotEditor(ramp: ramp, selectedPoint: selectedPoint, select: { selectedPoint = $0 },
                                       preview: { updated in draft = updated.map { (fan, $0) } }, commit: { updated in
                        curve.setRamp(updated, for: fan)
                        draft = nil
                    })
                    .frame(width: plot.width + padding * 2, height: plot.height + padding * 2)
                    .position(x: plot.midX, y: plot.midY)
                }
            }
            .accessibilityHidden(true)
        }
        .frame(height: 132)
        .accessibilityLabel("Fan speed curve")
    }

    private func demandLabel(_ demand: FanCurve.Demand) -> String {
        switch demand {
        case .system: "System target"
        case .raiseFloor(let rpm): "\(rpm.formatted()) rpm requested"
        case .unavailable: "Preview unavailable"
        }
    }
}

private struct FanCurvePlotEditor: NSViewRepresentable {
    let ramp: FanCurve.Ramp
    let selectedPoint: Int
    let select: (Int) -> Void
    let preview: (FanCurve.Ramp?) -> Void
    let commit: (FanCurve.Ramp) -> Void

    func makeNSView(context: Context) -> FanCurvePlotView { FanCurvePlotView() }

    func updateNSView(_ view: FanCurvePlotView, context: Context) {
        view.configure(ramp: ramp, selectedPoint: selectedPoint, select: select, preview: preview, commit: commit)
    }
}

final class FanCurvePlotView: NSView {
    static let hitRadius: CGFloat = 10
    private typealias Ramp = FanCurve.Ramp

    private var ramp = Ramp()
    private var selectedPoint = 1
    private var select: (Int) -> Void = { _ in }
    private var preview: (Ramp?) -> Void = { _ in }
    private var commit: (Ramp) -> Void = { _ in }
    private var drag: (origin: NSPoint, index: Int, initial: Ramp, draft: Ramp)?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    private var plot: CGRect { bounds.insetBy(dx: Self.hitRadius, dy: Self.hitRadius) }

    func configure(ramp: FanCurve.Ramp, selectedPoint: Int, select: @escaping (Int) -> Void,
                   preview: @escaping (FanCurve.Ramp?) -> Void, commit: @escaping (FanCurve.Ramp) -> Void) {
        self.ramp = ramp
        self.selectedPoint = selectedPoint
        self.select = select
        self.preview = preview
        self.commit = commit
    }

    override func mouseDown(with event: NSEvent) {
        guard plot.width > 0, plot.height > 0 else { return }
        let location = convert(event.locationInWindow, from: nil)
        window?.makeFirstResponder(self)
        var draft = ramp
        let index: Int
        if let hit = hitIndex(at: location) {
            if event.clickCount > 1, ramp.canRemove(hit) {
                removePoint(hit)
                return
            }
            index = hit
        } else {
            let range = Ramp.temperatureRange
            let temperature = Double(range.lowerBound) + Double((location.x - plot.minX) / plot.width)
                * Double(range.upperBound - range.lowerBound)
            guard plot.contains(location), let inserted = draft.insert(at: temperature) else { return }
            index = inserted
        }
        selectedPoint = index
        select(index)
        drag = (location, index, draft, draft)
        if draft != ramp { preview(draft) }
    }

    override func mouseDragged(with event: NSEvent) {
        guard var drag, plot.width > 0, plot.height > 0 else { return }
        let location = convert(event.locationInWindow, from: nil)
        let point = drag.initial.controlPoints[drag.index]
        let range = Ramp.temperatureRange
        let temperature = Double(point.temperature) + Double((location.x - drag.origin.x) / plot.width)
            * Double(range.upperBound - range.lowerBound)
        let speed = Double(point.speed) - Double((location.y - drag.origin.y) / plot.height) * 100
        drag.draft.move(drag.index, temperature: temperature, speed: speed)
        self.drag = drag
        preview(drag.draft)
    }

    override func mouseUp(with event: NSEvent) {
        guard let drag else { return }
        self.drag = nil
        commit(drag.draft)
    }

    override func cancelOperation(_ sender: Any?) {
        guard drag != nil else {
            super.cancelOperation(sender)
            return
        }
        drag = nil
        preview(nil)
    }

    override func keyDown(with event: NSEvent) {
        if drag == nil, event.keyCode == 51 || event.keyCode == 117, ramp.canRemove(selectedPoint) {
            removePoint(selectedPoint)
        } else {
            super.keyDown(with: event)
        }
    }

    private func removePoint(_ index: Int) {
        var updated = ramp
        updated.remove(index)
        selectedPoint = index - 1
        select(selectedPoint)
        commit(updated)
    }

    private func hitIndex(at location: NSPoint) -> Int? {
        let range = Ramp.temperatureRange
        let distances = ramp.controlPoints.map { point in
            let fraction = CGFloat(point.temperature - range.lowerBound) / CGFloat(range.upperBound - range.lowerBound)
            let x = plot.minX + fraction * plot.width
            let y = plot.maxY - CGFloat(point.speed) / 100 * plot.height
            return hypot(location.x - x, location.y - y)
        }
        guard let index = distances.indices.min(by: { distances[$0] < distances[$1] }),
              distances[index] <= Self.hitRadius else { return nil }
        return index
    }
}
