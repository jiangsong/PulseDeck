import Foundation
import OSLog
import SQLite3

final class HistoryDisk {
    static let defaultDirectory = URL.applicationSupportDirectory.appendingPathComponent("PulseDeck", isDirectory: true)
    private enum Tier: Int32, CaseIterable {
        case recent = 0, coarse = 1, daily = 2
    }

    private typealias Archive = [Int: [HistoryPoint]]
    private let directory: URL
    private let queue = DispatchQueue(label: "PulseDeck.history")
    private let logger = Logger(subsystem: "local.pulsedeck.monitor", category: "history")
    private var database: HistoryDatabase?
    private var pending: [Tier: [Date: HistoryPoint]] = [:]
    private var retryBoundary: Date?

    init(directory: URL) {
        self.directory = directory
    }

    private var recentURL: URL { directory.appendingPathComponent("history.json") }
    private var archiveURL: URL { directory.appendingPathComponent("history-5m", isDirectory: true) }
    private var dailyArchiveURL: URL { directory.appendingPathComponent("history-144s", isDirectory: true) }
    private var storeDirectory: URL { directory.appendingPathComponent("history-store", isDirectory: true) }
    private var resetMarker: URL { directory.appendingPathComponent("history-reset-pending") }

    var hasStoredHistory: Bool {
        [recentURL, archiveURL, dailyArchiveURL, storeDirectory, resetMarker]
            .contains { FileManager.default.fileExists(atPath: $0.path) }
    }

    func load(now: Date) -> HistoryTimeline {
        queue.sync {
            guard finishResetIfNeeded() else { return HistoryTimeline(now: now) }
            do {
                let store = try open(now: now)
                let rows = try store.read(endingAt: now)
                return HistoryTimeline(recent: rows.recent, archive: rows.coarse, dailyArchive: rows.daily, now: now)
            } catch {
                logger.error("Could not load history database: \(error.localizedDescription, privacy: .public)")
                guard let rows = try? legacyRows(now: now, strict: false) else { return HistoryTimeline(now: now) }
                return HistoryTimeline(recent: rows.recent, archive: rows.coarse, dailyArchive: rows.daily, now: now)
            }
        }
    }

    @discardableResult
    func reset() throws -> Bool {
        try queue.sync {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            // Commit the reset first so reopening cannot restore any of the legacy history.
            try Data().write(to: resetMarker, options: .atomic)
            pending.removeAll()
            retryBoundary = nil
            return finishResetIfNeeded()
        }
    }

