import Darwin
import Foundation
import Telemetry

final class FanFloorSession {
    enum Error: Swift.Error {
        case journalInUse, invalidJournal, recoveryRequired
    }

    struct Hardware {
        var read: (Int) -> Double?
        var compare: (Int, Double, Double) -> PDFanFloorResult

        static var smc: Self {
            Self(read: { id in
                var fans = Array(repeating: PDFanReading(), count: Int(PDMaxFans))
                var count: Int32 = -1
                _ = pd_smc_sensors(nil, 0, &fans, &count)
                guard id >= 0, id < count else { return nil }
                return fans[id].minimumRPM
            }, compare: { id, before, after in
                pd_smc_compare_fan_floor(Int32(id), before, after)
            })
        }
    }

    private struct Change: Codable {
        let baseline: Double
        var lastApplied: Double
        var pending: Double?

        var isValid: Bool {
            FanFloorSession.validRPM(baseline) && FanFloorSession.validRPM(lastApplied) &&
                lastApplied >= baseline && (pending.map { FanFloorSession.validRPM($0) && $0 >= baseline } ?? true)
        }
    }

    private let journal: URL
    private let lock: Int32
    private let hardware: Hardware
    private var changes: [Int: Change]
    private var needsRecovery: Bool
    private let mutex = NSLock()

    // The service owns this directory and retains it across launches.
    init(directory: URL, hardware: Hardware = .smc) throws {
        let journal = directory.appendingPathComponent("fan-floors.json")
        let lockURL = directory.appendingPathComponent("fan-floors.lock")
        let descriptor = open(lockURL.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            let failure = errno
            close(descriptor)
            if failure == EWOULDBLOCK { throw Error.journalInUse }
            throw POSIXError(POSIXErrorCode(rawValue: failure) ?? .EIO)
        }

        do {
            let saved = try Self.load(journal)
            self.journal = journal
            self.lock = descriptor
            self.hardware = hardware
            self.changes = saved
            self.needsRecovery = !saved.isEmpty
        } catch {
            close(descriptor)
            throw error
        }
    }

    deinit { close(lock) }

    /// Raises the floor above its starting value, or restores that starting value.
    func setFloor(_ rpm: Double, fan: Int) throws -> PDFanFloorResult {
        try setFloor(fan: fan) { _ in rpm }
    }

    /// Computes the desired floor from the original value. A nil request releases the fan.
    func setFloor(fan: Int, requested: (Double) -> Double?) throws -> PDFanFloorResult {
        mutex.lock()
        defer { mutex.unlock() }

        guard !needsRecovery, changes[fan]?.pending == nil else { throw Error.recoveryRequired }
        guard (0..<Int(PDMaxFans)).contains(fan) else { return PDFanFloorUnavailable }
        let previous = changes[fan]
        guard let baseline = previous?.baseline ?? hardware.read(fan), Self.validRPM(baseline) else {
            return PDFanFloorUnavailable
        }
        guard let rpm = requested(baseline) else {
            if previous == nil { return PDFanFloorUnchanged }
            return try restoreFloor(fan) ? PDFanFloorApplied : PDFanFloorUnverified
        }
        guard rpm >= baseline, Self.validRPM(rpm) else { return PDFanFloorUnavailable }
        var change = previous ?? Change(baseline: baseline, lastApplied: baseline)
        if rpm == change.lastApplied { return hardware.compare(fan, rpm, rpm) }
        // A durable pre-write record covers interruption before or after the hardware call.
        change.pending = rpm
        try save(change, fan: fan)
        let result = hardware.compare(fan, change.lastApplied, rpm)
        switch result {
        case PDFanFloorApplied, PDFanFloorUnchanged:
            change.lastApplied = rpm
            change.pending = nil
            try save(rpm == baseline ? nil : change, fan: fan)
        case PDFanFloorUnavailable, PDFanFloorRejected, PDFanFloorConflict:
            try save(previous, fan: fan)
        default:
            // The write may have reached the SMC. Keep both possibilities for recovery.
            break
        }
        return result
    }

    /// Restores owned floors. Returns fans whose current state could not be verified.
    func restore(except retained: Set<Int> = []) throws -> [Int] {
        mutex.lock()
        defer { mutex.unlock() }

        var unresolved: [Int] = []
        for fan in changes.keys.sorted() where !retained.contains(fan) {
            if try !restoreFloor(fan) {
                unresolved.append(fan)
            }
        }
        if retained.isEmpty { needsRecovery = !unresolved.isEmpty }
        return unresolved
    }

    func restore(fan: Int) throws -> Bool {
        mutex.lock()
        defer { mutex.unlock() }
        guard try restoreFloor(fan) else { return false }
        if changes.isEmpty { needsRecovery = false }
        return true
    }

    private func restoreFloor(_ fan: Int) throws -> Bool {
        guard let change = changes[fan] else { return true }
        guard let current = hardware.read(fan), Self.validRPM(current) else { return false }
        if current != change.baseline && (current == change.lastApplied || current == change.pending) {
            let result = hardware.compare(fan, current, change.baseline)
            guard result == PDFanFloorApplied || result == PDFanFloorUnchanged else { return false }
        }
        // The original floor is restored, or an unrelated writer owns the current value.
        try save(nil, fan: fan)
        return true
    }

    private static func validRPM(_ rpm: Double) -> Bool {
        (0...30_000).contains(rpm) && Double(Float(rpm)) == rpm
    }

    private static func load(_ url: URL) throws -> [Int: Change] {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return [:]
        }
        let saved = try JSONDecoder().decode([Int: Change].self, from: data)
        guard saved.allSatisfy({ (0..<Int(PDMaxFans)).contains($0.key) && $0.value.isValid }) else {
            throw Error.invalidJournal
        }
        return saved
    }

    private func save(_ change: Change?, fan: Int) throws {
        var next = changes
        next[fan] = change
        try JSONEncoder().encode(next).write(to: journal, options: .atomic)
        changes = next
    }
}
