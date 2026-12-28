import AppKit
import ModaDiagnostics
import SwiftUI
import UserNotifications
import XCTest
@testable import modaNitor

private let demo = "/Synthetic/Demo.app"
private let peer = "/Elsewhere/Demo.app"
private let start = Date(timeIntervalSince1970: 1_800_000_000)

private func writer(_ pid: pid_t, _ bytes: UInt64?, started: UInt64 = 1) -> ProcessReading {
    let path = pid == 20 ? peer : demo
    return ProcessReading(pid: pid, ppid: 1, uid: getuid(), started: started,
                          path: path + (pid == 11 ? "/Helper" : "/Demo"), responsible: pid == 11 ? 10 : pid,
                          cpuNanos: 0, memory: 0, disk: bytes.map { DiskCounters(read: 0, written: $0) })
}

private func readings(_ raw: RawSample, after old: RawSample?) -> Snapshot {
    let apps = Usage.group(raw, since: old)
    return Snapshot(apps: apps.apps, ownerByPID: apps.ownerByPID, busy: 0, pressure: .normal,
                    swapUsed: 0, totalMemory: 1 << 30, coreCount: 2, blockers: [], power: PowerState(),
                    hot: false, processesByPID: raw.processes)
}

private final class Stream {
    var previous: RawSample?
    var uptime = 0.0
    var date = start
    var total: UInt64 = 0
    var helper: UInt64 = 0
    var started: UInt64 = 1
    var helperStarted: UInt64 = 1
    let detector = WriteDetector()
    var rule = WriteRule(minutes: 1)
    var notifications: Notifications?

    @MainActor @discardableResult
    func tick(_ seconds: Double = 10, rate: Double = 1, helperRate: Double = 0, missing: Bool = false,
              sleep: Double = 0, omitted: Set<pid_t> = []) -> [WriteAlert] {
        let oldDate = date
        uptime += seconds
        date += seconds + sleep
        total += UInt64((seconds * rate * 1e6).rounded())
        helper += UInt64((seconds * helperRate * 1e6).rounded())
        let group = [writer(10, missing ? nil : total, started: started), writer(11, helper, started: helperStarted)]
        var raw = sample(group.filter { !omitted.contains($0.pid) } + [writer(20, 0)], at: uptime)
        for process in group where omitted.contains(process.pid) {
            raw.unreadable.insert(ProcessIdentity(pid: process.pid, started: process.started))
        }
        let snapshot = readings(raw, after: previous)
        let interval = DiskInterval(raw, since: previous, owners: snapshot.ownerByPID, at: date, previousDate: oldDate)
        previous = raw
        if let notifications {
            notifications.updateWrites(interval, in: snapshot)
            return []
        }
        return detector.observe(interval, in: snapshot, rule: rule, ignored: [:])
    }
}