    func save(recent: [HistoryPoint], changedDays: [Int: [HistoryPoint]],
              changedDailySummaries: [Int: [HistoryPoint]] = [:], now: Date,
              replacingRecentFrom boundary: Date = .distantPast) {
        queue.async {
            self.merge(changedDays, into: .coarse)
            self.merge(changedDailySummaries, into: .daily)
            let boundary = min(self.retryBoundary ?? boundary, boundary)
            self.retryBoundary = boundary
            guard self.finishResetIfNeeded() else { return }
            do {
                let store = try self.open(now: now)
                try store.transaction {
                    try store.trimRecent(keepingFrom: recent.first?.date, replacingFrom: boundary)
                    try store.write(recent.lazy.filter { $0.date >= boundary }, tier: .recent)
                    let coarseCutoff = HistoryTimeline.day(for: now.addingTimeInterval(-HistoryRange.month.seconds))
                    let dailyCutoff = HistoryTimeline.dailyArchiveCutoff(now)
                    try self.flush(.coarse, cutoff: coarseCutoff, to: store)
                    try self.flush(.daily, cutoff: dailyCutoff, to: store)
                }
                self.pending.removeAll(keepingCapacity: true)
                self.retryBoundary = nil
            } catch {
                self.logger.error("Could not save history database: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func merge(_ archive: Archive, into tier: Tier) {
        for points in archive.values {
            for point in points {
                pending[tier, default: [:]][point.date] = point
            }
        }
    }

    private func flush(_ tier: Tier, cutoff: Int, to store: HistoryDatabase) throws {
        try store.trim(tier, beforeDay: cutoff)
        if let points = pending[tier] {
            try store.write(points.values.lazy.filter { HistoryTimeline.day(for: $0.date) >= cutoff }, tier: tier)
        }
    }

    private func open(now: Date) throws -> HistoryDatabase {
        if let database { return database }
        try FileManager.default.createDirectory(at: storeDirectory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        excludeFromBackup(storeDirectory)
        let store = try HistoryDatabase(url: storeDirectory.appendingPathComponent("history.sqlite3"))
        if try store.version() == 0 {
            try store.transaction {
                guard try store.version() == 0 else { return }
                let rows = try legacyRows(now: now, strict: true)
                try store.execute("""
                    CREATE TABLE IF NOT EXISTS sample (
                        tier INTEGER NOT NULL,
                        stamp REAL NOT NULL,
                        payload BLOB NOT NULL,
                        PRIMARY KEY (tier, stamp)
                    ) WITHOUT ROWID
                    """)
                try store.write(rows.recent, tier: .recent)
                try store.write(rows.coarse.values.joined(), tier: .coarse)
                try store.write(rows.daily.values.joined(), tier: .daily)
                try store.execute("PRAGMA user_version = 1")
            }
        }
        guard try store.version() == 1 else { throw HistoryDatabase.Failure.unsupportedVersion }
        database = store
        return store
    }

    private func legacyRows(now: Date, strict: Bool) throws -> (recent: [HistoryPoint], coarse: Archive, daily: Archive) {
        for path in [recentURL, archiveURL, dailyArchiveURL] where FileManager.default.fileExists(atPath: path.path) {
            excludeFromBackup(path)
        }
        let currentDay = HistoryTimeline.day(for: now)
        let firstDay = HistoryTimeline.day(for: now.addingTimeInterval(-HistoryRange.month.seconds))
        let recent = (try readLegacy(recentURL, strict: strict)).filter { HistoryRange.month.window(endingAt: now).contains($0.date) }
        return (recent, try readArchive(at: archiveURL, days: firstDay...currentDay, now: now, strict: strict),
                try readArchive(at: dailyArchiveURL, days: HistoryTimeline.dailyArchiveCutoff(now)...currentDay,
                                now: now, strict: strict))
    }

    private func readArchive(at url: URL, days: ClosedRange<Int>, now: Date, strict: Bool) throws -> Archive {
        let paths: [URL]
        do {
            paths = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
        } catch let error as CocoaError where Self.missing(error) {
            return [:]
        } catch {
            if strict { throw error }
            return [:]
        }
        var archive: Archive = [:]
        for path in paths where path.pathExtension == "json" {
            guard let day = Int(path.deletingPathExtension().lastPathComponent), days.contains(day) else { continue }
            let points = try readLegacy(path, strict: strict)
            archive[day] = points.filter { $0.date <= now && HistoryTimeline.day(for: $0.date) == day }
        }
        return archive
    }

    private func readLegacy(_ url: URL, strict: Bool) throws -> [HistoryPoint] {
        do {
            return try JSONDecoder().decode([HistoryPoint].self, from: Data(contentsOf: url))
        } catch let error as CocoaError where Self.missing(error) {
            return []
        } catch is DecodingError {
            logger.error("Could not decode legacy history file \(url.lastPathComponent, privacy: .public)")
            return []
        } catch {
            if strict { throw error }
            return []
        }
    }

    private static func missing(_ error: CocoaError) -> Bool {
        error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile
    }

    private func excludeFromBackup(_ path: URL) {
        var url = path
        guard (try? url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup) != true else { return }
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }

    private func finishResetIfNeeded() -> Bool {
        let files = FileManager.default
        guard files.fileExists(atPath: resetMarker.path) else { return true }
        database = nil
        do {
            for path in [recentURL, archiveURL, dailyArchiveURL, storeDirectory, resetMarker] {
                do { try files.removeItem(at: path) }
                catch let error as CocoaError where error.code == .fileNoSuchFile { continue }
            }
            return true
        } catch {
            return false
        }
    }

    private final class HistoryDatabase {
        enum Failure: LocalizedError {
            case sqlite(String), invalidRow, unsupportedVersion

            var errorDescription: String? {
                switch self {
                case .sqlite(let message): return message
                case .invalidRow: return "Invalid row in history database"
                case .unsupportedVersion: return "Unsupported history database version"
                }
            }
        }

        private let handle: OpaquePointer
        private let encoder = JSONEncoder()
        private let decoder = JSONDecoder()
        private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

        init(url: URL) throws {
            var connection: OpaquePointer?
            let status = sqlite3_open_v2(url.path, &connection, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE, nil)
            guard status == SQLITE_OK, let connection else {
                if let connection { sqlite3_close(connection) }
                throw Failure.sqlite("Unable to open history database (\(status))")
            }
            handle = connection
            sqlite3_busy_timeout(handle, 300)
            try execute("PRAGMA journal_mode = WAL")
            try execute("PRAGMA synchronous = FULL")
        }

        deinit { sqlite3_close(handle) }

        func execute(_ sql: String) throws {
            try check(sqlite3_exec(handle, sql, nil, nil, nil))
        }

        func version() throws -> Int32 {
            try withStatement("PRAGMA user_version") { statement in
                guard sqlite3_step(statement) == SQLITE_ROW else { throw failure }
                return sqlite3_column_int(statement, 0)
            }
        }

        func transaction(_ operation: () throws -> Void) throws {
            try execute("BEGIN IMMEDIATE")
            do {
                try operation()
                try execute("COMMIT")
            } catch {
                try? execute("ROLLBACK")
                throw error
            }
        }

        func read(endingAt now: Date) throws -> (recent: [HistoryPoint], coarse: Archive, daily: Archive) {
            var recent: [HistoryPoint] = []
            var coarse: Archive = [:]
            var daily: Archive = [:]
            let coarseStart = HistoryTimeline.day(for: now.addingTimeInterval(-HistoryRange.month.seconds))
            let dailyStart = HistoryTimeline.dailyArchiveCutoff(now)
            try withStatement("SELECT stamp, payload FROM sample WHERE tier = ? AND stamp BETWEEN ? AND ? ORDER BY stamp") { statement in
                for tier in Tier.allCases {
                    let start: Date
                    switch tier {
                    case .recent: start = now.addingTimeInterval(-HistoryRange.month.seconds)
                    case .coarse: start = Date(timeIntervalSince1970: Double(coarseStart) * HistoryTimeline.daySeconds)
                    case .daily: start = Date(timeIntervalSince1970: Double(dailyStart) * HistoryTimeline.daySeconds)
                    }
                    try check(sqlite3_bind_int(statement, 1, tier.rawValue))
                    try bind(start, to: statement, at: 2)
                    try bind(now, to: statement, at: 3)
                    while true {
                        let status = sqlite3_step(statement)
                        if status == SQLITE_DONE { break }
                        guard status == SQLITE_ROW else { throw failure }
                        let count = sqlite3_column_bytes(statement, 1)
                        guard count > 0, let bytes = sqlite3_column_blob(statement, 1) else { throw Failure.invalidRow }
                        let point = try decoder.decode(HistoryPoint.self, from: Data(bytes: bytes, count: Int(count)))
                        guard point.date.timeIntervalSinceReferenceDate == sqlite3_column_double(statement, 0) else {
                            throw Failure.invalidRow
                        }
                        switch tier {
                        case .recent: recent.append(point)
                        case .coarse: coarse[HistoryTimeline.day(for: point.date), default: []].append(point)
                        case .daily: daily[HistoryTimeline.day(for: point.date), default: []].append(point)
                        }
                    }
                    try check(sqlite3_reset(statement))
                }
            }
            return (recent, coarse, daily)
        }

        func write(_ points: some Sequence<HistoryPoint>, tier: Tier) throws {
            try withStatement("INSERT OR REPLACE INTO sample (tier, stamp, payload) VALUES (?, ?, ?)") { statement in
                try check(sqlite3_bind_int(statement, 1, tier.rawValue))
                for point in points {
                    try bind(point.date, to: statement, at: 2)
                    let data = try encoder.encode(point)
                    try data.withUnsafeBytes { bytes in
                        try check(sqlite3_bind_blob(statement, 3, bytes.baseAddress, Int32(bytes.count), Self.transient))
                    }
                    try step(statement)
                    try check(sqlite3_reset(statement))
                }
            }
        }

        func trimRecent(keepingFrom oldest: Date?, replacingFrom boundary: Date) throws {
            guard let oldest else {
                try execute("DELETE FROM sample WHERE tier = 0")
                return
            }
            try trim(.recent, before: oldest)
            try withStatement("DELETE FROM sample WHERE tier = 0 AND stamp >= ?") { statement in
                try bind(boundary, to: statement, at: 1)
                try step(statement)
            }
        }

        func trim(_ tier: Tier, beforeDay day: Int) throws {
            try trim(tier, before: Date(timeIntervalSince1970: Double(day) * HistoryTimeline.daySeconds))
        }

        private func trim(_ tier: Tier, before date: Date) throws {
            try withStatement("DELETE FROM sample WHERE tier = ? AND stamp < ?") { statement in
                try check(sqlite3_bind_int(statement, 1, tier.rawValue))
                try bind(date, to: statement, at: 2)
                try step(statement)
            }
        }

        private func withStatement<T>(_ sql: String, _ operation: (OpaquePointer) throws -> T) throws -> T {
            var statement: OpaquePointer?
            try check(sqlite3_prepare_v2(handle, sql, -1, &statement, nil))
            guard let statement else { throw failure }
            defer { sqlite3_finalize(statement) }
            return try operation(statement)
        }

        private func bind(_ date: Date, to statement: OpaquePointer, at index: Int32) throws {
            try check(sqlite3_bind_double(statement, index, date.timeIntervalSinceReferenceDate))
        }

        private func step(_ statement: OpaquePointer) throws {
            guard sqlite3_step(statement) == SQLITE_DONE else { throw failure }
        }

        private func check(_ status: Int32) throws {
            guard status == SQLITE_OK else { throw failure }
        }

        private var failure: Failure { .sqlite(String(cString: sqlite3_errmsg(handle))) }
    }
}
