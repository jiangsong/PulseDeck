import Telemetry

protocol FanSpeedSession {
    var permitsOwnedManualMode: Bool { get }
    func adjust(fan: Int, requested: (Double) -> Double?) throws -> PDFanFloorResult
    func restore(except retained: Set<Int>) throws -> [Int]
}

extension FanFloorSession: FanSpeedSession {
    var permitsOwnedManualMode: Bool { false }

    func adjust(fan: Int, requested: (Double) -> Double?) throws -> PDFanFloorResult {
        try setFloor(fan: fan, requested: requested)
    }
}

struct FanControl {
    enum Mode {
        case system
        case manual([Int: Int])
        case curve(FanCurve)
    }

    struct Update {
        var floors: [Int: PDFanFloorResult] = [:]
        var unresolvedRestores: [Int] = []
    }

    let session: any FanSpeedSession

    func apply(_ mode: Mode, fans: [FanReading]?, sensors: [Sensor]) throws -> Update {
        let available = (fans ?? []).filter { fan in
            guard let maximum = fan.maximumRPM else { return false }
            return (1...Double(UInt16.max) / 4).contains(maximum)
        }

        switch mode {
        case .system:
            return Update(unresolvedRestores: try session.restore(except: []))
        case .manual(let requests):
            return try apply(to: available.filter { requests[$0.id] != nil }) { fan, baseline in
                guard let maximum = fan.maximumRPM, let rpm = requests[fan.id] else { return nil }
                let bounded = min(maximum.rounded(.down), Double(rpm))
                return bounded > baseline ? bounded : nil
            }
        case .curve(let curve):
            guard let temperature = curve.temperature(in: FanCurve.temperatures(from: sensors)) else {
                return Update(unresolvedRestores: try session.restore(except: []))
            }
            return try apply(to: available) { fan, baseline in
                guard let maximum = fan.maximumRPM,
                      let rpm = curve.requestedFloor(for: fan.id, baseline: baseline, maximum: maximum, at: temperature),
                      Double(rpm) > baseline else { return nil }
                return Double(rpm)
            }
        }
    }

    private func apply(to fans: [FanReading], request: (FanReading, Double) -> Double?) throws -> Update {
        var update = Update(unresolvedRestores: try session.restore(except: Set(fans.map(\.id))))
        for fan in fans {
            let result = try session.adjust(fan: fan.id) { request(fan, $0) }
            update.floors[fan.id] = result
        }
        return update
    }
}
