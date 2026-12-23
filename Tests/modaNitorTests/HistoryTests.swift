import Foundation
import XCTest
@testable import modaNitor

final class HistoryTests: XCTestCase {
    private var folder = URL(fileURLWithPath: "/")
    private var url: URL { folder.appendingPathComponent("history.sqlite") }
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private var minute: Int { Int(start.timeIntervalSince1970 / 60) }
    private let megabyte: Double = 1024 * 1024

    override func setUp() { folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }
    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private func apps(_ memory: [UInt64], cpu: UInt64 = 0) -> [AppUsage] {
        let paths = ["Main", "Helper", "Helper"]
        let list = memory.enumerated().map { process(pid_t($0.offset + 10), "/Applications/A.app/Contents/MacOS/\(paths[$0.offset])", owner: 10, cpu: cpu, memory: $0.element) }
        return Usage.group(sample(list, at: 1), since: sample(list.map { process($0.pid, $0.path, owner: 10, cpu: 0, memory: $0.memory) }), arguments: { _ in [] }).apps
    }

    private func usage(_ megabytes: Double, cores: Double = 0) -> MinuteUsage {
        MinuteUsage(memory: megabytes * megabyte, peakMemory: megabytes * megabyte, cores: cores, peakCores: cores)
    }
    private func key(_ app: String, _ process: String = "") -> SeriesKey { SeriesKey(app: app, name: app, process: process) }

    // MARK: 每分钟合并

    func testMinuteAveragesAndPeaksPerAppAndProcessName() throws {
        var accumulator = MinuteAccumulator()
        XCTAssertNil(accumulator.add(apps([gigabyte, gigabyte, gigabyte]), at: start))
        XCTAssertNil(accumulator.add(apps([3 * gigabyte, gigabyte, gigabyte]), at: start + 30))
        let finished = try XCTUnwrap(accumulator.add(apps([gigabyte]), at: start + 60))
        XCTAssertEqual(finished.minute, minute)
        let app = "/Applications/A.app"
        let total = try XCTUnwrap(finished.rows[SeriesKey(app: app, name: "A", process: "")])
        XCTAssertEqual(total.memory, Double(4 * gigabyte))
        XCTAssertEqual(total.peakMemory, Double(5 * gigabyte))
        XCTAssertEqual(finished.rows[SeriesKey(app: app, name: "A", process: "Helper")]?.memory, Double(2 * gigabyte))
        XCTAssertEqual(finished.rows.count, 3)
        // 只有一种进程时，和应用合计相同，不重复记录。
        XCTAssertEqual(accumulator.flush()?.rows.count, 1)
        XCTAssertNil(accumulator.flush())
    }

    func testTinyProcessesAreSkippedUnlessBusy() {
        var accumulator = MinuteAccumulator()
        _ = accumulator.add(apps([1 << 20]), at: start)
        XCTAssertNil(accumulator.flush())
        _ = accumulator.add(apps([1 << 20], cpu: 500_000_000), at: start)
        XCTAssertEqual(accumulator.flush()?.rows.values.first?.cores ?? 0, 0.5, accuracy: 0.001)
    }

    // MARK: 存取

    func testQueriesAverageBucketsAndSplitProcesses() async throws {
        let store = HistoryStore(url: url)
        for offset in 0..<10 {
            try await store.save(minute + offset, [key("A"): usage(Double(100 + offset * 10), cores: 1), key("A", "x"): usage(60), key("B"): usage(500)])
        }
        let all = try await store.apps(since: start)
        XCTAssertEqual(all.map(\.id).sorted(), ["A", "B"])
        let a = try XCTUnwrap(all.first { $0.id == "A" })
        XCTAssertEqual(a.memory, 145 * megabyte, accuracy: 1)
        XCTAssertEqual(a.peakMemory, 190 * megabyte, accuracy: 1)
        XCTAssertEqual(a.minutes, 10)
        let points = try await store.points(app: "A", since: start, step: 5)
        XCTAssertEqual(points.map(\.date), [start, start + 300])
        XCTAssertEqual(points[0].memory, 120 * megabyte, accuracy: 1)
        let processes = try await store.processes(app: "A", since: start)
        XCTAssertEqual(processes.map(\.id), ["x"])
        let recent = try await store.apps(since: start + 300)
        XCTAssertEqual(recent.first { $0.id == "A" }?.minutes, 5)
    }

    func testDataSurvivesReopenAndOldDataIsPruned() async throws {
        let first = HistoryStore(url: url)
        try await first.save(minute, [key("old"): usage(100)])
        let second = HistoryStore(url: url)
        var ids = try await second.apps(since: start).map(\.id)
        XCTAssertEqual(ids, ["old"])
        try await second.save(minute + HistoryStore.keepMinutes + 1, [key("new"): usage(100)])
        ids = try await second.apps(since: start).map(\.id)
        XCTAssertEqual(ids, ["new"])
        // 清理会删掉旧编号，之后同名应用要能重新写入。
        try await second.save(minute + HistoryStore.keepMinutes + 2, [key("old"): usage(100), key("new"): usage(100)])
        ids = try await second.apps(since: start).map(\.id)
        XCTAssertEqual(ids.sorted(), ["new", "old"])
    }

    func testClearThenWriteAgain() async throws {
        let store = HistoryStore(url: url)
        try await store.save(minute, [key("A"): usage(100)])
        try await store.clear()
        var count = try await store.apps(since: start).count
        XCTAssertEqual(count, 0)
        try await store.save(minute, [key("A"): usage(100)])
        count = try await store.apps(since: start).count
        XCTAssertEqual(count, 1)
    }

    func testDamagedFileIsKeptAsideAndRebuilt() async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(repeating: 0x41, count: 8192).write(to: url)
        let store = HistoryStore(url: url)
        try await store.save(minute, [key("A"): usage(100)])
        let count = try await store.apps(since: start).count
        XCTAssertEqual(count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path + ".damaged"))
    }

    // MARK: 画图

    func testGapsBreakTheLineAndHoverIgnoresThem() {
        let points = HistoryStore.segmented([0, 60, 120, 3600, 3660].map {
            HistoryPoint(date: start + $0, memory: 1, peakMemory: 1, cores: 0, peakCores: 0)
        }, step: 1)
        XCTAssertEqual(points.map(\.segment), [0, 0, 0, 1, 1])
        XCTAssertEqual(HistoryChart.nearest(to: start + 70, in: points, within: 120)?.date, start + 60)
        XCTAssertNil(HistoryChart.nearest(to: start + 1800, in: points, within: 120))
        XCTAssertNil(HistoryChart.nearest(to: start, in: [], within: 120))
    }
}
