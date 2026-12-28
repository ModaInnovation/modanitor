import AppKit
import ModaDiagnostics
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
    var detector = WriteDetector()
    var notifications: Notifications?

    @MainActor @discardableResult
    func tick(_ seconds: Double = 10, rate: Double = 1, helperRate: Double = 0, missing: Bool = false,
              sleep: Double = 0) -> [WriteAlert] {
        let oldDate = date
        uptime += seconds
        date += seconds + sleep
        total += UInt64((seconds * rate * 1e6).rounded())
        helper += UInt64((seconds * helperRate * 1e6).rounded())
        let raw = sample([writer(10, missing ? nil : total, started: started),
                          writer(11, helper, started: helperStarted)], at: uptime)
        let snapshot = readings(raw, after: previous)
        let interval = DiskInterval(raw, since: previous, owners: snapshot.ownerByPID, at: date, previousDate: oldDate)
        previous = raw
        if let notifications {
            notifications.updateWrites(interval, in: snapshot)
            return []
        }
        return detector.observe(interval, in: snapshot, rule: WriteRule(minutes: 1), ignored: [:])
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
        for _ in 0..<6 {
            XCTAssertTrue(stream.tick(1, rate: 2).isEmpty)
            XCTAssertTrue(stream.tick(9, rate: 0.8).isEmpty)
        }
        XCTAssertTrue(stream.tick(30, rate: 0).isEmpty)
        for rate in [1.2, 0.9, 1.1, 0.8, 0.9] { XCTAssertTrue(stream.tick(rate: rate).isEmpty) }
        XCTAssertEqual(stream.tick(rate: 1.1).first?.bytes, 60_000_000)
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
        var detector = WriteDetector()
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