@MainActor
final class WriteAlertTests: XCTestCase {
    private let suite = "modaNitorTests.\(UUID().uuidString)"
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var defaults: UserDefaults { UserDefaults(suiteName: suite)! }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
    }

    func testActualDurationIncludesEachIntervalOnceAcrossPIDs() throws {
        let stream = Stream()
        XCTAssertTrue(stream.tick(1, rate: 20_000).isEmpty)
        for seconds in [3.5, 11, 2, 20, 12, 11] {
            XCTAssertTrue(stream.tick(seconds, rate: 0.6, helperRate: 0.4).isEmpty)
        }
        let alert = try XCTUnwrap(stream.tick(8, rate: 0.6, helperRate: 0.4).first)
        XCTAssertEqual(alert.seconds, 64)
        XCTAssertEqual(alert.bytes, 64_000_000)
        XCTAssertTrue(alert.target.matches(demo))
        XCTAssertFalse(alert.target.matches(peer))
    }

    func testPeakIdleSubthresholdAndTimeWeightedAverage() throws {
        let stream = Stream()
        stream.tick()
        for _ in 0..<3 {
            XCTAssertTrue(stream.tick(5, rate: 1000).isEmpty)
            XCTAssertTrue(stream.tick(15, rate: 0).isEmpty)
        }
        for _ in 0..<10 { XCTAssertTrue(stream.tick(rate: 0.999999).isEmpty) }
        // 先前的 60 秒也属于滑动窗口，追加一拍后均速已达标。下一组独立检查持续低均速。
        XCTAssertEqual(stream.tick(1, rate: 2).first?.seconds, 61)
        stream.tick(30, rate: 0)
        for _ in 0..<6 {
            XCTAssertTrue(stream.tick(1, rate: 2).isEmpty)
            XCTAssertTrue(stream.tick(9, rate: 0.8).isEmpty)
        }
        XCTAssertTrue(stream.tick(30, rate: 0).isEmpty)
        for rate in [1.2, 0.9, 1.1, 0.8, 0.9] { XCTAssertTrue(stream.tick(rate: rate).isEmpty) }
        XCTAssertEqual(stream.tick(rate: 1.1).first?.bytes, 60_000_000)
    }

    func testWholeWindowIncludesLowFirstIntervalAndNearThresholdJitter() {
        let stream = Stream()
        stream.tick()
        stream.tick(rate: 0.99)
        for _ in 0..<4 { XCTAssertTrue(stream.tick(rate: 1.2).isEmpty) }
        XCTAssertEqual(stream.tick(rate: 1.2).first?.bytes, 69_900_000)
        for _ in 0..<6 { XCTAssertTrue(stream.tick(rate: 0.99).isEmpty) }
        for _ in 0..<5 { XCTAssertTrue(stream.tick().isEmpty) }
        XCTAssertEqual(stream.tick().count, 1)

        let long = Stream()
        long.rule = WriteRule()
        long.tick(0)
        for step in 1...60 {
            let rate = [1.2, 1.2, 0.99, 0.99, 0.99, 1.2][(step - 1) % 6]
            let alerts = long.tick(rate: rate)
            XCTAssertEqual(alerts.map(\.bytes), step == 30 ? [328_500_000] : [])
        }
    }

    func testCoverageAndRateBoundaries() {
        for (rates, count) in [
            ([2, 0.6, 0.6, 2, 0.6, 1], 1), ([2, 0.6, 0.6, 2, 0.5999999, 1], 0),
            ([2, 0.6, 0.6, 2, 0.7, 0.9999999], 0), ([1, 0.9, 0.9, 1, 1.1, 1.0999999], 0)
        ] {
            let stream = Stream()
            stream.tick(0)
            XCTAssertEqual(rates.flatMap { stream.tick(rate: $0) }.count, count)
        }
        let stream = Stream()
        stream.tick(rate: 100)
        stream.total = 0
        stream.tick(rate: 0)
        for _ in 0..<5 { XCTAssertTrue(stream.tick(rate: 1.2).isEmpty) }
        XCTAssertEqual(stream.tick(rate: 1.2).count, 1)
        stream.tick(30, rate: 0.8)
        for _ in 0..<6 { XCTAssertTrue(stream.tick(rate: 2).isEmpty) }
        stream.tick(30, rate: 0.799999)
        for _ in 0..<5 { XCTAssertTrue(stream.tick(rate: 2).isEmpty) }
        XCTAssertEqual(stream.tick(rate: 2).count, 1)
    }

    func testMissedLeaderWriterOrGroupCannotRearm() {
        for omitted: Set<pid_t> in [[10], [11], [10, 11]] {
            let stream = Stream()
            stream.tick(0)
            for _ in 0..<5 { stream.tick(rate: 0, helperRate: 2) }
            XCTAssertEqual(stream.tick(rate: 0, helperRate: 2).count, 1)
            stream.tick(rate: 0)
            for _ in 0..<(omitted.count == 2 ? 10 : 1) { stream.tick(rate: 0, helperRate: 2, omitted: omitted) }
            for _ in 0..<9 { XCTAssertTrue(stream.tick(rate: 0, helperRate: 2).isEmpty) }
            stream.tick(30, rate: 0)
            for _ in 0..<5 { XCTAssertTrue(stream.tick(rate: 0, helperRate: 2).isEmpty) }
            XCTAssertEqual(stream.tick(rate: 0, helperRate: 2).count, 1)
        }
    }

    func testUnreadableOwnerKeepsExternalHelperSeparateFromIndependentTool() {
        let detector = WriteDetector()
        let host = "/Synthetic/Host.app"
        let rates: [pid_t: UInt64] = [10: 0, 11: 2_000_000, 20: 990_000]
        var previous: RawSample?
        for second in stride(from: UInt64(0), through: 130, by: 10) {
            // 第 50、60 秒仅负责进程缺测。第 70 秒整组重启并复用两个 PID。
            let table = rates.keys.map { pid in
                ProcessTableEntry(pid: pid, ppid: 1, uid: 501, started: second >= 70 && pid != 20 ? 2 : 1,
                                  name: pid == 10 ? "Host" : "Tool")
            }
            let raw = Sampler.take(myUID: 501, table: table, exactUsage: { pid in
                if pid == 10, second == 50 || second == 60 { return nil }
                return (0, 0, DiskCounters(read: 0, written: second * rates[pid]!))
            }, taskInfoUsage: { _ in nil }, estimatedUsage: { [:] },
            executablePath: { _, _, name in "/Synthetic/\(name).app/\(name)" }, responsible: { $0 == 11 ? 10 : $0 },
            uptimeNanos: { second * 1_000_000_000 }, hostTicks: { (0, 0) }, pressure: .normal, swapUsed: 0)
            let snapshot = readings(raw, after: previous)
            XCTAssertEqual(snapshot.ownerByPID[11], host)
            XCTAssertEqual(snapshot.ownerByPID[20], "/Synthetic/Tool.app")
            if raw.processes[10] == nil {
                XCTAssertTrue(snapshot.apps.first { $0.id == host }?.leaders.isEmpty == true)
            }
            let interval = DiskInterval(raw, since: previous, owners: snapshot.ownerByPID, at: start + Double(second))
            let alerts = detector.observe(interval, in: snapshot, rule: WriteRule(minutes: 1), ignored: [:])
            let shouldNotify = second == 60 || second == 130
            XCTAssertEqual(alerts.map(\.target.name), shouldNotify ? ["Host"] : [])
            if shouldNotify { XCTAssertEqual(alerts.first?.bytes, 120_000_000) }
            previous = raw
        }
    }

    func testGapsSleepMissingWriterCounterResetAndPIDReuseBreakCandidate() {
        for interruption in 0...4 {
            let stream = Stream()
            stream.tick()
            for _ in 0..<5 { XCTAssertTrue(stream.tick().isEmpty) }
            switch interruption {
            case 0: XCTAssertTrue(stream.tick(31).isEmpty)
            case 1: XCTAssertTrue(stream.tick(sleep: 300).isEmpty)
            case 2:
                XCTAssertTrue(stream.tick(missing: true).isEmpty)
                XCTAssertTrue(stream.tick().isEmpty)
            case 3:
                stream.total = 0
                XCTAssertTrue(stream.tick().isEmpty)
            default:
                stream.started += 1
                XCTAssertTrue(stream.tick(rate: 900).isEmpty)
            }
            for _ in 0..<5 { XCTAssertTrue(stream.tick().isEmpty) }
            XCTAssertEqual(stream.tick().count, 1)
        }
    }

    func testDedupSurvivesJitterAndMissingSamplesUntilObservedRecovery() {
        let stream = Stream()
        stream.tick()
        for _ in 0..<5 { XCTAssertTrue(stream.tick().isEmpty) }
        XCTAssertEqual(stream.tick().count, 1)
        for _ in 0..<10 { XCTAssertTrue(stream.tick().isEmpty) }
        stream.tick(20, rate: 0)
        stream.tick(sleep: 500)
        for _ in 0..<4 { stream.tick(missing: true) }
        for _ in 0..<10 { XCTAssertTrue(stream.tick().isEmpty) }
        stream.tick(29, rate: 0)
        for _ in 0..<8 { XCTAssertTrue(stream.tick().isEmpty) }
        stream.tick(30, rate: 0)
        for _ in 0..<5 { XCTAssertTrue(stream.tick().isEmpty) }
        XCTAssertEqual(stream.tick().count, 1)
        stream.started += 1
        stream.tick()
        for _ in 0..<5 { XCTAssertTrue(stream.tick().isEmpty) }
        XCTAssertEqual(stream.tick().count, 1)
    }

    func testIdleLeaderDoesNotBridgeRestartOfSoleWriter() {
        let stream = Stream()
        stream.tick()
        for _ in 0..<5 { XCTAssertTrue(stream.tick(rate: 0, helperRate: 2).isEmpty) }
        stream.helperStarted += 1
        XCTAssertTrue(stream.tick(rate: 0, helperRate: 900).isEmpty)
        for _ in 0..<5 { XCTAssertTrue(stream.tick(rate: 0, helperRate: 2).isEmpty) }
        XCTAssertEqual(stream.tick(rate: 0, helperRate: 2).first?.seconds, 60)
    }

    func testOptInDenialPreferencesAndMutePersistence() async throws {
        let client = MockNotificationClient()
        let notifications = Notifications(defaults: defaults, client: client)
        XCTAssertFalse(notifications.binding(for: .writes).wrappedValue)
        XCTAssertEqual(notifications.writeRule, WriteRule(megabytes: 1, minutes: 5))
        let stream = Stream()
        stream.notifications = notifications
        client.requestAuthorizationResult = .success(false)
        await notifications.setEnabled(.writes, true)
        XCTAssertTrue(notifications.denied)
        XCTAssertFalse(notifications.binding(for: .writes).wrappedValue)
        for _ in 0..<32 { stream.tick() }
        client.requestAuthorizationResult = .success(true)
        await notifications.setEnabled(.writes, true)
        for _ in 0..<10 { stream.tick() }
        notifications.writeRule = WriteRule(megabytes: 0.5, minutes: 1)
        for _ in 0..<6 { stream.tick() }
        let target = WriteTarget(id: WriteTarget.key(demo), name: "Demo")
        notifications.setIgnored(target, true)
        for _ in 0..<10 { stream.tick() }
        let restored = Notifications(defaults: defaults, client: client)
        XCTAssertTrue(restored.binding(for: .writes).wrappedValue)
        XCTAssertEqual(restored.ignoredWrites, [target.id: "Demo"])
        XCTAssertEqual(restored.writeRule, notifications.writeRule)
        notifications.setIgnored(target, false)
        for _ in 0..<6 { stream.tick(rate: 0.5) }
        try await Task.sleep(for: .milliseconds(10))
        XCTAssertTrue(client.addedRequests.isEmpty)
        stream.tick(rate: 0.5)
        for _ in 0..<100 where client.addedRequests.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(client.addedRequests.count, 1)
        notifications.writeRule = WriteRule(megabytes: 0.4, minutes: 1)
        for _ in 0..<10 { stream.tick() }
        client.status = .denied
        await notifications.refreshAuthorizationStatus()
        stream.started += 1
        for _ in 0..<10 { stream.tick() }
        try await Task.sleep(for: .milliseconds(10))
        XCTAssertEqual(client.addedRequests.count, 1)
    }

    func testDeliveryFailureRetriesAfterFreshWindowAndDoesNotLogAppPath() async throws {
        let client = MockNotificationClient()
        let diagnostics = DiagnosticCenter(directoryURL: folder)
        let notifications = Notifications(defaults: defaults, client: client, diagnostics: diagnostics)
        notifications.writeRule = WriteRule(minutes: 1)
        await notifications.setEnabled(.writes, true)
        let stream = Stream()
        stream.notifications = notifications
        client.addError = NSError(domain: "modaNitorTests", code: 42)
        for _ in 0..<7 { stream.tick() }
        func failure() -> String? {
            diagnostics.recentEntries(levels: [.error], category: "notifications").last?.fields["id"]
        }
        for _ in 0..<100 where failure() == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(failure(), "writes")
        client.addError = nil
        for _ in 0..<5 { stream.tick() }
        try await Task.sleep(for: .milliseconds(10))
        XCTAssertTrue(client.addedRequests.isEmpty)
        stream.tick()
        for _ in 0..<100 where client.addedRequests.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        let first = try XCTUnwrap(client.addedRequests.first)
        stream.tick(30, rate: 0)
        for _ in 0..<6 { stream.tick() }
        for _ in 0..<100 where client.addedRequests.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(client.addedRequests.count, 2)
        XCTAssertNotEqual(client.addedRequests.last?.identifier, first.identifier)
    }

    func testMuteAndRestoreDoNotResetSameNamedApp() {
        let target = WriteTarget(id: WriteTarget.key(demo), name: "Demo")
        let detector = WriteDetector()
        var previous: RawSample?
        var ignored: [String: String] = [:]
        func tick(_ step: Int) -> [WriteAlert] {
            let bytes = UInt64(step * 10_000_000)
            let raw = sample([writer(10, bytes), writer(20, bytes)], at: Double(step * 10))
            let data = readings(raw, after: previous)
            let interval = DiskInterval(raw, since: previous, owners: data.ownerByPID, at: start + Double(step * 10))
            previous = raw
            return detector.observe(interval, in: data, rule: WriteRule(minutes: 1), ignored: ignored)
        }
        for step in 0...4 { XCTAssertTrue(tick(step).isEmpty) }
        ignored[target.id] = target.name
        detector.setIgnored(target, true)
        XCTAssertTrue(tick(5).isEmpty)
        XCTAssertEqual(tick(6).map(\.target.id), [WriteTarget.key(peer)])
        ignored = [:]
        detector.setIgnored(target, false)
        for step in 7...12 { XCTAssertTrue(tick(step).isEmpty) }
        XCTAssertEqual(tick(13).map(\.target), [target])
    }

    func testQueuedAndSubmittedAlertsAcrossRuleChangesAndMute() async throws {
        let target = WriteTarget(id: WriteTarget.key(demo), name: "Demo")
        let client = MockNotificationClient()
        let notifications = Notifications(defaults: defaults, client: client)
        notifications.writeRule = WriteRule(minutes: 1)
        await notifications.setEnabled(.writes, true)
        let stream = Stream()
        stream.notifications = notifications
        for _ in 0..<7 { stream.tick(rate: 2) }
        notifications.writeRule = WriteRule(megabytes: 1.5, minutes: 1)
        for _ in 0..<7 { stream.tick(rate: 2) }
        notifications.setIgnored(target, true)
        notifications.setIgnored(target, false)
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertTrue(client.addedRequests.isEmpty)
        for _ in 0..<7 { stream.tick(rate: 2) }
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(client.addedRequests.count, 1)
        notifications.setIgnored(target, true)
        for _ in 0..<8 { stream.tick(rate: 2) }
        notifications.setIgnored(target, false)
        for _ in 0..<7 { stream.tick(rate: 2) }
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(client.addedRequests.count, 1)
        stream.tick(30, rate: 0)
        for _ in 0..<6 { stream.tick(rate: 2) }
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(client.addedRequests.count, 2)
    }

    func testMountedDiskSearchClearsOnResponseAndManualSearchReleasesFocus() async throws {
        _ = NSApplication.shared
        let client = MockNotificationClient()
        let notifications = Notifications(defaults: defaults, client: client, activateApp: {})
        let monitor = Monitor(defaults: defaults, logURL: folder.appendingPathComponent("log"),
                              historyURL: folder.appendingPathComponent("history.sqlite"),
                              workspaceNotificationCenter: NotificationCenter()) { previous, _, _, _, now in
            let t = UInt64(now.timeIntervalSince(start))
            let raw = sample([writer(10, t * 500_000), writer(11, t * 1_500_000), writer(20, t * 100_000)], at: Double(t))
            return (raw, readings(raw, after: previous), false)
        }
        let controller = AppController(monitor: monitor, defaults: defaults, notifications: notifications)
        notifications.onOpenPage = { [weak controller] in controller?.page = $0 }
        controller.page = .disk
        controller.query = "PID 20"
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 790, height: 720),
                              styleMask: .borderless, backing: .buffered, defer: false)
        let host = NSHostingView(rootView: SettingsView(controller: controller, monitor: monitor))
        window.contentView = host
        func render() async throws {
            try await Task.sleep(for: .milliseconds(150))
            host.layoutSubtreeIfNeeded()
            host.displayIfNeeded()
        }
        await monitor.tick(now: start)
        await monitor.tick(now: start + 10)
        try await render()
        let target = WriteTarget(id: WriteTarget.key(demo), name: "Demo")
        notifications.handleNotificationResponse(identifier: "writes:\(UUID()):\(target.id)", title: target.name)
        try await render()
        XCTAssertEqual(controller.writeFocus, target)
        XCTAssertEqual(controller.query, "")
        let report = DiskReport(total: monitor.disk.today, buckets: monitor.disk.recent, end: start + 10)
        let apps = DiskApp.ranked(report, measured: monitor.disk.measured, names: [:], query: controller.query,
                                  column: .writeRate, ascending: false, focus: controller.writeFocus)
        XCTAssertEqual(apps.map(\.id), [demo])
        XCTAssertEqual(Set(apps.first?.processes.map(\.id.identity.pid) ?? []), [10, 11])
        XCTAssertEqual(DiskChart(report: report, range: .live, app: apps.first, process: nil).total.written, 20e6)
        controller.query = "PID 20"
        try await render()
        XCTAssertNil(controller.writeFocus)
        await monitor.stop()?.value
    }

    func testMonitorWakeDeliveryAndRoutingToExactAppAfterExit() async throws {
        let center = NotificationCenter()
        let client = MockNotificationClient()
        let notifications = Notifications(defaults: defaults, client: client, activateApp: {})
        let monitor = Monitor(defaults: defaults, logURL: folder.appendingPathComponent("log"),
                              historyURL: folder.appendingPathComponent("history.sqlite"),
                              workspaceNotificationCenter: center) { previous, _, _, _, now in
            let time = now.timeIntervalSince(start)
            var list = [writer(20, UInt64(time))]
            if time < 130 { list.append(writer(10, UInt64(time * 2e6))) }
            let raw = sample(list, at: time)
            return (raw, readings(raw, after: previous), false)
        }
        let controller = AppController(monitor: monitor, defaults: defaults, notifications: notifications)
        notifications.onOpenPage = { [weak controller] in controller?.page = $0 }
        notifications.writeRule = WriteRule(minutes: 1)
        await notifications.setEnabled(.writes, true)
        for t in stride(from: 0.0, through: 50, by: 10) { await monitor.tick(now: start + t) }
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        for t in stride(from: 60.0, through: 110, by: 10) { await monitor.tick(now: start + t) }
        XCTAssertTrue(client.addedRequests.isEmpty)
        await monitor.tick(now: start + 122)
        await monitor.tick(now: start + 132)
        let request = try XCTUnwrap(client.addedRequests.first)
        XCTAssertEqual(client.addedRequests.count, 1)
        XCTAssertFalse(request.identifier.contains(demo))
        XCTAssertEqual(request.content.title, "Demo")
        XCTAssertTrue(request.content.body.contains("124 MB"))
        XCTAssertTrue(request.content.body.contains("2.0 MB/s"))
        XCTAssertTrue(request.content.body.contains("1 分 2 秒") || request.content.body.contains("1 min 2 s"))
        controller.query = "other"
        let oldID = controller.diskOpenID
        notifications.handleNotificationResponse(identifier: request.identifier, title: request.content.title)
        XCTAssertEqual(controller.page, .disk)
        XCTAssertEqual(controller.query, "")
        XCTAssertNotEqual(controller.diskOpenID, oldID)
        let focus = try XCTUnwrap(controller.writeFocus)
        let report = DiskReport(total: monitor.disk.today, buckets: monitor.disk.recent, end: start + 132)
        let apps = DiskApp.ranked(report, measured: monitor.disk.measured, names: [:], query: "",
                                  column: .written, ascending: false, focus: focus)
        XCTAssertEqual(apps.map(\.id), [demo])
        XCTAssertNil(apps.first?.amounts.rate)
        XCTAssertTrue(TraceTarget(app: demo, name: focus.name, process: nil).members(in: monitor.snapshot).isEmpty)
        XCTAssertNil(controller.fileTrace.target)
        XCTAssertNil(controller.fileTrace.task)
        controller.page = .general
        XCTAssertNil(controller.writeFocus)
        await monitor.stop()?.value
    }
}
