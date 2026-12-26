import AppKit
import Foundation
import os
import XCTest
@testable import modaNitor

final class PerfGuardTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 4_000_000)

    private func event(_ index: Int, cause: String? = nil) -> Slowdown {
        Slowdown(start: start + Double(index * 60), end: start + Double(index * 60 + 20), kind: .cpu, cause: cause ?? "App\(index)")
    }

    private func temporaryLogURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("slowdowns.json")
    }

    // MARK: SlowdownLog persistence

    func testSlowdownLogStoreWritesOffMainThreadAndLoadsExactData() async throws {
        let url = temporaryLogURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = SlowdownLogStore(url: url)
        let events = [event(1, cause: "Docker"), event(2, cause: "Xcode")]

        try await store.save(events)

        let wroteOnMain = await store.lastWriteWasOnMainThread
        let writes = await store.completedWrites
        let loaded = await store.load()
        let lastSaved = await store.lastSavedEvents
        XCTAssertFalse(wroteOnMain)
        XCTAssertEqual(writes, 1)
        XCTAssertEqual(loaded.events, events)
        XCTAssertEqual(SlowdownLog.load(from: url).events, events)
        XCTAssertEqual(lastSaved, events)
    }

    func testSlowdownLogStorePreservesWriteOrderAcrossRapidUpdates() async throws {
        let url = temporaryLogURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = SlowdownLogStore(url: url)
        var latest: [Slowdown] = []

        for index in 1...24 {
            latest.insert(event(index), at: 0)
            try await store.save(latest)
            let saved = await store.lastSavedEvents
            XCTAssertEqual(saved, latest)
            XCTAssertEqual(SlowdownLog.load(from: url).events, latest)
        }

        let writes = await store.completedWrites
        let wroteOnMain = await store.lastWriteWasOnMainThread
        let loaded = await store.load()
        XCTAssertEqual(writes, 24)
        XCTAssertFalse(wroteOnMain)
        XCTAssertEqual(loaded.events.map(\.cause), (1...24).reversed().map { "App\($0)" })
    }

    @MainActor
    func testMonitorPersistsSlowdownLogOffMainThreadAndReloadsAfterFlush() async throws {
        let suite = "modaNitorTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let logURL = folder.appendingPathComponent("log.json")
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }

        let busy = OSAllocatedUnfairLock(initialState: 0.95)
        let monitor = Monitor(defaults: defaults, logURL: logURL,
                              historyURL: folder.appendingPathComponent("history.sqlite"),
                              workspaceNotificationCenter: NotificationCenter()) { _, _, _, _, _ in
            let app = AppUsage(id: "/opt/Alpha", name: "Alpha", bundlePath: nil, leaders: [], count: 1,
                               memory: gigabyte, cores: 4, vmMemory: 0, largest: process(10, "/opt/Alpha"),
                               processes: [], isSystem: false, estimated: false)
            return (sample([process(10, "/opt/Alpha")]), snapshot([app], busy: busy.withLock { $0 }), false)
        }

        _ = await monitor.tick(now: start)
        _ = await monitor.tick(now: start + 1)
        _ = await monitor.tick(now: start + 16)
        XCTAssertEqual(monitor.log.current?.cause, "Alpha")
        busy.withLock { $0 = 0.1 }
        _ = await monitor.tick(now: start + 25)
        _ = await monitor.tick(now: start + 55)
        XCTAssertEqual(monitor.log.events.map(\.cause), ["Alpha"])

        await monitor.flushLog()
        let writes = await monitor.logStore.completedWrites
        let wroteOnMain = await monitor.logStore.lastWriteWasOnMainThread
        XCTAssertGreaterThan(writes, 0)
        XCTAssertFalse(wroteOnMain)
        XCTAssertEqual(SlowdownLog.load(from: logURL).events, monitor.log.events)

        monitor.clearLog()
        XCTAssertTrue(monitor.log.events.isEmpty)
        await monitor.flushLog()
        let clearedOnMain = await monitor.logStore.lastWriteWasOnMainThread
        XCTAssertTrue(SlowdownLog.load(from: logURL).events.isEmpty)
        XCTAssertFalse(clearedOnMain)

        let reloaded = Monitor(defaults: defaults, logURL: logURL,
                               historyURL: folder.appendingPathComponent("history.sqlite"),
                               workspaceNotificationCenter: NotificationCenter()) { _, _, _, _, _ in
            (sample([process(10, "/opt/Alpha")]), snapshot(), false)
        }
        XCTAssertTrue(reloaded.log.events.isEmpty)
        _ = reloaded.stop()
    }

    @MainActor
    func testMonitorSlowdownWritesKeepLatestSnapshotAfterRapidClearAndFinish() async throws {
        let suite = "modaNitorTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let logURL = folder.appendingPathComponent("log.json")
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }

        try SlowdownLog(events: [event(1, cause: "Seed"), event(2, cause: "Older")]).save(to: logURL)
        let monitor = Monitor(defaults: defaults, logURL: logURL,
                              historyURL: folder.appendingPathComponent("history.sqlite"),
                              workspaceNotificationCenter: NotificationCenter()) { _, _, _, _, _ in
            (sample([process(10, "/opt/a")]), snapshot(), false)
        }
        XCTAssertEqual(monitor.log.events.map(\.cause), ["Seed", "Older"])

        monitor.clearLog()
        monitor.clearLog()
        await monitor.flushLog()
        XCTAssertTrue(monitor.log.events.isEmpty)
        XCTAssertTrue(SlowdownLog.load(from: logURL).events.isEmpty)
        let writes = await monitor.logStore.completedWrites
        let wroteOnMain = await monitor.logStore.lastWriteWasOnMainThread
        XCTAssertEqual(writes, 2)
        XCTAssertFalse(wroteOnMain)
        _ = monitor.stop()
        await monitor.flushLog()
    }

    // MARK: Usage.group

    func testUsageGroupSinglePassKeepsTotalsAlignedAsProcessCountScales() throws {
        func grouped(appCount: Int, processesPerApp: Int) -> (apps: [AppUsage], owners: [pid_t: String], argumentCalls: Int) {
            var list: [ProcessReading] = []
            var pid: pid_t = 10
            for app in 0..<appCount {
                let leader = pid
                let bundle = "/Applications/App\(app).app/Contents/MacOS/"
                list.append(process(leader, bundle + "App\(app)", owner: leader, memory: UInt64(app + 1) << 20))
                pid += 1
                for helper in 1..<processesPerApp {
                    list.append(process(pid, bundle + "Helper\(helper)", owner: leader, memory: UInt64(helper + 2) << 20))
                    pid += 1
                }
            }
            var argumentCalls = 0
            let result = Usage.group(sample(list), since: nil, arguments: { _ in
                argumentCalls += 1
                return []
            }, bundleName: { Usage.baseName($0) })
            return (result.apps, result.ownerByPID, argumentCalls)
        }

        for (apps, processesPerApp) in [(8, 3), (32, 4), (64, 5)] {
            let result = grouped(appCount: apps, processesPerApp: processesPerApp)
            let processCount = apps * processesPerApp
            XCTAssertEqual(result.argumentCalls, 0)
            XCTAssertEqual(result.apps.count, apps)
            XCTAssertEqual(result.owners.count, processCount)
            XCTAssertEqual(result.apps.reduce(0) { $0 + $1.count }, processCount)
            for app in result.apps {
                XCTAssertEqual(app.processes.reduce(0) { $0 + $1.count }, app.count)
                XCTAssertEqual(app.processes.reduce(UInt64(0)) { $0 + $1.memory }, app.memory)
                XCTAssertEqual(Set(result.owners.values.filter { $0 == app.id }).count, 1)
                XCTAssertEqual(result.owners.values.filter { $0 == app.id }.count, app.count)
            }
        }
    }

    // MARK: AppIconCache

    @MainActor
    func testCachedIconRenderDoesNoMainThreadLookup() {
        let lookups = OSAllocatedUnfairLock(initialState: (files: 0, icons: 0))
        let image = NSImage(size: NSSize(width: 18, height: 18))
        let cache = AppIconCache(
            fileExists: { _ in
                lookups.withLock { $0.files += 1 }
                return true
            },
            iconLookup: { _ in
                lookups.withLock { $0.icons += 1 }
                return image
            },
            modifiedAt: { _ in 1 }
        )
        let path = "/Applications/Preview.app"
        cache.prewarm([path])
        cache.resetCounters()
        lookups.withLock { $0.files = 0; $0.icons = 0 }

        for _ in 0..<40 {
            XCTAssertTrue(cache.cachedImage(for: path) === image)
        }

        XCTAssertEqual(cache.fileCheckCount, 0)
        XCTAssertEqual(cache.iconLookupCount, 0)
        XCTAssertEqual(lookups.withLock(\.files), 0)
        XCTAssertEqual(lookups.withLock(\.icons), 0)
    }

    // MARK: HistoryStore

    func testHistoryAppsQueryKeepsSQLFilterAndAveragesUnderProcessRows() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = HistoryStore(url: folder.appendingPathComponent("history.sqlite"))
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let minute = Int(start.timeIntervalSince1970 / 60)
        let megabyte = 1024.0 * 1024.0
        func usage(_ megabytes: Double, cores: Double) -> MinuteUsage {
            MinuteUsage(memory: megabytes * megabyte, peakMemory: megabytes * megabyte, cores: cores, peakCores: cores)
        }
        func key(_ app: String, _ process: String = "") -> SeriesKey {
            SeriesKey(app: app, name: app, process: process)
        }

        for offset in 0..<8 {
            try await store.save(minute + offset, [
                key("A"): usage(Double(80 + offset * 10), cores: Double(offset + 1)),
                key("A", "Helper"): usage(Double(10 + offset), cores: 0.25),
                key("A", "Renderer"): usage(Double(30 + offset), cores: 0.5),
                key("B"): usage(200, cores: 2),
            ])
        }

        let apps = try await store.apps(since: start)
        XCTAssertEqual(apps.map(\.id).sorted(), ["A", "B"])
        XCTAssertTrue(apps.allSatisfy(\.processes.isEmpty))
        let a = try XCTUnwrap(apps.first { $0.id == "A" })
        XCTAssertEqual(a.memory, 115 * megabyte, accuracy: 1)
        XCTAssertEqual(a.peakMemory, 150 * megabyte, accuracy: 1)
        XCTAssertEqual(a.cores, 4.5, accuracy: 0.001)
        XCTAssertEqual(a.minutes, 8)
        let processes = try await store.processes(since: start)
        XCTAssertEqual(processes["A"]?.map(\.id).sorted(), ["Helper", "Renderer"])
        XCTAssertEqual(processes["A"]?.first { $0.id == "Helper" }?.minutes, 8)
        XCTAssertNil(processes["B"])
    }

    func testHistoryStoreConcurrentWALReadsDoNotDropWritesOrProcessRows() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = HistoryStore(url: folder.appendingPathComponent("history.sqlite"))
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let minute = Int(start.timeIntervalSince1970 / 60)
        let megabyte = 1024.0 * 1024.0
        func usage(_ megabytes: Double) -> MinuteUsage {
            MinuteUsage(memory: megabytes * megabyte, peakMemory: megabytes * megabyte, cores: 1, peakCores: 1)
        }
        func key(_ app: String, _ process: String = "") -> SeriesKey {
            SeriesKey(app: app, name: app, process: process)
        }

        try await store.save(minute, [key("A"): usage(100), key("A", "x"): usage(40)])
        let prepared = await store.writerPrepareCount
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                for offset in 1...30 {
                    try await store.save(minute + offset, [key("A"): usage(Double(100 + offset)), key("A", "x"): usage(40)])
                }
            }
            group.addTask {
                for _ in 0..<30 {
                    let apps = try await store.apps(since: start)
                    XCTAssertEqual(apps.map(\.id), ["A"])
                    XCTAssertTrue(apps[0].processes.isEmpty)
                    let processes = try await store.processes(since: start)
                    XCTAssertEqual(processes["A"]?.map(\.id), ["x"])
                }
            }
            try await group.waitForAll()
        }

        let apps = try await store.apps(since: start)
        XCTAssertEqual(apps.first?.minutes, 31)
        let reused = await store.writerPrepareCount
        XCTAssertEqual(reused, prepared)
    }
}
