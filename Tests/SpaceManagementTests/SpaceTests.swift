import XCTest
@testable import PulseDeck

final class SpaceTests: XCTestCase {
    private var root: URL!
    private let fm = FileManager.default
    override func setUpWithError() throws {
        root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
    }
    override func tearDownWithError() throws { try fm.removeItem(at: root) }

    private func file(_ name: String) throws -> URL {
        let url = root.appendingPathComponent(name)
        try Data(repeating: 7, count: 16384).write(to: url)
        try fm.setAttributes([.modificationDate: Date().addingTimeInterval(-9 * 86400)], ofItemAtPath: url.path)
        return url
    }

    func testPersonalLocationsAndManualTrash() throws {
        let downloads = root.appendingPathComponent("Downloads")
        let docs = root.appendingPathComponent("Documents")
        let lib = root.appendingPathComponent("Library")
        for dir in [downloads, docs, lib] { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
        let file = downloads.appendingPathComponent(UUID().uuidString + ".pdf")
        let partial = downloads.appendingPathComponent("ongoing.crdownload")
        try Data([1]).write(to: file)
        try Data([1]).write(to: partial)
        let rootRows = try PersonalFile.list(at: root, home: root)
        XCTAssertTrue(rootRows.first { $0.url.path == downloads.path }?.browsable == true)
        XCTAssertTrue(rootRows.first { $0.url.path == docs.path }?.browsable == true)
        XCTAssertFalse(rootRows.first { $0.url.path == lib.path }?.browsable == true)
        let rows = try PersonalFile.list(at: downloads, home: root)
        XCTAssertFalse(try XCTUnwrap(rows.first { $0.url.path == partial.path }).removable)
        let initial = try XCTUnwrap(rows.first { $0.url.path == file.path })
        let handle = try FileHandle(forReadingFrom: file)
        XCTAssertThrowsError(try initial.trash(home: root))
        try handle.close()
        try Data([2, 3]).write(to: file, options: .atomic)
        XCTAssertThrowsError(try initial.trash(home: root))
        let current = try XCTUnwrap(PersonalFile.inspect(file, home: root))
        let dest = try XCTUnwrap(current.trash(home: root))
        try fm.moveItem(at: dest, to: file)
        XCTAssertEqual(try Data(contentsOf: file), Data([2, 3]))
    }

    func testCreatedBytesAreIndependentOfModifiedTimeAndNotDoubleCounted() throws {
        let item = root.appendingPathComponent("recent-file")
        try Data(repeating: 17, count: 16384).write(to: item)
        let extra = root.appendingPathComponent("linked")
        XCTAssertEqual(link(item.path, extra.path), 0)
        let stats = SpaceScan.scan(root, createdSince: Date().addingTimeInterval(-60))
        let recent = stats.entries.reduce(Int64(0)) { $0 + ($1.createdBytes ?? 0) }
        XCTAssertGreaterThan(recent, 0)
        XCTAssertEqual(recent, stats.entries.reduce(0) { $0 + $1.allocated })
        XCTAssertEqual(recent, stats.entries.flatMap { Array(($0.createdByHour ?? [:]).values) }.reduce(0, +))
        let older = root.appendingPathComponent("edited-today")
        try Data(repeating: 3, count: 8192).write(to: older)
        try fm.setAttributes([.creationDate: Date().addingTimeInterval(-86400), .modificationDate: Date()], ofItemAtPath: older.path)
        let audited = SpaceScan.scan(root, createdSince: Date().addingTimeInterval(-60))
        let oldRow = try XCTUnwrap(audited.entries.first { $0.path == older.path })
        XCTAssertNil(oldRow.createdBytes)
        XCTAssertGreaterThan(oldRow.newest, Date().addingTimeInterval(-60).timeIntervalSince1970)
        let future = SpaceScan.scan(root, createdSince: Date().addingTimeInterval(60))
        XCTAssertTrue(future.entries.allSatisfy { $0.createdBytes == nil })
        XCTAssertFalse(SpaceScan.scan(root).entries.first!.fingerprint.isEmpty)
        XCTAssertTrue(SpaceScan.scan(root, excludingChildren: ["linked"]).entries.allSatisfy { $0.path != extra.path })
    }

    func testPartialDirectoryHistoryDoesNotInventGrowth() {
        let before = SpacePoint(date: Date(), bytes: 30, sizes: ["known": 10], totalIsComplete: false)
        let after = SpacePoint(date: Date(), bytes: 60, sizes: ["known": 20, "unseen": 40])
        let result = DirectoryChange(path: "/test", before: before, after: after)
        XCTAssertNil(result.net)
        XCTAssertEqual(result.largest.map(\.path), ["known"])
        XCTAssertEqual(result.largest.first?.bytes, 10)
    }

    func testBoundedPhysicalScan() throws {
        let a = try file("a")
        let b = root.appendingPathComponent("b")
        XCTAssertEqual(link(a.path, b.path), 0)
        try fm.createSymbolicLink(at: root.appendingPathComponent("cycle"), withDestinationURL: root)
        let scan = SpaceScan.scan(root)
        XCTAssertTrue(scan.complete)
        XCTAssertTrue(scan.entries.first { $0.path.hasSuffix("/cycle") }!.protected)
        XCTAssertEqual(scan.entries.filter { $0.inode == scan.entries.first!.inode && $0.allocated > 0 }.count, 1)
        XCTAssertFalse(SpaceScan.scan(root, limit: 1).complete)
        XCTAssertFalse(SpaceScan.scan(root, seconds: 0).complete)
        XCTAssertFalse(SpaceScan.scan(root.appendingPathComponent("missing")).complete)
    }

    func testCleanupRequiresReviewedIdentityAndIdleFile() throws {
        let target = try file("idle")
        let entry = try XCTUnwrap(SpaceScan.scan(root).entries.first)
        let scope = try XCTUnwrap(SpaceRoot(root, rebuildable: true))
        let previous = [entry.path: entry.fingerprint]
        XCTAssertTrue(SpaceCleanup.eligible(entry, in: scope, previous: previous, now: Date()))
        XCTAssertFalse(SpaceCleanup.eligible(entry, in: scope, previous: [:], now: Date()))
        XCTAssertFalse(SpaceCleanup.eligible(entry, in: SpaceRoot(root, rebuildable: false)!, previous: previous, now: Date()))
        let open = try FileHandle(forReadingFrom: target)
        XCTAssertFalse(SpaceCleanup.idle(entry))
        try open.close()
        XCTAssertTrue(SpaceCleanup.idle(entry))
        try Data("new".utf8).write(to: target, options: .atomic)
        XCTAssertFalse(SpaceCleanup.trash([entry], root: scope, previous: previous)[0].text.hasPrefix("已移入"))
        XCTAssertEqual(try String(contentsOf: target), "new")
    }

    func testNestedFileInUseBlocksDirectoryCleanup() throws {
        let dir = root.appendingPathComponent("old-job/nested")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("artifact")
        try Data([1]).write(to: file)
        let entry = try XCTUnwrap(SpaceScan.scan(root).entries.first)
        let handle = try FileHandle(forReadingFrom: file)
        XCTAssertFalse(SpaceCleanup.idle(entry))
        try handle.close()
        XCTAssertTrue(SpaceCleanup.idle(entry))
    }

    func testNestedMountBoundaryIsSkippedBeforeReadingContents() throws {
        let dir = root.appendingPathComponent("job/mnt")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(repeating: 7, count: 65536).write(to: dir.appendingPathComponent("on-other-volume"))
        let path = try XCTUnwrap(realpath(dir.path, nil))
        defer { free(path) }
        let result = SpaceScan.scan(root, mountPaths: [String(cString: path)])
        let entry = try XCTUnwrap(result.entries.first)
        XCTAssertFalse(result.complete)
        XCTAssertTrue(entry.protected)
        XCTAssertLessThan(entry.allocated, 65536)
    }

    func testProtectedAndPartial() throws {
        let repo = root.appendingPathComponent("work/.git")
        try fm.createDirectory(at: repo, withIntermediateDirectories: true)
        XCTAssertTrue(SpaceScan.scan(root).entries.first!.protected)
        XCTAssertFalse(SpaceRoot(repo, rebuildable: true)!.permitsCleanup)
        let denied = root.appendingPathComponent("denied")
        try fm.createDirectory(at: denied, withIntermediateDirectories: false)
        XCTAssertEqual(chmod(denied.path, 0), 0)
        defer { chmod(denied.path, 0o700) }
        if getuid() != 0 { XCTAssertFalse(SpaceScan.scan(root).complete) }
    }

    func testTrashAndRestoreDisposableFile() throws {
        let name = "PulseDeck-fixture-" + UUID().uuidString
        let target = try file(name)
        let entry = try XCTUnwrap(SpaceScan.scan(root).entries.first)
        let scope = try XCTUnwrap(SpaceRoot(root, rebuildable: true))
        let outcome = SpaceCleanup.trash([entry], root: scope, previous: [entry.path: entry.fingerprint])
        XCTAssertTrue(outcome.first?.text.hasPrefix("已移入") == true, outcome.description)
        guard !fm.fileExists(atPath: target.path) else { return XCTFail("fixture still in place") }
        let destination = try XCTUnwrap(outcome.first?.destination)
        try fm.moveItem(at: destination, to: target)
        XCTAssertEqual(try Data(contentsOf: target).count, 16384)
    }
}

extension SpaceTests {
    @MainActor func testBudgetGrowthRetentionAndSuspension() async throws {
        let domain = UUID().uuidString
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        let scratch = root.appendingPathComponent("agent-cache")
        try fm.createDirectory(at: scratch, withIntermediateDirectories: true)
        let url = scratch.appendingPathComponent("artifact")
        try Data(repeating: 1, count: 8192).write(to: url)
        var scope = SpaceRoot(scratch, rebuildable: false)!
        scope.budget = 1
        defaults.set(try JSONEncoder().encode([scope]), forKey: "space.roots")
        let store = root.appendingPathComponent("history.plist")
        var history = SpaceHistory()
        history.points[scope.path] = [
            SpacePoint(date: Date().addingTimeInterval(-32 * 86400), bytes: 0, sizes: [:]),
            SpacePoint(date: Date().addingTimeInterval(-86500), bytes: 0, sizes: [url.path: 0])
        ]
        try PropertyListEncoder().encode(history).write(to: store)
        let model = SpaceManagement(defaults: defaults, store: store)
        model.suspend(true)
        model.scan()
        XCTAssertFalse(model.working)
        model.suspend(false)
        model.scan()
        model.cancel()
        XCTAssertFalse(model.working)
        model.startupFree = 1024
        model.scan()
        for _ in 0..<200 where model.working { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertFalse(model.working)
        XCTAssertTrue(model.scans[scope.path]?.complete == true)
        XCTAssertNotNil(model.baseline(scope.path))
        XCTAssertTrue(model.warnings.contains { $0.contains("预算") })
        XCTAssertTrue(model.warnings.contains { $0.contains("启动卷") })
        let saved = try PropertyListDecoder().decode(SpaceHistory.self, from: Data(contentsOf: store))
        XCTAssertEqual(saved.points[scope.path]?.count, 2)
        XCTAssertTrue(saved.points[scope.path]!.allSatisfy { $0.date > Date().addingTimeInterval(-30 * 86400) })
    }
}

extension SpaceTests {
    func testDeltasAndRetentionBoundary() {
        let start = Date().addingTimeInterval(-33 * 86400)
        var points = [
            SpacePoint(date: start, bytes: 15, sizes: ["a": 10, "b": 5]),
            SpacePoint(date: start.addingTimeInterval(4 * 86400), bytes: 17, sizes: ["a": 12]),
            SpacePoint(date: Date(), bytes: 20, sizes: ["c": 8, "b": -1])
        ]
        points.trim(before: Date().addingTimeInterval(-30 * 86400))
        XCTAssertEqual(points[0].sizes, ["a": 12, "b": 5])
        XCTAssertEqual(points.snapshot(at: 1).sizes, ["a": 12, "c": 8])
    }

