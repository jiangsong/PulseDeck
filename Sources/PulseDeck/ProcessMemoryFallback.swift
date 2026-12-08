import Foundation
import Telemetry

final class ProcessMemoryFallback {
    private struct Reading {
        let start: UInt64
        let bytes: UInt64
    }

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "PulseDeck.process-memory", qos: .utility)
    private let pendingRead = DispatchGroup()
    private let refreshInterval: TimeInterval = 30
    private var refreshing = false
    private var requestedAt = -Double.infinity
    private var sampledAt = -Double.infinity
    private var readings: [Int32: Reading] = [:]

    func sample(_ entries: some Collection<PDProcess>) -> [Int32: UInt64] {
        let candidates = entries.filter { $0.hasUsage == 0 && $0.wallStartUS > 0 }
        guard !candidates.isEmpty else { return [:] }
        let now = ProcessInfo.processInfo.systemUptime
        return lock.withLock {
            if !refreshing && now - requestedAt >= refreshInterval {
                let starts = Dictionary(uniqueKeysWithValues: candidates.map { ($0.pid, $0.wallStartUS) })
                requestedAt = now
                refreshing = true
                // top walks the process table. Keep it off the main telemetry queue.
                pendingRead.enter()
                queue.async { [self] in
                    defer { pendingRead.leave() }
                    refresh(starts: starts)
                }
            }
            guard now - sampledAt <= 2 * refreshInterval else { return [:] }
            var matches: [Int32: UInt64] = [:]
            for entry in candidates {
                guard let reading = readings[entry.pid], reading.start == entry.wallStartUS else { continue }
                matches[entry.pid] = reading.bytes
            }
            return matches
        }
    }

    func waitForPendingRead(until deadline: DispatchTime) {
        _ = pendingRead.wait(timeout: deadline)
    }

    private func refresh(starts: [Int32: UInt64]) {
        let startedAt = ProcessInfo.processInfo.systemUptime
        let arguments = ["LC_ALL=C", "/usr/bin/top", "-l", "1", "-F", "-R", "-stats", "pid,mem"]
        let output = SupplementalReader.run("/usr/bin/env", arguments)
        var current: [Int32: Reading] = [:]
        if let output {
            for (pid, bytes) in Self.parseFootprints(String(decoding: output, as: UTF8.self)) {
                guard let start = starts[pid], pd_process_wall_start(pid) == start else { continue }
                current[pid] = Reading(start: start, bytes: bytes)
            }
        }
        lock.withLock {
            if output != nil {
                sampledAt = startedAt
                readings = current
            }
            refreshing = false
        }
    }

    static func parseFootprints(_ output: String) -> [Int32: UInt64] {
        let units = Array("BKMGTPE")
        var footprints: [Int32: UInt64] = [:]
        var reachedHeader = false
        for line in output.split(whereSeparator: \.isNewline) {
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count == 2 else { continue }
            guard reachedHeader else {
                reachedHeader = fields[0] == "PID" && fields[1] == "MEM"
                continue
            }
            // The translated system tool can append an asterisk to a PID.
            let pidField = fields[0].last == "*" ? fields[0].dropLast() : fields[0]
            let footprint = fields[1]
            guard let pid = Int32(pidField), pid > 0,
                  let unit = footprint.last, let power = units.firstIndex(of: unit),
                  let amount = UInt64(footprint.dropLast()), amount > 0 else { continue }
            let (bytes, overflow) = amount.multipliedReportingOverflow(by: 1 << (10 * power))
            if !overflow { footprints[pid] = bytes }
        }
        return footprints
    }
}
