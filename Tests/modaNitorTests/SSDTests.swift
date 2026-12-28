import AppKit
import IOKit
import SQLite3
import XCTest
@testable import modaNitor

final class SSDTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var url: URL { folder.appendingPathComponent("history.sqlite") }

    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private func drive(_ bytes: UInt64?, id: String = "A", connection: UInt64 = 1) -> SSDDevice {
        SSDDevice(id: id, connection: connection, name: "disk0", capacity: nil, builtIn: true,
                  readHealth: { .unsupported }, written: bytes)
    }

    private func reading(_ seconds: Double, _ devices: [SSDDevice]?) -> RawSample {
        var raw = sample([], at: seconds)
        raw.ssds = devices
        return raw
    }

    func testSMARTStatusAnd128BitHostUnits() {
        XCTAssertEqual(SSDHealth.read(service: nil), .unsupported)
        XCTAssertEqual(SSDHealth.decode(kIOReturnNotPrivileged, .init()), .denied)
        XCTAssertEqual(SSDHealth.decode(kIOReturnNotPermitted, .init()), .denied)
        XCTAssertEqual(SSDHealth.decode(kIOReturnOffline, .init()), .unavailable)
        XCTAssertEqual(SSDHealth.decode(kIOReturnSuccess, .init(warning: 2, used: 103, unitsLow: 0, unitsHigh: 0)),
                       .smart(warning: 2, used: 103, hostBytes: nil))
        XCTAssertEqual(SSDHealth.decode(kIOReturnSuccess, .init(warning: 0, used: 3, unitsLow: .max, unitsHigh: .max)),
                       .smart(warning: 0, used: 3, hostBytes: nil))
        XCTAssertEqual(SSDHealth.decode(kIOReturnSuccess, .init(warning: 0, used: 0, unitsLow: 3, unitsHigh: 0)),
                       .smart(warning: 0, used: 0, hostBytes: 1_536_000))
        XCTAssertEqual(SSDHealth.decode(kIOReturnSuccess, .init(warning: 1, used: 255, unitsLow: 0, unitsHigh: 1)),
                       .smart(warning: 1, used: 255, hostBytes: 0x1p64 * 512_000))
        XCTAssertEqual(Format.disk(1_536_000), "1.5 MB")
        XCTAssertEqual(Format.disk(42_880_000_000_000, precise: true), "42.88 TB")
    }

    func testDistinctDeviceKeysAndMissingOrDuplicateIdentity() {
        let id = SSDDevice.historyID(["Product Name": "Example", "Serial Number": " Demo123 "])
        XCTAssertFalse(id.isEmpty)
        XCTAssertFalse(id.contains("Demo123"))
        XCTAssertEqual(id, SSDDevice.historyID(["Product Name": "Example", "Serial Number": "Demo123"]))
        XCTAssertNotEqual(id, SSDDevice.historyID(["Product Name": "Example", "Serial Number": "Demo234"]))
        XCTAssertTrue(SSDDevice.historyID([:]).isEmpty)
        XCTAssertTrue(SSDDevice.historyID(["Serial Number": "000000"]).isEmpty)
        let devices = SSDDevice.identify([drive(1), drive(2, connection: 2), drive(3, id: "", connection: 3)])
        XCTAssertEqual(Set(devices.map(\.id)).count, 3)
        XCTAssertTrue(devices.allSatisfy(\.temporary))
        XCTAssertEqual(SSDDevice.identify([drive(2, connection: 2)]).first?.id, devices.first { $0.connection == 2 }?.id)
        XCTAssertEqual(SSDDevice.identify([drive(1, id: id)]).first?.id, id)
    }

    func testBaselineAndGapsNeverImplyIdle() {
        let first = reading(2, [drive(100)])
        func points(_ before: RawSample?, _ now: RawSample, time: Double = 3) -> [SSDPoint] {
            DiskInterval(now, since: before, owners: [:], at: start + time, previousDate: start + 2).drives
        }
        let next = reading(3, [drive(120)])
        XCTAssertTrue(points(nil, next).isEmpty)
        XCTAssertTrue(points(reading(2, nil), next).isEmpty)
        XCTAssertTrue(points(first, reading(3, [])).isEmpty)
        XCTAssertTrue(points(first, reading(3, [drive(nil)])).isEmpty)
        XCTAssertTrue(points(first, reading(3, [drive(99)])).isEmpty)
        XCTAssertTrue(points(first, reading(3, [drive(200, connection: 2)])).isEmpty)
        XCTAssertTrue(points(first, reading(3, [drive(200, id: "B")])).isEmpty)
        XCTAssertTrue(points(first, reading(1, [drive(200)])).isEmpty)
        XCTAssertTrue(points(first, next, time: 900).isEmpty)
        XCTAssertTrue(points(first, reading(50, [drive(300)]), time: 50).isEmpty)
        XCTAssertEqual(points(first, reading(3, [drive(100)])).first?.rate, 0)
        XCTAssertEqual(points(first, next).first?.rate, 20)
    }

    @MainActor func testIndependentDriveHistorySleepRestartAndClear() async throws {
        let center = NotificationCenter()
        func monitor() -> Monitor {
            Monitor(defaults: .standard, logURL: folder.appendingPathComponent("log"), historyURL: url,
                    workspaceNotificationCenter: center) { _, _, _, _, now in
                let t = now.timeIntervalSince(self.start)
                let drives = [self.drive(UInt64(t) * 3), self.drive(10, id: "B", connection: 2)]
                return (self.reading(t, drives), snapshot(), false)
            }
        }
        let first = monitor()
        await first.tick(now: start + 54)
        await first.tick(now: start + 64)
        XCTAssertEqual(first.ssd.recent.map(\.rate), [3, 0])
        center.post(name: NSWorkspace.willSleepNotification, object: nil)
        XCTAssertTrue(first.ssd.recent.isEmpty)
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        await first.tick(now: start + 70)
        await first.tick(now: start + 77)
        await first.stop()?.value
        let second = monitor()
        await second.tick(now: start + 79)
        await second.tick(now: start + 80)
        await second.stop()?.value
        let store = HistoryStore(url: url)
        let a = try await store.ssd("A", since: start, until: start + 120, step: 1)
        let b = try await store.ssd("B", since: start, until: start + 120, step: 1)
        XCTAssertEqual(a.map(\.seconds), [6, 12])
        XCTAssertEqual(a.map(\.written), [18, 36])
        XCTAssertEqual(b.map(\.written), [0, 0])
        let processes = try await store.disk(since: start, until: start + 120, step: 1)
        XCTAssertTrue(processes.buckets.isEmpty)
        await second.clearHistory()
        let empty = try await store.ssd("A", since: start, until: start + 120, step: 1)
        XCTAssertTrue(empty.isEmpty)
        XCTAssertTrue(second.ssd.recent.isEmpty)
    }

    @MainActor func testHistoryBoundariesWeightedRateGapsAndPruning() async throws {
        let store = HistoryStore(url: url)
        let points = [-1, 0, 1, 6, 10].map { minute in
            SSDPoint(device: "A", date: start + Double(minute * 60), seconds: minute == 0 ? 10 : 50, written: 60)
        }
        _ = try await store.save([HistoryBatch(minute: 30_000_010, drives: points)])
        let end = start + 600
        let history = try await store.ssd("A", since: start, until: end, step: 5)
        XCTAssertEqual(history.map(\.rate), [2, 1.2])
        let chart = SSDTrend(points: history, range: .day, end: end)
        XCTAssertEqual(chart.point(at: start + 299)?.written, 120)
        XCTAssertEqual(chart.point(at: start + 300)?.written, 60)
        XCTAssertNil(chart.point(at: end))
        let live = SSDTrend(points: points, range: .live, end: end)
        XCTAssertNil(live.point(at: start + 40))
        try await store.save(30_000_010 + 30 * 1440, [:])
        let expired = try await store.ssd("A", since: start, until: end, step: 1)
        XCTAssertTrue(expired.isEmpty)
    }

    func testMigrationAndDriveRetryPreserveProcessHistory() async throws {
        let disk = DiskBucket(date: start, seconds: 10)
        try await HistoryStore(url: url).save(30_000_000, [:], powerMinute: nil, power: nil, disk: [disk])
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, "DROP TABLE ssd_sample", nil, nil, nil), SQLITE_OK)
        let store = HistoryStore(url: url)
        let previous = try await store.disk(since: start, until: start + 60, step: 1)
        XCTAssertEqual(previous.total.seconds, 10)
        XCTAssertEqual(sqlite3_exec(db, """
            CREATE TRIGGER fail BEFORE INSERT ON ssd_sample WHEN NEW.device = 'B'
            BEGIN SELECT RAISE(ABORT, 'drive'); END;
            """, nil, nil, nil), SQLITE_OK)
        let points = ["A", "B"].map { SSDPoint(device: $0, date: start, seconds: 10, written: 55) }
        let result = try await store.save([HistoryBatch(minute: 30_000_000, disk: [disk], drives: points)])
        XCTAssertNotNil(result.error)
        XCTAssertEqual(result.pending.count, 1)
        XCTAssertEqual(sqlite3_exec(db, "DROP TRIGGER fail", nil, nil, nil), SQLITE_OK)
        let retry = try await store.save(result.pending)
        XCTAssertTrue(retry.pending.isEmpty)
        let saved = try await store.ssd("A", since: start, until: start + 60, step: 1)
        let processes = try await store.disk(since: start, until: start + 60, step: 1)
        XCTAssertEqual(saved.first?.written, 55)
        XCTAssertEqual(processes.total.seconds, 20)
    }
}