    @MainActor func testGrowthAlertFromAPFSClones() async throws {
        let scope = SpaceRoot(root, rebuildable: false)!
        let seed = root.appendingPathComponent("seed")
        try Data(repeating: 19, count: 8 << 20).write(to: seed)
        for index in 0..<259 {
            let to = root.appendingPathComponent("clone-\(index)")
            guard clonefile(seed.path, to.path, 0) == 0 else { throw XCTSkip("APFS clonefile unavailable") }
        }
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        defaults.set(try JSONEncoder().encode([scope]), forKey: "space.roots")
        let store = root.deletingLastPathComponent().appendingPathComponent("space-history-" + UUID().uuidString)
        defer { try? fm.removeItem(at: store) }
        var prior = SpaceHistory()
        prior.points[scope.path] = [SpacePoint(date: Date().addingTimeInterval(-86600), bytes: 0, sizes: [:])]
        try PropertyListEncoder().encode(prior).write(to: store)
        let model = SpaceManagement(defaults: defaults, store: store)
        model.scan()
        for _ in 0..<200 where model.working { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertTrue(model.warnings.contains { $0.contains("增长最多的是") })
    }

    @MainActor func testKeptPathsBlockStaleReviewAndPersist() async throws {
        let domain = UUID().uuidString
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        let item = try file("old")
        let scope = try XCTUnwrap(SpaceRoot(root, rebuildable: true))
        defaults.set(try JSONEncoder().encode([scope]), forKey: "space.roots")
        let store = root.deletingLastPathComponent().appendingPathComponent(domain)
        defer { try? fm.removeItem(at: store) }
        let model = SpaceManagement(defaults: defaults, store: store)
        for _ in 0..<2 {
            model.scan()
            while model.working { try await Task.sleep(nanoseconds: 20_000_000) }
        }
        let selected = try XCTUnwrap(model.candidates[scope.path]?.first)
        XCTAssertTrue(model.candidateReason(selected, root: scope, scanComplete: true).contains("占用检查通过"))
        XCTAssertTrue(scope.sourceDescription(for: root.path + "/.codex/log", home: root).contains("Codex"))
        XCTAssertEqual(scope.sourceDescription(for: root.path + "/.codex-backup", home: root), "未知")
        model.setKept(true, path: item.path)
        XCTAssertTrue(model.candidateReason(selected, root: scope, scanComplete: true).contains("保留规则"))
        model.trash([selected], root: scope)
        XCTAssertFalse(model.applying)
        XCTAssertTrue(fm.fileExists(atPath: item.path))
        XCTAssertEqual(model.candidates[scope.path]?.count, 0)
        model.setSource("验收任务", for: scope.path)
        let restored = SpaceManagement(defaults: defaults, store: store)
        XCTAssertEqual(restored.roots.first?.sourceName, "验收任务")
        XCTAssertTrue(restored.isKept(scope.path))
        XCTAssertTrue(restored.isKept(item.path + "/nested"))
        XCTAssertFalse(restored.isKept(item.path + "-other"))
        restored.setKept(false, path: item.path)
        while restored.working { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(restored.candidates[scope.path]?.count, 1)
    }

    func testMixedBatchAndFreshFiles() throws {
        let first = try file("fixture-" + UUID().uuidString)
        let second = try file("fixture-" + UUID().uuidString)
        let scope = SpaceRoot(root, rebuildable: true)!
        let selection = SpaceScan.scan(root).entries
        let previous = Dictionary(uniqueKeysWithValues: selection.map { ($0.path, $0.fingerprint) })
        try Data("active".utf8).write(to: second, options: .atomic)
        let changed = try XCTUnwrap(SpaceScan.scan(root).entries.first { $0.path == second.path })
        XCTAssertFalse(SpaceCleanup.eligible(changed, in: scope, previous: [changed.path:changed.fingerprint], now: Date()))
        let outcomes = SpaceCleanup.trash(selection, root: scope, previous: previous)
        XCTAssertEqual(outcomes.compactMap(\.destination).count, 1)
        try fm.moveItem(at: XCTUnwrap(outcomes.compactMap(\.destination).first), to: first)
        XCTAssertEqual(try String(contentsOf: second), "active")
    }
}
