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
        // 只有一种进程但和应用不同名，也要记下来才搜得到。
        XCTAssertEqual(accumulator.flush()?.rows.keys.map(\.process).sorted(), ["", "Main"])
        // 同名时和应用合计相同，不重复记录。
        let single = process(20, "/usr/bin/tool", owner: 20, cpu: 0, memory: gigabyte)
        _ = accumulator.add(Usage.group(sample([single]), since: nil, arguments: { _ in [] }).apps, at: start)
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
        XCTAssertTrue(a.processes.isEmpty)
        let processes = try await store.processes(since: start)
        XCTAssertEqual(processes["A"]?.map(\.id), ["x"])
        XCTAssertEqual(processes["A"]?.first?.minutes, 10)
        XCTAssertNil(processes["B"])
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

    // MARK: 搜索

    func testSearchMatchesAppAndProcessNames() {
        func search(_ query: String, _ name: String = "微信", _ processes: [String] = ["WeChat", "WeChatAppEx Helper", "Crash"]) -> [String]? {
            Usage.search(query, name: name, id: "/Applications/WeChat.app", processes: processes, processName: { $0 })
        }
        XCTAssertEqual(search("  "), [])
        XCTAssertEqual(search("微信"), [])
        XCTAssertEqual(search(" helper "), ["WeChatAppEx Helper"])
        XCTAssertEqual(search("wechat"), ["WeChat", "WeChatAppEx Helper"])
        XCTAssertNil(search("docker"))
        // 只有一种进程：应用已经命中就不重复列，只有进程命中才列出来。
        XCTAssertEqual(search("wechat", "微信", ["WeChat"]), [])
        XCTAssertEqual(search("main", "微信", ["Main"]), ["Main"])
    }

    // MARK: 排序

    func testHeaderClicksCycleDescendingAscendingDefault() {
        let first = HistorySort.next(nil, clicking: .peak)
        XCTAssertEqual(first, HistorySort(column: .peak))
        let second = HistorySort.next(first, clicking: .peak)
        XCTAssertEqual(second, HistorySort(column: .peak, ascending: true))
        XCTAssertNil(HistorySort.next(second, clicking: .peak))
        // 换一列从倒序重新开始。
        XCTAssertEqual(HistorySort.next(second, clicking: .name), HistorySort(column: .name))
    }

    func testSortingByEachColumn() {
        func app(_ name: String, _ memory: Double, _ peak: Double, _ cores: Double, _ minutes: Int) -> HistoryApp {
            HistoryApp(id: name, name: name, memory: memory, peakMemory: peak, cores: cores, peakCores: cores, minutes: minutes)
        }
        let apps = [app("b10", 1, 9, 3, 5), app("a", 3, 3, 1, 60), app("B2", 2, 5, 2, 60)]
        func order(_ column: HistorySort.Column?, ascending: Bool = false, byCPU: Bool = false) -> [String] {
            HistorySort.apply(column.map { HistorySort(column: $0, ascending: ascending) }, to: apps, byCPU: byCPU).map(\.name)
        }
        XCTAssertEqual(order(nil), ["a", "B2", "b10"])
        XCTAssertEqual(order(nil, byCPU: true), ["b10", "B2", "a"])
        XCTAssertEqual(order(.name, ascending: true), ["a", "B2", "b10"])
        XCTAssertEqual(order(.name), ["b10", "B2", "a"])
        XCTAssertEqual(order(.average, ascending: true), ["b10", "B2", "a"])
        XCTAssertEqual(order(.peak), ["b10", "B2", "a"])
        XCTAssertEqual(order(.peak, byCPU: true), ["b10", "B2", "a"])
        // 时长相同的保持默认顺序，正序倒序都一样。
        XCTAssertEqual(order(.time), ["a", "B2", "b10"])
        XCTAssertEqual(order(.time, ascending: true), ["b10", "a", "B2"])
    }

    // MARK: 供电

    func testPowerHistoryRoundTripPruneAndClear() async throws {
        let store = HistoryStore(url: url)
        func state(_ percent: Int?, plugged: Bool, _ input: Double?, _ load: Double?) -> PowerState {
            PowerState(hasBattery: true, pluggedIn: plugged, percent: percent, inputWatts: input, loadWatts: load)
        }
        try await store.savePower(minute, state(80, plugged: false, 0, 20))
        try await store.savePower(minute + 1, state(90, plugged: true, 45, 30))
        try await store.savePower(minute + 5, state(91, plugged: true, nil, nil))
        // 没有电池的 Mac 和读不到电量时都不记。
        try await store.savePower(minute + 6, PowerState())
        try await store.savePower(minute + 7, state(nil, plugged: true, 1, 1))
        let points = try await store.power(since: start, step: 5)
        XCTAssertEqual(points, [
            PowerPoint(date: start, percent: 85, pluggedIn: true, inputWatts: 45, loadWatts: 30),
            PowerPoint(date: start + 300, percent: 91, pluggedIn: true, inputWatts: nil, loadWatts: nil),
        ])
        try await store.save(minute + HistoryStore.keepMinutes + 2, [key("A"): usage(100)])
        var count = try await store.power(since: start, step: 1).count
        XCTAssertEqual(count, 1)
        try await store.clear()
        count = try await store.power(since: start, step: 1).count
        XCTAssertEqual(count, 0)
    }

    func testMixedPowerBucketDoesNotTriggerFalseChargerDraining() async throws {
        let store = HistoryStore(url: url)
        func state(_ plugged: Bool, _ input: Double?, _ load: Double?) -> PowerState {
            PowerState(hasBattery: true, pluggedIn: plugged, percent: 80, inputWatts: input, loadWatts: load)
        }
        try await store.savePower(minute, state(false, 0, 20))
        try await store.savePower(minute + 1, state(true, 45, 30))
        for offset in 5...8 { try await store.savePower(minute + offset, state(false, 0, 20)) }
        try await store.savePower(minute + 9, state(true, 60, 25))
        try await store.savePower(minute + 10, state(false, 0, 70))
        try await store.savePower(minute + 11, state(true, 45, 30))
        try await store.savePower(minute + 12, state(true, 45, 30))
        try await store.savePower(minute + 15, state(true, 30, 48))
        try await store.savePower(minute + 16, state(true, 30, 48))
        let points = try await store.power(since: start, step: 5)
        XCTAssertEqual(points.count, 4)
        XCTAssertEqual(points[0].pluggedIn, true)
        XCTAssertEqual(points[0].inputWatts, 45)
        XCTAssertEqual(points[0].loadWatts, 30)
        XCTAssertFalse(points[0].isChargerDraining)
        XCTAssertEqual(points[1].pluggedIn, false)
        XCTAssertEqual(points[1].inputWatts, 0)
        XCTAssertEqual(points[1].loadWatts, 20)
        XCTAssertFalse(points[1].isChargerDraining)
        XCTAssertEqual(points[2].pluggedIn, true)
        XCTAssertEqual(points[2].inputWatts, 45)
        XCTAssertEqual(points[2].loadWatts, 30)
        XCTAssertFalse(points[2].isChargerDraining)
        XCTAssertTrue(points[3].isChargerDraining)
    }

    func testPluggedSpansMergeAndBreakAtGaps() {
        func point(_ offset: Double, _ plugged: Bool, _ segment: Int) -> PowerPoint {
            PowerPoint(date: start + offset, percent: 50, pluggedIn: plugged, inputWatts: 0, loadWatts: 0, segment: segment)
        }
        let points = [point(0, true, 0), point(60, true, 0), point(120, false, 0), point(180, true, 0), point(7200, true, 1)]
        XCTAssertEqual(PowerPoint.pluggedSpans(points, step: 1), [start...(start + 120), (start + 180)...(start + 240), (start + 7200)...(start + 7260)])
        XCTAssertEqual(PowerPoint.pluggedSpans([], step: 1), [])
    }

    // MARK: 画图

    func testGapsBreakTheLineAndHoverIgnoresThem() {
        let points = HistoryStore.segmented([0, 60, 120, 3600, 3660].map {
            HistoryPoint(date: start + $0, memory: 1, peakMemory: 1, cores: 0, peakCores: 0)
        }, step: 1)
        XCTAssertEqual(points.map(\.segment), [0, 0, 0, 1, 1])
        XCTAssertEqual(HistoryChart.nearest(to: start + 70, in: points, within: 120)?.date, start + 60)
        XCTAssertNil(HistoryChart.nearest(to: start + 1800, in: points, within: 120))
        XCTAssertNil(HistoryChart.nearest(to: start, in: [HistoryPoint](), within: 120))
    }

    // MARK: SQLite 读写

    func testPreparedStatementsAreReusedAcrossSaves() async throws {
        let store = HistoryStore(url: url)
        let power = PowerState(hasBattery: true, pluggedIn: true, percent: 80, inputWatts: 40, loadWatts: 20)
        try await store.save(minute, [key("A"): usage(100), key("A", "x"): usage(60)])
        try await store.savePower(minute, power)
        let prepared = await store.writerPrepareCount
        XCTAssertGreaterThan(prepared, 0)
        try await store.save(minute + 1, [key("A"): usage(110), key("A", "x"): usage(70)])
        try await store.savePower(minute + 1, power)
        let reused = await store.writerPrepareCount
        XCTAssertEqual(reused, prepared)
        let apps = try await store.apps(since: start)
        XCTAssertEqual(apps.first?.minutes, 2)
    }

    func testSampleAndPowerPersistTogetherInOneWrite() async throws {
        let store = HistoryStore(url: url)
        let power = PowerState(hasBattery: true, pluggedIn: true, percent: 76, inputWatts: 42, loadWatts: 28)
        try await store.save(minute, [key("A"): usage(120, cores: 1.5), key("A", "Helper"): usage(40)], powerMinute: minute, power: power)
        let apps = try await store.apps(since: start)
        XCTAssertEqual(apps.map(\.id), ["A"])
        XCTAssertEqual(apps.first?.memory ?? 0, 120 * megabyte, accuracy: 1)
        XCTAssertTrue(apps.first?.processes.isEmpty ?? false)
        let processes = try await store.processes(since: start)
        XCTAssertEqual(processes["A"]?.map(\.id), ["Helper"])
        let points = try await store.power(since: start, step: 1)
        XCTAssertEqual(points, [PowerPoint(date: start, percent: 76, pluggedIn: true, inputWatts: 42, loadWatts: 28)])
    }

    func testAppsQueryFiltersProcessRowsWithoutChangingAverages() async throws {
        let store = HistoryStore(url: url)
        // 应用合计与进程行使用不同数值，确认 SQL 过滤后平均、峰值、时长仍按各自曲线计算。
        for offset in 0..<6 {
            try await store.save(minute + offset, [
                key("A"): usage(Double(100 + offset * 10), cores: Double(offset + 1)),
                key("A", "Helper"): usage(Double(20 + offset), cores: 0.5),
                key("B"): usage(300, cores: 2),
            ])
        }
        let all = try await store.apps(since: start)
        XCTAssertEqual(all.map(\.id).sorted(), ["A", "B"])
        let a = try XCTUnwrap(all.first { $0.id == "A" })
        XCTAssertEqual(a.memory, 125 * megabyte, accuracy: 1)
        XCTAssertEqual(a.peakMemory, 150 * megabyte, accuracy: 1)
        XCTAssertEqual(a.cores, 3.5, accuracy: 0.001)
        XCTAssertEqual(a.peakCores, 6, accuracy: 0.001)
        XCTAssertEqual(a.minutes, 6)
        XCTAssertTrue(a.processes.isEmpty)
        let processes = try await store.processes(since: start)
        XCTAssertEqual(processes["A"]?.map(\.id), ["Helper"])
        XCTAssertEqual(processes["A"]?.first?.memory ?? 0, 22.5 * megabyte, accuracy: 1)
        XCTAssertEqual(processes["A"]?.first?.peakMemory ?? 0, 25 * megabyte, accuracy: 1)
        XCTAssertEqual(processes["A"]?.first?.minutes, 6)
        let recent = try await store.apps(since: start + 180)
        XCTAssertEqual(recent.first { $0.id == "A" }?.minutes, 3)
        XCTAssertEqual(recent.first { $0.id == "A" }?.memory ?? 0, 140 * megabyte, accuracy: 1)
        let recentProcesses = try await store.processes(since: start + 180)
        XCTAssertEqual(recentProcesses["A"]?.first?.minutes, 3)
    }

    func testConcurrentReadsAndWritesStayConsistentUnderWAL() async throws {
        let store = HistoryStore(url: url)
        try await store.save(minute, [key("A"): usage(100), key("A", "x"): usage(40)])
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                for offset in 1...40 {
                    try await store.save(self.minute + offset, [self.key("A"): self.usage(Double(100 + offset)), self.key("A", "x"): self.usage(40)])
                    try await store.savePower(self.minute + offset, PowerState(hasBattery: true, pluggedIn: offset.isMultiple(of: 2), percent: 50 + offset, inputWatts: 30, loadWatts: 20))
                }
            }
            group.addTask {
                for _ in 0..<40 {
                    let apps = try await store.apps(since: self.start)
                    XCTAssertFalse(apps.isEmpty)
                    let processes = try await store.processes(since: self.start)
                    XCTAssertEqual(processes["A"]?.map(\.id), ["x"])
                    _ = try await store.points(app: "A", since: self.start, step: 1)
                    _ = try await store.power(since: self.start, step: 1)
                }
            }
            try await group.waitForAll()
        }
        let apps = try await store.apps(since: start)
        XCTAssertEqual(apps.first { $0.id == "A" }?.minutes, 41)
        let powerCount = try await store.power(since: start, step: 1).count
        XCTAssertEqual(powerCount, 40)
    }

    func testWeekRangeReloadTokenThrottlesMinuteTicks() {
        XCTAssertEqual(HistoryRange.hour.reloadToken(savedMinute: 100), HistoryRange.hour.reloadToken(savedMinute: 100))
        XCTAssertNotEqual(HistoryRange.hour.reloadToken(savedMinute: 100), HistoryRange.hour.reloadToken(savedMinute: 101))
        XCTAssertEqual(HistoryRange.week.reloadToken(savedMinute: 100), HistoryRange.week.reloadToken(savedMinute: 109))
        XCTAssertNotEqual(HistoryRange.week.reloadToken(savedMinute: 100), HistoryRange.week.reloadToken(savedMinute: 110))
        XCTAssertNotEqual(HistoryRange.week.reloadToken(savedMinute: 100), HistoryRange.day.reloadToken(savedMinute: 100))
    }
}
