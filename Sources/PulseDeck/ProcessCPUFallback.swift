import Foundation
import Telemetry

func withProcessSnapshot<Result>(_ body: (UnsafeBufferPointer<PDProcess>) -> Result) -> Result {
    var rows: UnsafeMutablePointer<PDProcess>?
    let count = pd_copy_processes(&rows)
    defer { free(rows) }
    return body(UnsafeBufferPointer(start: rows, count: count))
}

struct ProcessCPUFallback {
    private struct Counter {
        let start: UInt64
        let centiseconds: UInt64
    }

    private var previous: [Int32: Counter] = [:]
    private var sampledAt: TimeInterval?

    mutating func sample(_ entries: some Collection<PDProcess>) -> [Int32: Double] {
        var identities: [Int32: UInt64] = [:]
        for entry in entries where entry.hasUsage == 0 && entry.wallStartUS != 0 {
            identities[entry.pid] = entry.wallStartUS
        }
        let totals = Self.readTotals(for: identities.keys.sorted())
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = sampledAt.map { now - $0 } ?? 0
        var current: [Int32: Counter] = [:]
        var rates: [Int32: Double] = [:]
        for (pid, total) in totals {
            // Check the identity again after ps so PID reuse cannot transfer a baseline.
            guard let start = identities[pid], pd_process_wall_start(pid) == start else { continue }
            current[pid] = Counter(start: start, centiseconds: total)
            if let prior = previous[pid], prior.start == start,
               let perSecond = rate(total, prior.centiseconds, elapsed) {
                rates[pid] = perSecond / 100
            }
        }
        previous = current
        sampledAt = now
        return rates
    }

    private static func readTotals(for pids: [Int32]) -> [Int32: UInt64] {
        guard !pids.isEmpty else { return [:] }
        // macOS exposes cumulative CPU time through ps even when libproc denies rusage.
        let command = Process()
        let output = Pipe()
        command.executableURL = URL(fileURLWithPath: "/bin/ps")
        command.arguments = ["-p", pids.map(String.init).joined(separator: ","), "-o", "pid=,time="]
        command.environment = ["LC_ALL": "C"]
        command.standardOutput = output
        command.standardError = FileHandle.nullDevice
        do {
            try command.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            command.waitUntilExit()
            guard command.terminationStatus == 0 else { return [:] }
            return parseTotals(String(decoding: data, as: UTF8.self))
        } catch {
            return [:]
        }
    }

    static func parseTotals(_ output: String) -> [Int32: UInt64] {
        var totals: [Int32: UInt64] = [:]
        for line in output.split(whereSeparator: \.isNewline) {
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count == 2, let pid = Int32(fields[0]), pid > 0 else { continue }
            let time = fields[1].split(separator: ":", omittingEmptySubsequences: false)
            guard time.count == 2, let minutes = UInt64(time[0]),
                  minutes <= (UInt64.max - 5999) / 6000 else { continue }
            let seconds = time[1].split(separator: ".", omittingEmptySubsequences: false)
            guard seconds.count == 2, seconds[0].count == 2, seconds[1].count == 2,
                  let wholeSeconds = UInt64(seconds[0]), wholeSeconds < 60,
                  let fraction = UInt64(seconds[1]) else { continue }
            totals[pid] = minutes * 6000 + wholeSeconds * 100 + fraction
        }
        return totals
    }
}
