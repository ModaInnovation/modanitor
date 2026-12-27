import AppKit
import SQLite3
import XCTest
@testable import modaNitor

final class DiskTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var url: URL { folder.appendingPathComponent("history.sqlite") }

    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private func reading(_ pid: pid_t, _ read: UInt64, _ written: UInt64, started: UInt64 = 1) -> ProcessReading {
        ProcessReading(pid: pid, ppid: 1, uid: 501, started: started, path: pid == 10 ? "/Demo.app/bin/Demo" : "/bin/Helper",
                       responsible: pid == 30 ? 30 : 10, cpuNanos: 0, memory: 0, disk: DiskCounters(read: read, written: written))
    }

    private func interval(_ before: RawSample?, _ now: RawSample, at date: Date) -> DiskInterval {
        DiskInterval(now, since: before, owners: Usage.group(now, since: before).ownerByPID, at: date)
    }

    func testOnlyComparableSamplesCountAndEachDirectionResetsSeparately() {
        let a = sample([reading(10, 100, .max), reading(11, 10, 100), reading(12, 120, 300)])
        let b = sample([reading(10, 140, 2), reading(11, 0, 500), reading(12, 8_000, 9_000, started: 2),
                        reading(13, 900, 800)], at: 2.5)
        XCTAssertEqual(interval(nil, b, at: start).bucket.seconds, 0)
        XCTAssertEqual(interval(b, a, at: start).bucket.seconds, 0)
        XCTAssertEqual(interval(a, sample(Array(b.processes.values), at: 90), at: start).bucket.seconds, 0)
        XCTAssertTrue(DiskInterval(b, since: a, owners: [10: "Demo"], at: start + 900, previousDate: start).measured.isEmpty)
        let missing = sample([process(10, "/bin/Demo", estimated: true)], at: 1)
        XCTAssertTrue(interval(a, missing, at: start).measured.isEmpty)
        XCTAssertTrue(interval(missing, b, at: start).measured.isEmpty)
        let result = interval(a, b, at: start)
        XCTAssertEqual(result.measured.count, 2)
        XCTAssertEqual(result.bucket.seconds, 2.5)
        XCTAssertEqual(result.bucket.sum(app: "/Demo.app", process: nil), DiskBytes(read: 40, written: 400))
    }

    func testLiveRatesAndPIDSearchKeepExitedBytesAndSortByColumn() throws {
        let a = sample([reading(10, 0, 0), reading(11, 0, 0), reading(30, 0, 0)])
        let b = sample([reading(10, 0, 100), reading(11, 0, 1000), reading(30, 0, 0)], at: 3)
        let c = sample([reading(10, 0, 200), reading(30, 300, 200)], at: 13)
        var disk = DiskActivity()
        _ = disk.record(interval(a, b, at: start + 3), restored: DiskBucket(date: start))
        _ = disk.record(interval(b, c, at: start + 13), restored: nil)
        let report = DiskReport(total: disk.today, buckets: disk.recent, end: start + 13)
        func ranked(_ column: DiskColumn, _ query: String = "", ascending: Bool = false) -> [DiskApp] {
            DiskApp.ranked(report, measured: disk.measured, names: [:], query: query, column: column, ascending: ascending)
        }
        XCTAssertEqual(ranked(.readRate).first?.name, "Helper")
        XCTAssertEqual(ranked(.writeRate).first?.amounts.rate?.written, 20)
        XCTAssertEqual(ranked(.writeRate, ascending: true).first?.name, "Demo")
        XCTAssertEqual(ranked(.written).first?.amounts.total.written, 1200)
        let app = try XCTUnwrap(ranked(.written, "PID 11").first)
        let exited = try XCTUnwrap(app.matches.first)
        XCTAssertEqual(exited.id.identity.pid, 11)
        XCTAssertNil(exited.amounts.rate)
        XCTAssertEqual(app.amounts.rate?.written, 10)
        XCTAssertEqual(disk.today.seconds, 13)
    }

    func testMidnightSplitKeepsBothMinutesAndResetsToday() throws {
        let a = sample([reading(10, 0, 0)])
        let b = sample([reading(10, 10, 51)], at: 10)
        var disk = DiskActivity()
        let finished = disk.record(interval(a, b, at: start + 4), restored: DiskBucket(date: start))
        XCTAssertEqual(finished.first?.date, start - 60)
        XCTAssertEqual(finished.first?.seconds, 6)
        XCTAssertEqual(finished.first?.bytes.values.first, DiskBytes(read: 6, written: 31))
        XCTAssertEqual(disk.today.seconds, 4)
        XCTAssertEqual(disk.today.bytes.values.first, DiskBytes(read: 4, written: 20))
        disk.pause()
        XCTAssertTrue(disk.recent.isEmpty)
        XCTAssertEqual(disk.flush()?.seconds, 4)
        XCTAssertNil(disk.flush())
    }

    func testOpeningPreviousStorePreservesExistingUsageAndPower() async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        let result = sqlite3_exec(db, """
            CREATE TABLE series (id INTEGER PRIMARY KEY, app TEXT, process TEXT, name TEXT, UNIQUE(app, process));
            CREATE TABLE sample (series INTEGER, minute INTEGER, memory INTEGER, peak_memory INTEGER,
                                 cores INTEGER, peak_cores INTEGER, PRIMARY KEY(series, minute)) WITHOUT ROWID;
            CREATE TABLE power (minute INTEGER PRIMARY KEY, percent INTEGER, plugged INTEGER, input INTEGER, load INTEGER);
            INSERT INTO series VALUES (1, 'Demo', '', 'Demo');
            INSERT INTO sample VALUES (1, 30000000, 1024, 2048, 100, 200);
            INSERT INTO power VALUES (30000000, 80, 0, 0, 10000);
            """, nil, nil, nil)
        sqlite3_close(db)
        XCTAssertEqual(result, SQLITE_OK)
        let store = HistoryStore(url: url)
        try await store.save(30_000_001, [:], powerMinute: nil, power: nil, disk: [DiskBucket(date: start, seconds: 3)])
        let apps = try await store.apps(since: start)
        let power = try await store.power(since: start, step: 1)
        XCTAssertEqual(apps.first?.memory, 1024 * 1024)
        XCTAssertEqual(power.first?.percent, 80)
        let idle = try await store.disk(since: start, until: start + 60, step: 1)
        XCTAssertEqual(idle.total.seconds, 3)
        XCTAssertTrue(idle.total.bytes.isEmpty)
    }

    func testAllRangesKeepGapsAndDistinctPIDLifetimesThenPrune() async throws {
        let store = HistoryStore(url: url)
        let minute = Int(start.timeIntervalSince1970 / 60)
        let usage = SeriesKey(app: "Test", name: "Test", process: "")
        try await store.save(minute, [usage: MinuteUsage(memory: 1, peakMemory: 1, cores: 1, peakCores: 1)])
        for (offset, age) in [1, 61, 1441, 10081].enumerated() {
            let key = DiskProcess(app: "Test", name: "Helper", identity: ProcessIdentity(pid: 3, started: UInt64(offset)))
            let bucket = DiskBucket(date: start - Double(age * 60), seconds: 60, bytes: [key: DiskBytes(read: 4, written: 6)])
            try await store.save(minute, [:], powerMinute: nil, power: nil, disk: [bucket])
        }
        for (i, range) in [HistoryRange.hour, .day, .week, .month].enumerated() {
            let report = try await store.disk(since: start - range.seconds, until: start, step: range.step)
            XCTAssertEqual(report.total.seconds, Double(i + 1) * 60)
            XCTAssertEqual(report.total.bytes.count, i + 1)
            // 30 天曲线每点 120 分钟，最近两次活动合成一个点。
            XCTAssertEqual(report.buckets.count, range == .month ? 3 : i + 1)
            XCTAssertEqual(report.total.sum(app: nil, process: nil).written, Double(i + 1) * 6)
        }
        let apps = try await store.apps(since: start)
        XCTAssertEqual(apps.map(\.name), ["Test"])
        try await store.save(minute + 30 * 1440, [:])
        let empty = try await store.disk(since: start - HistoryRange.month.seconds, until: start, step: 120)
        XCTAssertTrue(empty.buckets.isEmpty)
    }

    @MainActor func testStopRestartWithinMinuteSleepAndClear() async throws {
        let center = NotificationCenter()
        func monitor() -> Monitor {
            Monitor(defaults: .standard, logURL: folder.appendingPathComponent("log"), historyURL: url,
                    workspaceNotificationCenter: center) { before, _, _, _, now in
                let raw = sample([self.reading(10, 10, before == nil ? 100 : 700)], at: now.timeIntervalSince(self.start))
                let group = Usage.group(raw, since: before)
                return (raw, snapshot(group.apps, owners: group.ownerByPID), false)
            }
        }
        let first = monitor()
        await first.tick(now: start)
        await first.tick(now: start + 3)
        await first.stop()?.value
        let second = monitor()
        await second.tick(now: start + 4)
        await second.tick(now: start + 7)
        XCTAssertEqual(second.disk.today.bytes.values.first?.written, 1200)
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        await second.tick(now: start + 10)
        XCTAssertTrue(second.disk.recent.isEmpty)
        await second.tick(now: start + 13)
        await second.stop()?.value
        XCTAssertNil(second.stop())
        let store = HistoryStore(url: url)
        let report = try await store.disk(since: start, until: start + 60, step: 1)
        XCTAssertEqual(report.total.bytes.values.first?.written, 1800)
        XCTAssertEqual(report.total.seconds, 9)
        await second.clearHistory()
        let empty = try await store.disk(since: start, until: start + 60, step: 1)
        XCTAssertTrue(empty.buckets.isEmpty)
        XCTAssertTrue(second.disk.today.bytes.isEmpty)
    }
}
