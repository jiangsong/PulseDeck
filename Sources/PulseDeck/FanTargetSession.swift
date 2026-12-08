import Darwin
import Foundation
import Telemetry

// Only the serialized fan runtime calls this session.
final class FanTargetSession: FanSpeedSession {
    struct Hardware {
        var read: (Int) -> PDFanTargetState?
        var mode: (Int) -> Int
        var acquire: (Int, Double) -> PDFanFloorResult
        var restore: (Int, Int) -> PDFanFloorResult
        var compareRPM: (Int, Double, Double) -> PDFanFloorResult
        var thermalState: () -> ProcessInfo.ThermalState

        static var smc: Self {
            Self(read: { fan in
                var state = PDFanTargetState()
                return pd_smc_read_fan_target(Int32(fan), &state) ? state : nil
            }, mode: { Int(pd_smc_read_fan_target_mode(Int32($0))) },
            acquire: { pd_smc_acquire_fan_target(Int32($0), $1) },
            restore: { pd_smc_restore_fan_target_mode(Int32($0), Int32($1)) },
            compareRPM: { pd_smc_compare_fan_target_rpm(Int32($0), $1, $2) },
            thermalState: { ProcessInfo.processInfo.thermalState })
        }
    }

    private struct Applied {
        let baseline: Double
        let rpm: Double
    }

    private let journal: URL
    private let lock: Int32
    private let hardware: Hardware
    private var owned: Set<Int>
    private var applied: [Int: Applied] = [:]

    var permitsOwnedManualMode: Bool { true }

    init(directory: URL, hardware: Hardware = .smc) throws {
        self.journal = directory.appendingPathComponent("fan-targets.json")
        self.hardware = hardware
        let lockURL = directory.appendingPathComponent("fan-targets.lock")
        let descriptor = open(lockURL.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            let failure = errno
            close(descriptor)
            if failure == EWOULDBLOCK { throw FanFloorSession.Error.journalInUse }
            throw POSIXError(POSIXErrorCode(rawValue: failure) ?? .EIO)
        }
        do {
            self.owned = try Self.load(journal)
        } catch {
            close(descriptor)
            throw error
        }
        self.lock = descriptor
    }

    deinit { close(lock) }

    func adjust(fan: Int, requested: (Double) -> Double?) throws -> PDFanFloorResult {
        guard (0..<Int(PDMaxFans)).contains(fan) else { return PDFanFloorUnavailable }
        guard owned.count == applied.count else { throw FanFloorSession.Error.recoveryRequired }
        guard hardware.thermalState() == .nominal, let state = hardware.read(fan) else {
            return PDFanFloorUnavailable
        }
        if let previous = applied[fan] {
            guard state.mode == 1 && state.targetRPM == previous.rpm else { return PDFanFloorConflict }
            guard let rpm = requested(previous.baseline), rpm >= previous.rpm else {
                // Give firmware a sampling interval in automatic mode before requesting a lower target.
                return try restore(fan: fan) ? PDFanFloorApplied : PDFanFloorUnverified
            }
            guard Self.valid(rpm, minimum: state.minimumRPM, maximum: state.maximumRPM) else {
                return PDFanFloorUnavailable
            }
            // A verified target needs no write. Tachometer readings can overshoot a steady target.
            if rpm == previous.rpm { return PDFanFloorUnchanged }
            guard Self.valid(state.actualRPM, minimum: 0, maximum: rpm) else { return PDFanFloorUnavailable }
            return write(rpm, fan: fan, expected: state.targetRPM, baseline: previous.baseline)
        }

        guard state.mode == 0 else { return PDFanFloorConflict }
        guard Self.valid(state.actualRPM, minimum: 0, maximum: state.maximumRPM) else {
            return PDFanFloorUnavailable
        }
        let baseline = max(state.actualRPM, state.minimumRPM, state.targetRPM)
        guard let rpm = requested(baseline) else { return PDFanFloorUnchanged }
        guard Self.valid(rpm, minimum: baseline, maximum: state.maximumRPM) else {
            return PDFanFloorUnavailable
        }

        // Persist the automatic-mode obligation before issuing a write of uncertain outcome.
        try save(owned.union([fan]))
        let acquired = hardware.acquire(fan, rpm)
        if acquired == PDFanFloorUnavailable || acquired == PDFanFloorConflict {
            try save(owned.subtracting([fan]))
            return acquired
        }
        guard acquired == PDFanFloorApplied, hardware.thermalState() == .nominal,
              let manual = hardware.read(fan), manual.mode == 1,
              Self.valid(manual.actualRPM, minimum: 0, maximum: rpm),
              Self.valid(manual.targetRPM, minimum: 0, maximum: rpm),
              Self.valid(rpm, minimum: manual.minimumRPM, maximum: manual.maximumRPM) else {
            return PDFanFloorUnverified
        }
        return write(rpm, fan: fan, expected: manual.targetRPM, baseline: baseline)
    }

    func restore(except retained: Set<Int>) throws -> [Int] {
        var unresolved: [Int] = []
        for fan in owned.subtracting(retained).sorted() {
            if try !restore(fan: fan) { unresolved.append(fan) }
        }
        return unresolved
    }

    private func write(_ rpm: Double, fan: Int, expected: Double, baseline: Double) -> PDFanFloorResult {
        guard hardware.thermalState() == .nominal else { return PDFanFloorUnavailable }
        let result = hardware.compareRPM(fan, expected, rpm)
        if result == PDFanFloorApplied || result == PDFanFloorUnchanged {
            applied[fan] = Applied(baseline: baseline, rpm: rpm)
        } else {
            applied.removeValue(forKey: fan)
        }
        return hardware.thermalState() == .nominal ? result : PDFanFloorUnverified
    }

    private func restore(fan: Int) throws -> Bool {
        let mode = hardware.mode(fan)
        guard mode == 0 || mode == 1 else { return false }
        let result = hardware.restore(fan, mode)
        guard result == PDFanFloorApplied else { return false }
        try save(owned.subtracting([fan]))
        applied.removeValue(forKey: fan)
        return true
    }

    private static func valid(_ rpm: Double, minimum: Double, maximum: Double) -> Bool {
        minimum >= 0 && maximum <= 30_000 && rpm >= minimum && rpm <= maximum && Double(Float(rpm)) == rpm
    }

    private static func load(_ journal: URL) throws -> Set<Int> {
        let data: Data
        do {
            data = try Data(contentsOf: journal)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return []
        }
        let saved = try JSONDecoder().decode(Set<Int>.self, from: data)
        guard saved.allSatisfy({ (0..<Int(PDMaxFans)).contains($0) }) else {
            throw FanFloorSession.Error.invalidJournal
        }
        return saved
    }

    private func save(_ next: Set<Int>) throws {
        try JSONEncoder().encode(next.sorted()).write(to: journal, options: .atomic)
        owned = next
    }
}
