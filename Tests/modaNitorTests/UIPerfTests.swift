import AppKit
import Combine
import Foundation
import os
import XCTest
@testable import modaNitor

final class UIPerfTests: XCTestCase {
    func testIconCacheMissThenHitSkipsLookup() {
        let lookups = OSAllocatedUnfairLock(initialState: (files: 0, icons: 0, modified: 1.0 as TimeInterval?))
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
            modifiedAt: { _ in lookups.withLock { $0.modified } }
        )

        XCTAssertNil(cache.cachedImage(for: "/Applications/Demo.app"))
        XCTAssertFalse(cache.contains("/Applications/Demo.app"))
        cache.prewarm(["/Applications/Demo.app"])
        XCTAssertTrue(cache.contains("/Applications/Demo.app"))
        XCTAssertTrue(cache.cachedImage(for: "/Applications/Demo.app") === image)
        XCTAssertEqual(lookups.withLock(\.files), 1)
        XCTAssertEqual(lookups.withLock(\.icons), 1)

        cache.resetCounters()
        lookups.withLock { $0.files = 0; $0.icons = 0 }
        cache.prewarm(["/Applications/Demo.app"])
        XCTAssertTrue(cache.cachedImage(for: "/Applications/Demo.app") === image)
        XCTAssertEqual(cache.iconLookupCount, 0)
        XCTAssertEqual(lookups.withLock(\.icons), 0)
    }

    @MainActor
    func testCachedIconHitDoesNoMainThreadFilesystemOrIconLookup() {
        let cache = AppIconCache(
            fileExists: { _ in true },
            iconLookup: { _ in NSImage(size: NSSize(width: 18, height: 18)) },
            modifiedAt: { _ in 1 }
        )
        cache.prewarm(["/System/Applications/Calculator.app"])
        cache.resetCounters()
        XCTAssertNotNil(cache.cachedImage(for: "/System/Applications/Calculator.app"))
        XCTAssertEqual(cache.fileCheckCount, 0)
        XCTAssertEqual(cache.iconLookupCount, 0)
    }

    func testIconCacheReloadsWhenBundleIsReplacedAndEvictsWhenBound() {
        let state = OSAllocatedUnfairLock(initialState: (modified: 1.0 as TimeInterval?, icons: 0))
        let cache = AppIconCache(
            limit: 2,
            fileExists: { _ in true },
            iconLookup: { path in
                state.withLock { $0.icons += 1 }
                let image = NSImage(size: NSSize(width: 18, height: 18))
                image.setName(path)
                return image
            },
            modifiedAt: { _ in state.withLock { $0.modified } }
        )

        cache.prewarm(["/A.app"])
        XCTAssertEqual(state.withLock(\.icons), 1)
        state.withLock { $0.modified = 2 }
        cache.prewarm(["/A.app"])
        XCTAssertEqual(state.withLock(\.icons), 2)

        cache.prewarm(["/B.app", "/C.app"])
        XCTAssertEqual(cache.count, 2)
        XCTAssertFalse(cache.contains("/A.app"))
        XCTAssertTrue(cache.contains("/B.app"))
        XCTAssertTrue(cache.contains("/C.app"))
    }

    func testInspectionKeyIgnoresTransientChildIdentities() {
        let first = UsageInspection.key(appID: "/Applications/Cursor.app", refreshNonce: 0)
        let same = UsageInspection.key(appID: "/Applications/Cursor.app", refreshNonce: 0)
        XCTAssertEqual(first, same)
        XCTAssertNotEqual(first, UsageInspection.key(appID: "/Applications/Cursor.app", refreshNonce: 1))
        XCTAssertNotEqual(first, UsageInspection.key(appID: "/Applications/Xcode.app", refreshNonce: 0))
    }

    func testSlowdownPublicationIgnoresOngoingEndTimeUpdates() {
        var log = SlowdownLog()
        let start = Date(timeIntervalSince1970: 2_000_000)
        func feed(_ kind: SlowKind?, _ seconds: Double, _ usage: [String: Double] = ["A": 1]) {
            _ = log.feed(kind, usage: usage, at: start + seconds)
        }

        var previous = log
        feed(.cpu, 0)
        XCTAssertFalse(Monitor.shouldPublishSlowdown(from: previous, to: log))

        previous = log
        feed(.cpu, 15)
        XCTAssertNotNil(log.current)
        XCTAssertTrue(Monitor.shouldPublishSlowdown(from: previous, to: log))

        previous = log
        feed(.cpu, 18, ["A": 1])
        XCTAssertEqual(log.current?.end, start + 18)
        XCTAssertFalse(Monitor.shouldPublishSlowdown(from: previous, to: log))

        previous = log
        feed(.cpu, 21, ["B": 9])
        XCTAssertEqual(log.current?.cause, "B")
        XCTAssertTrue(Monitor.shouldPublishSlowdown(from: previous, to: log))

        previous = log
        feed(nil, 24)
        feed(nil, 51)
        XCTAssertNil(log.current)
        XCTAssertTrue(Monitor.shouldPublishSlowdown(from: previous, to: log))
    }

    @MainActor
    func testSavedMinuteDoesNotPublishMonitor() {
        let suite = "modaNitorTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
        let monitor = Monitor(defaults: defaults, logURL: folder.appendingPathComponent("log.json"),
                              historyURL: folder.appendingPathComponent("history.sqlite"),
                              workspaceNotificationCenter: NotificationCenter()) { _, _, _, _, _ in
            (sample([process(10, "/opt/a")]), snapshot(), false)
        }
        var monitorPublishes = 0
        var clockPublishes = 0
        let monitorWatch = monitor.objectWillChange.sink { _ in monitorPublishes += 1 }
        let clockWatch = monitor.historyClock.objectWillChange.sink { _ in clockPublishes += 1 }
        monitor.historyClock.mark(42)
        XCTAssertEqual(monitor.savedMinute, 42)
        XCTAssertEqual(monitorPublishes, 0)
        XCTAssertEqual(clockPublishes, 1)
        _ = (monitorWatch, clockWatch)
    }

    @MainActor
    func testMonitorPublishesSlowdownLogOnlyOnStartCauseOrEnd() async {
        let suite = "modaNitorTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
        let cause = OSAllocatedUnfairLock(initialState: "Alpha")
        let busy = OSAllocatedUnfairLock(initialState: 0.95)
        let monitor = Monitor(defaults: defaults, logURL: folder.appendingPathComponent("log.json"),
                              historyURL: folder.appendingPathComponent("history.sqlite"),
                              workspaceNotificationCenter: NotificationCenter()) { _, _, _, _, _ in
            let name = cause.withLock { $0 }
            let app = AppUsage(id: "/opt/\(name)", name: name, bundlePath: nil, leaders: [], count: 1,
                               memory: gigabyte, cores: name == "Beta" ? 10 : 1, vmMemory: 0,
                               largest: process(10, "/opt/\(name)"), processes: [], isSystem: false, estimated: false)
            return (sample([process(10, "/opt/\(name)")]), snapshot([app], busy: busy.withLock { $0 }), false)
        }

        var logPublishes = 0
        let watch = monitor.$log.dropFirst().sink { _ in logPublishes += 1 }
        let start = Date(timeIntervalSince1970: 3_000_000)
        _ = await monitor.tick(now: start)
        _ = await monitor.tick(now: start + 1)
        XCTAssertEqual(logPublishes, 0)
        _ = await monitor.tick(now: start + 16)
        XCTAssertEqual(monitor.log.current?.kind, .cpu)
        XCTAssertEqual(logPublishes, 1)

        _ = await monitor.tick(now: start + 19)
        XCTAssertEqual(monitor.log.current?.end, start + 16)
        XCTAssertEqual(monitor.slowdowns.first?.end, start + 19)
        XCTAssertEqual(logPublishes, 1)

        cause.withLock { $0 = "Beta" }
        _ = await monitor.tick(now: start + 22)
        XCTAssertEqual(monitor.log.current?.cause, "Beta")
        XCTAssertEqual(logPublishes, 2)

        busy.withLock { $0 = 0.1 }
        _ = await monitor.tick(now: start + 25)
        _ = await monitor.tick(now: start + 55)
        XCTAssertNil(monitor.log.current)
        XCTAssertEqual(monitor.log.events.count, 1)
        XCTAssertEqual(logPublishes, 3)
        await monitor.flushLog()
        _ = watch
    }
}
