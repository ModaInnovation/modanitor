import AppKit
import Darwin
import Foundation
import ModaAppCore
import ModaDiagnostics
import os
import UserNotifications
import XCTest
@testable import modaNitor

let gigabyte: UInt64 = 1 << 30

func process(_ pid: pid_t, _ path: String, ppid: pid_t = 1, owner: pid_t? = nil, uid: uid_t = 501, started: UInt64 = 1,
             cpu: UInt64 = 0, memory: UInt64 = gigabyte, estimated: Bool = false) -> ProcessReading {
    ProcessReading(pid: pid, ppid: ppid, uid: uid, started: started, path: path, responsible: owner ?? pid,
                   cpuNanos: cpu, memory: memory, estimated: estimated)
}

func sample(_ list: [ProcessReading], at seconds: Double = 0, busy: UInt64 = 0, total: UInt64 = 0) -> RawSample {
    RawSample(uptimeNanos: UInt64(seconds * 1e9), processes: Dictionary(uniqueKeysWithValues: list.map { ($0.pid, $0) }),
              hostTicks: (busy, total), pressure: .normal, swapUsed: 0)
}

func snapshot(_ apps: [AppUsage] = [], owners: [pid_t: String] = [:], busy: Double = 0.2, pressure: MemoryPressure = .normal,
              blockers: [SleepBlocker] = [], power: PowerState = PowerState(), hot: Bool = false) -> Snapshot {
    Snapshot(apps: apps, ownerByPID: owners, busy: busy, pressure: pressure, swapUsed: 0, totalMemory: 36 * gigabyte,
             coreCount: 14, blockers: blockers, power: power, hot: hot)
}

final class CoreTests: XCTestCase {
    private let vm = "/System/Library/Frameworks/Virtualization.framework/Versions/A/XPCServices/com.apple.Virtualization.VirtualMachine.xpc/Contents/MacOS/com.apple.Virtualization.VirtualMachine"

    override func setUp() { ModaLocale.shared.preference = .chinese }

    private func groups(_ list: [ProcessReading], since: RawSample? = nil, at: Double = 0) -> [String: AppUsage] {
        let result = Usage.group(sample(list, at: at), since: since, arguments: { _ in [] })
        return Dictionary(uniqueKeysWithValues: result.apps.map { ($0.id, $0) })
    }

    // MARK: 归属

    func testVirtualMachineBelongsToTheAppThatStartedIt() {
        let docker = "/Applications/Docker.app/Contents/MacOS/com.docker.backend"
        let raw = sample([process(10, docker), process(11, vm, owner: 10, memory: 4 * gigabyte)])
        let grouped = Usage.group(raw, since: nil, arguments: { _ in [] })
        let result = Dictionary(uniqueKeysWithValues: grouped.apps.map { ($0.id, $0) })
        XCTAssertEqual(result.count, 1)
        let app = result["/Applications/Docker.app"]
        XCTAssertEqual(app?.memory, 5 * gigabyte)
        XCTAssertEqual(app?.vmMemory, 4 * gigabyte)
        XCTAssertEqual(app.map { Usage.chain(for: $0, in: raw.processes, arguments: { _ in [] }) }, ["com.docker.backend", "VirtualMachine"])
        XCTAssertEqual(app?.isSystem, false)
    }

    func testNestedHelpersMergeIntoOutermostBundle() {
        let helper = "/Applications/A.app/Contents/Frameworks/A Helper.app/Contents/MacOS/A Helper"
        XCTAssertEqual(groups([process(1000, "/Applications/A.app/Contents/MacOS/A"), process(1001, helper)]).keys.sorted(), ["/Applications/A.app"])
    }

    func testChainStartsFromWhoeverOpenedTheLargestProcess() {
        let bundle = "/Applications/C.app/Contents/MacOS/"
        let raw = sample([process(10, bundle + "Updater"), process(20, bundle + "C"), process(21, bundle + "Renderer", owner: 20, memory: 3 * gigabyte)])
        let app = Usage.group(raw, since: nil, arguments: { _ in [] }).apps.first
        XCTAssertEqual(app.map { Usage.chain(for: $0, in: raw.processes, arguments: { _ in [] }) }, ["C", "Renderer"])
    }

    func testExitedOwnerFallsBackToTheProcessItself() {
        XCTAssertEqual(groups([process(20, "/opt/tool", owner: 999)]).keys.sorted(), ["/opt/tool"])
    }

    func testSystemPaths() {
        XCTAssertTrue(Usage.isSystemPath("/usr/libexec/logd"))
        XCTAssertTrue(Usage.isSystemPath("/System/Library/CoreServices/Finder.app"))
        XCTAssertTrue(Usage.isSystemPath("kernel_task"))
        XCTAssertFalse(Usage.isSystemPath("/System/Applications/Calendar.app"))
        XCTAssertFalse(Usage.isSystemPath("/opt/homebrew/bin/node"))
    }

    func testScriptsShowTheirOwnName() {
        XCTAssertEqual(Usage.displayName(path: "/bin/bash", arguments: ["/bin/bash", "/x/moda-runner.sh"]), "moda-runner.sh")
        XCTAssertEqual(Usage.displayName(path: "/bin/zsh", arguments: ["-zsh"]), "zsh")
        XCTAssertEqual(Usage.displayName(path: "/bin/bash", arguments: ["bash", "-c", "echo hi"]), "bash")
    }

    // MARK: 处理器

    func testCoresUseTimeBetweenSamples() {
        let before = sample([process(10, "/opt/a", cpu: 1_000_000_000)])
        XCTAssertEqual(groups([process(10, "/opt/a", cpu: 5_000_000_000)], since: before, at: 2)["/opt/a"]?.cores ?? 0, 2, accuracy: 0.001)
    }

    func testReusedPIDDoesNotInheritCPU() {
        let before = sample([process(10, "/opt/a", started: 1, cpu: 0)])
        XCTAssertEqual(groups([process(10, "/opt/a", started: 2, cpu: 9_000_000_000)], since: before, at: 1)["/opt/a"]?.cores, 0)
    }

    func testBusyFraction() {
        XCTAssertEqual(Usage.busyFraction(sample([], busy: 60, total: 200), since: sample([], busy: 10, total: 100)), 0.5)
        XCTAssertEqual(Usage.busyFraction(sample([], busy: 5, total: 90), since: sample([], busy: 10, total: 100)), 0)
    }

    func testParsePS() {
        let parsed = Sampler.parsePS("  1  2048 123:45.50\n 77 10 0:00.01\nbad line\n")
        XCTAssertEqual(parsed[1]?.memory, 2048 * 1024)
        XCTAssertEqual(parsed[1]?.cpu, 7_425_500_000_000)
        XCTAssertEqual(parsed.count, 2)
    }

    func testUsageHeaderCyclesAndResetsOnColumnChange() {
        let initial = UsageSort(byCPU: false)
        for cpu in [true, false] {
            let descending = initial.next(byCPU: cpu)
            XCTAssertEqual(descending, UsageSort(byCPU: cpu, ascending: false))
            let ascending = descending.next(byCPU: cpu)
            XCTAssertEqual(ascending, UsageSort(byCPU: cpu, ascending: true))
            XCTAssertEqual(ascending.next(byCPU: cpu), initial)
            XCTAssertEqual(ascending.next(byCPU: !cpu), UsageSort(byCPU: !cpu, ascending: false))
        }
    }

    func testUsageSortKeepsAppAndProcessOrderAndMeterScaleConsistent() throws {
        let before = sample([process(10, "/opt/A"), process(11, "/opt/B"), process(12, "/opt/C")])
        let after = sample([
            process(10, "/opt/A", cpu: 1_000_000_000, memory: 4 * gigabyte),
            process(11, "/opt/B", cpu: 2_000_000_000, memory: gigabyte),
            process(12, "/opt/C", cpu: 1_000_000_000, memory: 4 * gigabyte)
        ], at: 1)
        let apps = Usage.group(after, since: before, arguments: { _ in [] }).apps
        let processes = apps.flatMap(\.processes)
        for cpu in [true, false] {
            let expected = cpu ? ["B", "A", "C"] : ["A", "C", "B"]
            let descending = UsageSort(byCPU: cpu)
            XCTAssertEqual(apps.sorted(by: descending.precedes).map(\.name), expected)
            let ascending = UsageSort(byCPU: cpu, ascending: true)
            let sorted = apps.reversed().sorted(by: ascending.precedes)
            XCTAssertEqual(sorted.map(\.name), cpu ? ["A", "C", "B"] : ["B", "A", "C"])
            XCTAssertEqual(processes.sorted(by: ascending.precedes).map(\.name), sorted.map(\.name))
            XCTAssertEqual(ascending.share(of: try XCTUnwrap(sorted.first), in: sorted), cpu ? 0.5 : 0.25)
            XCTAssertEqual(ascending.share(of: try XCTUnwrap(sorted.last), in: sorted), 1)
        }
    }

    // MARK: 诊断

    private func app(_ path: String, memory: UInt64 = gigabyte, vmMemory: UInt64 = 0) -> AppUsage {
        var list = [process(10, path, memory: memory - vmMemory)]
        if vmMemory > 0 { list.append(process(11, vm, owner: 10, memory: vmMemory)) }
        return groups(list).values.first!
    }

    func testQuietMacHasNothingToReport() {
        let report = Diagnosis.report(snapshot(), slow: nil)
        XCTAssertEqual(report.title, "运行正常")
        XCTAssertTrue(report.findings.isEmpty)
    }

    func testSleepBlockerNeedsAnHourAndCanBeDismissed() {
        let now = Date(), remote = app("/Applications/R.app/Contents/MacOS/R")
        func report(_ age: TimeInterval, dismissed: Set<String> = []) -> Report {
            Diagnosis.report(snapshot([remote], owners: [10: remote.id], blockers: [SleepBlocker(pid: 10, since: now - age, reason: "")]),
                             slow: nil, dismissed: dismissed, now: now)
        }
        XCTAssertTrue(report(3599).findings.isEmpty)
        let finding = report(54420).findings.first
        XCTAssertEqual(finding?.title, "R 让 Mac 不能自动休眠")
        XCTAssertEqual(finding?.detail, "已经持续 15 小时 7 分钟。")
        XCTAssertTrue(report(54420, dismissed: [finding!.id]).findings.isEmpty)
    }

    func testSlowReportNamesTheLargestAndCannotBeDismissed() {
        let big = app("/Applications/Big.app/Contents/MacOS/Big", memory: 14 * gigabyte), small = app("/opt/small")
        let report = Diagnosis.report(snapshot([small, big], pressure: .warning), slow: .memory, dismissed: ["slow"])
        XCTAssertEqual(report.title, "内存紧张，Big 占得最多")
        XCTAssertEqual(report.findings.map(\.id), ["slow"])
        XCTAssertEqual(report.findings.first?.quitID, big.id)
    }

    func testSystemProcessIsNeverOfferedForQuitting() {
        let system = app("/usr/libexec/logd", memory: 20 * gigabyte)
        XCTAssertNil(Diagnosis.report(snapshot([system], pressure: .critical), slow: .memory).findings.first?.quitID)
        XCTAssertNil(MainActor.assumeIsolated { Quitter.target(for: system, running: []) })
    }

    func testCommandLineToolIsQuittableOnlyWhenUnambiguousAndMine() {
        MainActor.assumeIsolated {
            let mine = groups([process(10, "/opt/tool", uid: getuid())]).values.first!
            let other = groups([process(10, "/opt/tool", uid: getuid() + 1)]).values.first!
            let two = groups([process(10, "/opt/tool", uid: getuid()), process(11, "/opt/tool", uid: getuid())]).values.first!
            let me = groups([process(getpid(), "/opt/tool", uid: getuid())]).values.first!
            XCTAssertNotNil(Quitter.target(for: mine, running: []))
            for app in [other, two, me] { XCTAssertNil(Quitter.target(for: app, running: [])) }
        }
    }

    func testPowerFindings() {
        var power = PowerState(hasBattery: true, pluggedIn: true, percent: 100, adapterWatts: 50)
        XCTAssertEqual(Diagnosis.report(snapshot(power: power), slow: nil, performanceCores: 10).findings.map(\.id), ["adapter"])
        XCTAssertTrue(Diagnosis.report(snapshot(power: power), slow: nil, performanceCores: 4).findings.isEmpty)
        power.batteryMilliamps = -900
        XCTAssertEqual(Diagnosis.report(snapshot(power: power), slow: nil, performanceCores: 10).findings.map(\.id), ["drain"])
        power.pluggedIn = false; power.adapterWatts = nil
        XCTAssertTrue(Diagnosis.report(snapshot(power: power), slow: nil, performanceCores: 10).findings.isEmpty)
    }

    func testWattsOnChargerAndOnBattery() {
        let telemetry: [String: Any] = ["SystemPowerIn": 45524, "SystemLoad": 43794]
        let charging = Power.watts(["Voltage": 13011, "Amperage": 133, "PowerTelemetryData": telemetry], pluggedIn: true)
        XCTAssertEqual(charging.input, 45.524)
        XCTAssertEqual(charging.load, 43.794)
        // 放电电流以无符号数返回。拔掉后不能再用停在旧值的充电器读数。
        let battery = Power.watts(["Voltage": 12000, "Amperage": NSNumber(value: UInt64(bitPattern: -1500)), "PowerTelemetryData": telemetry], pluggedIn: false)
        XCTAssertEqual(battery.input, 0)
        XCTAssertEqual(battery.load, 18)
        XCTAssertNil(Power.watts([:], pluggedIn: true).load)
    }

    func testVirtualMachineFindingAndSlowPriority() {
        XCTAssertEqual(Diagnosis.report(snapshot([app("/opt/tart", memory: 9 * gigabyte, vmMemory: 8 * gigabyte)]), slow: nil).findings.count, 1)
        XCTAssertEqual(Diagnosis.slowKind(snapshot(busy: 0.95, pressure: .warning)), .memory)
        XCTAssertEqual(Diagnosis.slowKind(snapshot(busy: 0.95)), .cpu)
        XCTAssertEqual(Diagnosis.slowKind(snapshot(hot: true)), .heat)
        XCTAssertNil(Diagnosis.slowKind(snapshot(busy: 0.89)))
    }

    func testAssertionParsing() {
        let since = Date()
        let base: [String: Any] = ["AssertType": "PreventUserIdleSystemSleep", "AssertStartWhen": since, "AssertName": "x"]
        XCTAssertEqual(Power.parse(base, pid: 5)?.pid, 5)
        XCTAssertEqual(Power.parse(base.merging(["AssertionOnBehalfOfPID": 9]) { $1 }, pid: 5)?.pid, 9)
        XCTAssertNil(Power.parse(base.merging(["AssertType": "UserIsActive"]) { $1 }, pid: 5))
        XCTAssertEqual(Power.parseMaximumCapacity(Data(#"{"SPPowerDataType":[{},{"sppower_battery_health_info":{"sppower_battery_health_maximum_capacity":"92%"}}]}"#.utf8)), "92%")
    }

    // MARK: 卡顿记录

    private let start = Date(timeIntervalSince1970: 1_000_000)

    private func feed(_ log: inout SlowdownLog, _ kind: SlowKind?, _ range: StrideThrough<Double>, _ usage: [String: Double] = ["A": 1]) {
        for second in range { _ = log.feed(kind, usage: usage, at: start + second) }
    }

    func testShortSpikeIsIgnored() {
        var log = SlowdownLog()
        feed(&log, .cpu, stride(from: 0, through: 10, by: 5))
        feed(&log, nil, stride(from: 15, through: 60, by: 5))
        XCTAssertNil(log.current)
        XCTAssertTrue(log.events.isEmpty)
    }

    func testSlowdownKeepsRealStartAndMainCause() {
        var log = SlowdownLog()
        feed(&log, .memory, stride(from: 0, through: 20, by: 5), ["A": 1, "B": 3])
        XCTAssertEqual(log.current?.cause, "B")
        feed(&log, nil, stride(from: 25, through: 35, by: 5))
        feed(&log, .memory, stride(from: 40, through: 60, by: 5), ["A": 1, "B": 3])
        feed(&log, nil, stride(from: 65, through: 95, by: 5))
        XCTAssertEqual(log.events, [Slowdown(start: start, end: start + 60, kind: .memory, cause: "B")])
        XCTAssertNil(log.current)
    }

    func testSleepGapSplitsSlowdown() {
        var log = SlowdownLog()
        feed(&log, .cpu, stride(from: 0, through: 20, by: 5))
        XCTAssertNil(log.events.first)
        XCTAssertTrue(log.feed(.cpu, usage: ["A": 1], at: start + 3600))
        XCTAssertEqual(log.events.first?.end, start + 20)
        XCTAssertNil(log.current)

        var calmLog = SlowdownLog()
        feed(&calmLog, .memory, stride(from: 0, through: 20, by: 5))
        XCTAssertTrue(calmLog.feed(nil, usage: [:], at: start + 3600))
        XCTAssertEqual(calmLog.events.first?.end, start + 20)
        XCTAssertNil(calmLog.current)

        var pendingLog = SlowdownLog()
        feed(&pendingLog, .cpu, stride(from: 0, through: 5, by: 5))
        XCTAssertFalse(pendingLog.feed(.cpu, usage: ["A": 1], at: start + 3600))
        XCTAssertTrue(pendingLog.events.isEmpty)
    }

    func testLogRoundTripAndCorruptFile() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("log.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let log = SlowdownLog(events: [Slowdown(start: start, end: start + 60, kind: .heat, cause: "A")])
        try log.save(to: url)
        XCTAssertEqual(SlowdownLog.load(from: url).events, log.events)
        try Data("bad".utf8).write(to: url)
        XCTAssertTrue(SlowdownLog.load(from: url).events.isEmpty)
    }

    // MARK: 通知与格式

    func testNotificationsDoNotRepeat() {
        MainActor.assumeIsolated {
            let suite = "modaNitorTests.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            XCTAssertTrue(Notifications(defaults: defaults).pending(Report(slow: .cpu, title: "", detail: "", findings: []), now: start).isEmpty)
            defaults.set(true, forKey: "notifySlow"); defaults.set(true, forKey: "notifySleep")
            let notifications = Notifications(defaults: defaults)
            let blocker = Finding(id: "sleep:a", level: .warning, title: "", detail: "", target: .sleep, quitID: nil)
            let busy = Report(slow: .cpu, title: "", detail: "", findings: [blocker]), calm = Report(slow: nil, title: "", detail: "", findings: [])
            XCTAssertEqual(notifications.pending(busy, now: start).map(\.id), ["slow", "sleep:a"])
            XCTAssertTrue(notifications.pending(busy, now: start + 599).isEmpty)
            XCTAssertEqual(notifications.pending(busy, now: start + 600).map(\.id), ["slow"])
            XCTAssertTrue(notifications.pending(calm, now: start + 601).isEmpty)
            XCTAssertEqual(notifications.pending(busy, now: start + 602).map(\.id), ["sleep:a"])
        }
    }

    func testFormats() {
        XCTAssertEqual(Format.chinese("UU远程 让 Mac 不能休眠"), "UU远程让 Mac 不能休眠")
        XCTAssertEqual(Format.chinese("Docker 占了 4 GB"), "Docker 占了 4 GB")
        XCTAssertEqual(Format.memory(gigabyte / 2), "512 MB")
        XCTAssertEqual(Format.duration(30), "1 分钟")
        XCTAssertEqual(Format.duration(90_000), "1 天 1 小时")
        ModaLocale.shared.preference = .english
        XCTAssertEqual(Format.duration(3660), "1 hour 1 minute")
        XCTAssertEqual(Format.shortDuration(85_800), "23 h 50 min")
        XCTAssertEqual(Format.cores(1), "1.0 core")
    }

    // MARK: P0 通知与采样

    @MainActor func testNotificationDelegateAuthRefreshAndRouting() async {
        let suite = "modaNitorTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let client = MockNotificationClient()
        client.status = .denied
        let center = NotificationCenter()
        let diagDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: diagDir) }
        let diagnostics = DiagnosticCenter(directoryURL: diagDir)
        var activations = 0
        var opened: [Page] = []
        let notifications = Notifications(
            defaults: defaults,
            client: client,
            diagnostics: diagnostics,
            notificationCenter: center,
            activateApp: { activations += 1 }
        )
        notifications.onOpenPage = { opened.append($0) }
        notifications.start()
        XCTAssertTrue(client.delegate === notifications)
        await waitUntil { notifications.denied }
        XCTAssertTrue(notifications.denied)

        client.status = .authorized
        center.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        await waitUntil { !notifications.denied }
        XCTAssertFalse(notifications.denied)

        client.status = .denied
        center.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        await waitUntil { notifications.denied }
        XCTAssertTrue(notifications.denied)

        XCTAssertEqual(Notifications.presentationOptions, [.banner, .sound])
        notifications.handleNotificationResponse(identifier: "slow")
        notifications.handleNotificationResponse(identifier: "sleep:/Applications/R.app")
        notifications.handleNotificationResponse(identifier: Notifications.testIdentifier)
        notifications.handleNotificationResponse(identifier: "other")
        XCTAssertEqual(activations, 4)
        XCTAssertEqual(opened, [.slowdowns, .sleep, .general])
    }

    @MainActor func testNotificationDefersStoreUntilAuthorizedAndHonorsToggleOff() async {
        let suite = "modaNitorTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let client = MockNotificationClient()
        var pendingContinuation: CheckedContinuation<Bool, Never>?
        client.requestAuthorizationHandler = { _ in
            await withCheckedContinuation { pendingContinuation = $0 }
        }
        let notifications = Notifications(defaults: defaults, client: client)
        let enableSlow = Task { @MainActor in await notifications.setEnabled(.slow, true) }
        await waitUntil { pendingContinuation != nil }
        XCTAssertFalse(defaults.bool(forKey: Notifications.Kind.slow.rawValue))
        XCTAssertFalse(notifications.binding(for: .slow).wrappedValue)
        XCTAssertTrue(notifications.pending(Report(slow: .cpu, title: "Slow", detail: "Detail", findings: []), now: start).isEmpty)

        pendingContinuation?.resume(returning: true)
        pendingContinuation = nil
        await enableSlow.value
        XCTAssertTrue(defaults.bool(forKey: Notifications.Kind.slow.rawValue))
        XCTAssertTrue(notifications.binding(for: .slow).wrappedValue)
        XCTAssertFalse(notifications.denied)

        let enableSleep = Task { @MainActor in await notifications.setEnabled(.sleep, true) }
        await waitUntil { pendingContinuation != nil }
        await notifications.setEnabled(.sleep, false)
        pendingContinuation?.resume(returning: true)
        await enableSleep.value
        XCTAssertFalse(defaults.bool(forKey: Notifications.Kind.sleep.rawValue))
        XCTAssertFalse(notifications.binding(for: .sleep).wrappedValue)
    }

    @MainActor func testNotificationSoundTestButtonAndErrorLogging() async {
        let suite = "modaNitorTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.set(true, forKey: Notifications.Kind.slow.rawValue)
        defer { defaults.removePersistentDomain(forName: suite) }
        let client = MockNotificationClient()
        let diagDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: diagDir) }
        let diagnostics = DiagnosticCenter(directoryURL: diagDir)
        let notifications = Notifications(defaults: defaults, client: client, diagnostics: diagnostics)

        notifications.update(with: Report(slow: .cpu, title: "CPU", detail: "High", findings: []), now: start)
        await waitUntil { client.addedRequests.count == 1 }
        XCTAssertEqual(client.addedRequests.first?.content.sound, .default)

        let sent = await notifications.sendTestNotification()
        XCTAssertTrue(sent)
        XCTAssertEqual(client.addedRequests.last?.identifier, Notifications.testIdentifier)
        XCTAssertEqual(client.addedRequests.last?.content.sound, .default)

        client.requestAuthorizationResult = .success(false)
        let countBeforeDenied = client.addedRequests.count
        let sentWhenDenied = await notifications.sendTestNotification()
        XCTAssertFalse(sentWhenDenied)
        XCTAssertTrue(notifications.denied)
        XCTAssertEqual(client.addedRequests.count, countBeforeDenied)

        client.addError = NSError(domain: "modaNitorTests", code: 42, userInfo: [NSLocalizedDescriptionKey: "delivery boom"])
        let delivered = await notifications.deliver(id: "slow", title: "CPU", body: "High").value
        XCTAssertFalse(delivered)
        let errors = diagnostics.recentEntries(levels: [.error], category: "notifications")
        XCTAssertEqual(errors.last?.event, "delivery_failed")
        XCTAssertEqual(errors.last?.fields["id"], "slow")
    }

    func testSamplerSkipsExactUsageAndBackgroundPSForOtherUID() {
        let table = [
            ProcessTableEntry(pid: 10, ppid: 1, uid: 501, started: 1, name: "mine"),
            ProcessTableEntry(pid: 1, ppid: 0, uid: 0, started: 1, name: "launchd"),
        ]
        var exactCalls: [pid_t] = []
        var psCalls = 0
        var order: [String] = []
        let idle = Sampler.take(
            includeEstimated: false,
            myUID: 501,
            table: table,
            exactUsage: { pid in exactCalls.append(pid); order.append("exact"); return (100, 200, DiskCounters(read: 30, written: 40)) },
            taskInfoUsage: { _ in nil },
            estimatedUsage: { psCalls += 1; order.append("ps"); return [1: (10, 50)] },
            executablePath: { pid, _, _ in "/bin/\(pid)" },
            responsible: { $0 },
            uptimeNanos: { order.append("uptime"); return 100 },
            hostTicks: { order.append("hostTicks"); return (1, 2) },
            pressure: .normal,
            swapUsed: 0
        )
        XCTAssertEqual(exactCalls, [10])
        XCTAssertEqual(psCalls, 0)
        XCTAssertEqual(order, ["exact", "uptime", "hostTicks"])
        XCTAssertEqual(idle.processes[10]?.estimated, false)
        XCTAssertEqual(idle.processes[10]?.source, .exact)
        XCTAssertEqual(idle.processes[10]?.disk, DiskCounters(read: 30, written: 40))
        XCTAssertNil(idle.processes[1])

        exactCalls = []
        order = []
        let active = Sampler.take(
            includeEstimated: true,
            myUID: 501,
            table: table,
            exactUsage: { pid in exactCalls.append(pid); order.append("exact"); return (100, 200, DiskCounters(read: 30, written: 40)) },
            taskInfoUsage: { _ in nil },
            estimatedUsage: { psCalls += 1; order.append("ps"); return [1: (10, 50)] },
            executablePath: { pid, _, _ in "/bin/\(pid)" },
            responsible: { $0 },
            uptimeNanos: { order.append("uptime"); return 200 },
            hostTicks: { order.append("hostTicks"); return (1, 2) },
            pressure: .normal,
            swapUsed: 0
        )
        XCTAssertEqual(exactCalls, [10])
        XCTAssertEqual(psCalls, 1)
        XCTAssertEqual(order, ["exact", "ps", "uptime", "hostTicks"])
        XCTAssertEqual(active.processes[1]?.estimated, true)
        XCTAssertEqual(active.processes[1]?.source, .ps)
        XCTAssertNil(active.processes[1]?.disk)
        XCTAssertEqual(active.estimatedUptimeNanos, 200)
    }

    func testSamplerUsesTaskInfoFallbackWithoutPS() {
        let table = [ProcessTableEntry(pid: 20, ppid: 1, uid: 501, started: 1, name: "tool")]
        var psCalls = 0
        let sample = Sampler.take(
            includeEstimated: true,
            myUID: 501,
            table: table,
            exactUsage: { _ in nil },
            taskInfoUsage: { _ in (123, 456) },
            estimatedUsage: { psCalls += 1; return [:] },
            executablePath: { _, _, _ in "/usr/bin/tool" },
            responsible: { $0 },
            uptimeNanos: { 100 },
            hostTicks: { (0, 0) },
            pressure: .normal,
            swapUsed: 0
        )
        XCTAssertEqual(psCalls, 0)
        XCTAssertEqual(sample.processes[20]?.estimated, true)
        XCTAssertEqual(sample.processes[20]?.source, .taskInfo)
        XCTAssertNil(sample.processes[20]?.disk)
        XCTAssertEqual(sample.processes[20]?.cpuNanos, 123)
        XCTAssertEqual(sample.processes[20]?.memory, 456)
    }

    func testSamplerReusesCachedEstimatedAndThrottlesRefresh() {
        let table = [
            ProcessTableEntry(pid: 1, ppid: 0, uid: 0, started: 100, name: "launchd"),
            ProcessTableEntry(pid: 2, ppid: 0, uid: 0, started: 200, name: "reused"),
            ProcessTableEntry(pid: 3, ppid: 1, uid: 501, started: 300, name: "missing"),
        ]
        var psCalls = 0
        let cache = PSCache(
            readings: [
                ProcessIdentity(pid: 1, started: 100): PSCachedReading(cpuNanos: 50, memory: 500, cores: 0.25),
                ProcessIdentity(pid: 2, started: 100): PSCachedReading(cpuNanos: 70, memory: 700, cores: 0.5),
            ],
            uptimeNanos: 99,
            refreshedAt: start
        )
        let sample = Sampler.take(
            includeEstimated: false,
            psCache: cache,
            myUID: 501,
            table: table,
            exactUsage: { _ in nil },
            taskInfoUsage: { _ in nil },
            estimatedUsage: { psCalls += 1; return [:] },
            executablePath: { pid, _, _ in "/sbin/\(pid)" },
            responsible: { $0 },
            uptimeNanos: { 150 },
            hostTicks: { (0, 0) },
            pressure: .normal,
            swapUsed: 0
        )
        XCTAssertEqual(psCalls, 0)
        XCTAssertEqual(sample.processes[1]?.memory, 500)
        XCTAssertEqual(sample.processes[1]?.estimated, true)
        XCTAssertEqual(sample.processes[1]?.source, .ps)
        XCTAssertEqual(sample.processes[1]?.cachedCores, 0.25)
        XCTAssertNil(sample.processes[2])
        XCTAssertEqual(sample.unreadable, [ProcessIdentity(pid: 3, started: 300)])
        XCTAssertEqual(sample.estimatedUptimeNanos, 99)

        XCTAssertFalse(Monitor.shouldRefreshEstimated(isWatched: false, isSlowdownActive: false, lastRefresh: nil, now: start))
        XCTAssertFalse(Monitor.shouldRefreshEstimated(isWatched: false, isSlowdownActive: false, lastRefresh: start - 100, now: start))
        XCTAssertTrue(Monitor.shouldRefreshEstimated(isWatched: true, isSlowdownActive: false, lastRefresh: nil, now: start))
        XCTAssertFalse(Monitor.shouldRefreshEstimated(isWatched: true, isSlowdownActive: false, lastRefresh: start, now: start + Monitor.psFallbackInterval - 1))
        XCTAssertTrue(Monitor.shouldRefreshEstimated(isWatched: true, isSlowdownActive: false, lastRefresh: start, now: start + Monitor.psFallbackInterval))
        XCTAssertTrue(Monitor.shouldRefreshEstimated(isWatched: false, isSlowdownActive: true, lastRefresh: nil, now: start))
        XCTAssertFalse(Monitor.shouldRefreshEstimated(isWatched: false, isSlowdownActive: true, lastRefresh: start, now: start + Monitor.psFallbackInterval - 1))
        XCTAssertTrue(Monitor.shouldRefreshEstimated(isWatched: false, isSlowdownActive: true, lastRefresh: start, now: start + Monitor.psFallbackInterval))
    }

    func testPSSteadyCPURateAcrossCachedTicksAndHistory() throws {
        let entry = [ProcessTableEntry(pid: 88, ppid: 1, uid: 0, started: 1, name: "WindowServer")]
        var psCalls = 0
        func take(_ includePS: Bool, cache: PSCache?, at seconds: UInt64, cpuSeconds: UInt64) -> RawSample {
            Sampler.take(
                includeEstimated: includePS,
                psCache: cache,
                myUID: 501,
                table: entry,
                exactUsage: { _ in nil },
                taskInfoUsage: { _ in nil },
                estimatedUsage: { psCalls += 1; return [88: (cpuSeconds * 1_000_000_000, 100 << 20)] },
                executablePath: { _, _, _ in "/System/Library/WindowServer" },
                responsible: { $0 },
                uptimeNanos: { seconds * 1_000_000_000 },
                hostTicks: { (seconds, seconds * 2) },
                pressure: .normal,
                swapUsed: 0
            )
        }
        let raw0 = take(true, cache: nil, at: 0, cpuSeconds: 10)
        var cache = Monitor.makePSCache(from: raw0, at: start)
        let raw30 = take(true, cache: cache, at: 30, cpuSeconds: 25)
        cache = Monitor.makePSCache(from: raw30, at: start + 30)
        XCTAssertEqual(psCalls, 2)

        var previous = raw0
        let firstGroup = Usage.group(raw30, since: previous, arguments: { _ in [] })
        XCTAssertEqual(try XCTUnwrap(firstGroup.apps.first).cores, 0.5, accuracy: 0.001)
        previous = raw30

        var accumulator = MinuteAccumulator()
        let baseMinute = Date(timeIntervalSince1970: 1_800_000_000)
        for offset in stride(from: 33, through: 57, by: 3) {
            let cached = take(false, cache: cache, at: UInt64(offset), cpuSeconds: 0)
            let grouped = Usage.group(cached, since: previous, arguments: { _ in [] })
            XCTAssertEqual(try XCTUnwrap(grouped.apps.first).cores, 0.5, accuracy: 0.001)
            _ = accumulator.add(grouped.apps, at: baseMinute + Double(offset - 33))
            previous = cached
        }
        XCTAssertEqual(psCalls, 2)
        let flushed = try XCTUnwrap(accumulator.flush())
        XCTAssertEqual(try XCTUnwrap(flushed.rows.values.first).cores, 0.5, accuracy: 0.001)

        let raw60 = take(true, cache: cache, at: 60, cpuSeconds: 25)
        let decayed = Usage.group(raw60, since: previous, arguments: { _ in [] })
        XCTAssertEqual(try XCTUnwrap(decayed.apps.first).cores, 0.0, accuracy: 0.001)
        XCTAssertEqual(psCalls, 3)
    }

    func testTaskInfoUsesNormalElapsedWhilePSCacheActive() throws {
        let table = [
            ProcessTableEntry(pid: 1, ppid: 0, uid: 0, started: 1, name: "launchd"),
            ProcessTableEntry(pid: 20, ppid: 1, uid: 501, started: 1, name: "tool"),
        ]
        let stalePS = PSCache(
            readings: [ProcessIdentity(pid: 1, started: 1): PSCachedReading(cpuNanos: 10_000_000_000, memory: 500, cores: 0.4)],
            uptimeNanos: 0,
            refreshedAt: start
        )
        let raw1 = Sampler.take(
            includeEstimated: false,
            psCache: stalePS,
            myUID: 501,
            table: table,
            exactUsage: { _ in nil },
            taskInfoUsage: { _ in (1_000_000_000, 100) },
            estimatedUsage: { XCTFail("unexpected ps"); return [:] },
            executablePath: { pid, _, _ in "/opt/\(pid)" },
            responsible: { $0 },
            uptimeNanos: { 10_000_000_000 },
            hostTicks: { (0, 0) },
            pressure: .normal,
            swapUsed: 0
        )
        let raw2 = Sampler.take(
            includeEstimated: false,
            psCache: stalePS,
            myUID: 501,
            table: table,
            exactUsage: { _ in nil },
            taskInfoUsage: { _ in (2_500_000_000, 100) },
            estimatedUsage: { XCTFail("unexpected ps"); return [:] },
            executablePath: { pid, _, _ in "/opt/\(pid)" },
            responsible: { $0 },
            uptimeNanos: { 13_000_000_000 },
            hostTicks: { (0, 0) },
            pressure: .normal,
            swapUsed: 0
        )
        let apps = Dictionary(uniqueKeysWithValues: Usage.group(raw2, since: raw1, arguments: { _ in [] }).apps.map { ($0.id, $0) })
        XCTAssertEqual(try XCTUnwrap(apps["/opt/20"]).cores, 0.5, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(apps["/opt/1"]).cores, 0.4, accuracy: 0.001)

        let rebuilt = Monitor.makePSCache(from: raw2, at: start + 13)
        XCTAssertNotNil(rebuilt.readings[ProcessIdentity(pid: 1, started: 1)])
        XCTAssertNil(rebuilt.readings[ProcessIdentity(pid: 20, started: 1)])
    }

    func testEstimatedTriggerCoversWatchedAndSlowdownWhileIdleStaysZeroFork() {
        let base = sample([], at: 0, busy: 0, total: 100)
        func run(
            watched: Bool,
            slowActive: Bool,
            cache: PSCache?,
            pressure: MemoryPressure = .normal,
            busy: UInt64 = 20,
            now: Date = start
        ) -> (calls: [Bool], refreshed: Bool) {
            var calls: [Bool] = []
            let (_, _, refreshed) = Monitor.sample(
                since: base,
                hot: false,
                isWatched: watched,
                isSlowdownActive: slowActive,
                psCache: cache,
                now: now,
                take: { includePS, _ in
                    calls.append(includePS)
                    return RawSample(uptimeNanos: 3_000_000_000, processes: [:], hostTicks: (busy, 200), pressure: pressure, swapUsed: 0)
                },
                blockers: { [] },
                power: { PowerState() }
            )
            return (calls, refreshed)
        }

        let idle = run(watched: false, slowActive: false, cache: nil)
        XCTAssertEqual(idle.calls, [false])
        XCTAssertFalse(idle.refreshed)

        let suddenMemory = run(watched: false, slowActive: false, cache: nil, pressure: .warning)
        XCTAssertEqual(suddenMemory.calls, [false, true])
        XCTAssertTrue(suddenMemory.refreshed)

        let suddenCPU = run(watched: false, slowActive: false, cache: nil, busy: 95)
        XCTAssertEqual(suddenCPU.calls, [false, true])
        XCTAssertTrue(suddenCPU.refreshed)

        let freshCache = PSCache(readings: [:], uptimeNanos: 0, refreshedAt: start)
        let throttledSlow = run(watched: false, slowActive: true, cache: freshCache, pressure: .warning, now: start + 10)
        XCTAssertEqual(throttledSlow.calls, [false])
        XCTAssertFalse(throttledSlow.refreshed)
    }

    @MainActor func testNotificationCatchDoesNotClobberNewerEnable() async {
        let suite = "modaNitorTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let client = MockNotificationClient()
        var attempts = 0
        client.requestAuthorizationHandler = { _ in
            attempts += 1
            if attempts == 1 {
                throw NSError(domain: "modaNitorTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "transient"])
            }
            return true
        }
        var statusContinuation: CheckedContinuation<UNAuthorizationStatus, Never>?
        client.authorizationStatusHandler = {
            await withCheckedContinuation { statusContinuation = $0 }
        }
        let notifications = Notifications(defaults: defaults, client: client)
        let first = Task { @MainActor in await notifications.setEnabled(.slow, true) }
        await waitUntil { statusContinuation != nil }

        await notifications.setEnabled(.slow, true)
        XCTAssertTrue(defaults.bool(forKey: Notifications.Kind.slow.rawValue))
        statusContinuation?.resume(returning: .denied)
        await first.value

        XCTAssertTrue(defaults.bool(forKey: Notifications.Kind.slow.rawValue))
        XCTAssertTrue(notifications.binding(for: .slow).wrappedValue)
        XCTAssertFalse(notifications.denied)
    }

    @MainActor func testNotificationOldStatusCannotOverrideNewQueryOrGrant() async {
        let suite = "modaNitorTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let client = MockNotificationClient()
        let notifications = Notifications(defaults: defaults, client: client)
        for enable in [false, true] {
            var pending: CheckedContinuation<UNAuthorizationStatus, Never>?
            client.authorizationStatusHandler = { await withCheckedContinuation { pending = $0 } }
            let old = Task { await notifications.refreshAuthorizationStatus() }
            await waitUntil { pending != nil }
            client.authorizationStatusHandler = nil
            client.status = .authorized
            if enable { await notifications.setEnabled(.writes, true) }
            else { await notifications.refreshAuthorizationStatus() }
            pending?.resume(returning: .denied)
            await old.value
            XCTAssertFalse(notifications.denied)
        }
    }

    func testPathCacheKeyedByIdentityAndPrunes() {
        let cache = Sampler.PathCache()
        var calls = 0
        XCTAssertEqual(cache.path(for: 10, started: 1, name: "a") { _ in calls += 1; return "/a" }, "/a")
        XCTAssertEqual(cache.path(for: 10, started: 1, name: "a") { _ in calls += 1; return "/b" }, "/a")
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(cache.path(for: 10, started: 2, name: "b") { _ in calls += 1; return "/b" }, "/b")
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(cache.path(for: 10, started: 2, name: "newexec") { _ in calls += 1; return "/newexec" }, "/newexec")
        XCTAssertEqual(calls, 3)
        XCTAssertNil(cache.path(for: 11, started: 1, name: "gone") { _ in calls += 1; return nil })
        XCTAssertNil(cache.path(for: 11, started: 1, name: "gone") { _ in calls += 1; return "/c" })
        XCTAssertEqual(calls, 4)
        cache.prune(keeping: [
            PathCacheKey(pid: 10, started: 2, name: "newexec"),
            PathCacheKey(pid: 11, started: 1, name: "gone")
        ])
        XCTAssertEqual(cache.count, 1)
        XCTAssertEqual(cache.path(for: 11, started: 1, name: "gone") { _ in calls += 1; return "/c" }, "/c")
        XCTAssertEqual(cache.path(for: 10, started: 2, name: "newexec") { _ in calls += 1; return nil }, "/newexec")
        XCTAssertEqual(calls, 5)
    }

    func testBundleNameCacheInvalidatesOnLocaleChange() {
        let center = NotificationCenter()
        let state = OSAllocatedUnfairLock(initialState: (calls: 0, label: "First"))
        let cache = BundleNameCache(notificationCenter: center) { _ in
            state.withLock {
                $0.calls += 1
                return $0.label
            }
        }
        XCTAssertEqual(cache.name(for: "/Applications/Demo.app"), "First")
        XCTAssertEqual(cache.name(for: "/Applications/Demo.app"), "First")
        XCTAssertEqual(state.withLock(\.calls), 1)
        state.withLock { $0.label = "Second" }
        center.post(name: ModaLocale.changedNotification, object: nil)
        XCTAssertEqual(cache.name(for: "/Applications/Demo.app"), "Second")
        XCTAssertEqual(state.withLock(\.calls), 2)
    }

    func testBundleNameCacheIgnoresStaleWriteAfterInvalidation() {
        let center = NotificationCenter()
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let cache = BundleNameCache(notificationCenter: center) { _ in
            let current = calls.withLock {
                $0 += 1
                return $0
            }
            if current == 1 {
                center.post(name: ModaLocale.changedNotification, object: nil)
                return "Stale"
            }
            return "Fresh"
        }
        XCTAssertEqual(cache.name(for: "/Applications/Demo.app"), "Stale")
        XCTAssertEqual(cache.name(for: "/Applications/Demo.app"), "Fresh")
        XCTAssertEqual(cache.name(for: "/Applications/Demo.app"), "Fresh")
        XCTAssertEqual(calls.withLock { $0 }, 2)
    }

    func testLazyUsageChainSkipsArgumentsDuringGrouping() throws {
        let raw = sample([
            process(10, "/bin/bash", ppid: 1, owner: 20),
            process(20, "/Applications/App.app/Contents/MacOS/App", ppid: 10, owner: 20),
            process(21, "/Applications/App.app/Contents/MacOS/Worker", ppid: 20, owner: 20, memory: 3 * gigabyte),
        ])
        var argumentCalls: [pid_t] = []
        let grouped = Usage.group(raw, since: nil, arguments: { pid in
            argumentCalls.append(pid)
            return ["bash", "/x/runner.sh"]
        }, bundleName: { _ in "App" })
        XCTAssertTrue(argumentCalls.isEmpty)
        let app = try XCTUnwrap(grouped.apps.first { $0.id == "/Applications/App.app" })
        let chain = Usage.chain(for: app, in: raw.processes) { pid in
            argumentCalls.append(pid)
            return ["bash", "/x/runner.sh"]
        }
        XCTAssertEqual(chain, ["runner.sh", "App", "Worker"])
        XCTAssertEqual(argumentCalls, [10])
    }

    func testUnbundledCLIGroupingSkipsArguments() throws {
        let raw = sample([process(10, "/opt/homebrew/bin/node", memory: 200 << 20)])
        var argumentCalls: [pid_t] = []
        let grouped = Usage.group(raw, since: nil, arguments: { pid in
            argumentCalls.append(pid)
            return ["node", "/x/server.js"]
        })
        XCTAssertTrue(argumentCalls.isEmpty)
        let app = try XCTUnwrap(grouped.apps.first)
        XCTAssertEqual(app.id, "/opt/homebrew/bin/node")
        XCTAssertEqual(app.name, "node")
        let chain = Usage.chain(for: app, in: raw.processes) { pid in
            argumentCalls.append(pid)
            return ["node", "/x/server.js"]
        }
        XCTAssertEqual(chain, ["server.js"])
        XCTAssertEqual(argumentCalls, [10])
    }

    func testGroupingKeepsAppAndProcessTotalsAligned() throws {
        let before = sample([
            process(10, "/Applications/A.app/Contents/MacOS/A", cpu: 0, memory: 100 << 20),
            process(11, "/Applications/A.app/Contents/MacOS/Helper", owner: 10, cpu: 0, memory: 80 << 20),
            process(12, "/Applications/A.app/Contents/MacOS/Helper", owner: 10, cpu: 0, memory: 40 << 20),
        ])
        let after = sample([
            process(10, "/Applications/A.app/Contents/MacOS/A", cpu: 2_000_000_000, memory: 120 << 20),
            process(11, "/Applications/A.app/Contents/MacOS/Helper", owner: 10, cpu: 1_000_000_000, memory: 90 << 20),
            process(12, "/Applications/A.app/Contents/MacOS/Helper", owner: 10, cpu: 1_000_000_000, memory: 50 << 20),
        ], at: 2)
        let app = try XCTUnwrap(Usage.group(after, since: before, arguments: { _ in [] }).apps.first)
        XCTAssertEqual(app.memory, (120 + 90 + 50) << 20)
        XCTAssertEqual(app.cores, 2, accuracy: 0.001)
        XCTAssertEqual(app.count, 3)
        XCTAssertEqual(app.processes.reduce(UInt64(0)) { $0 + $1.memory }, app.memory)
        XCTAssertEqual(app.processes.reduce(0.0) { $0 + $1.cores }, app.cores, accuracy: 0.001)
        let helper = try XCTUnwrap(app.processes.first { $0.name == "Helper" })
        XCTAssertEqual(helper.count, 2)
        XCTAssertEqual(helper.memory, (90 + 50) << 20)
        XCTAssertEqual(helper.cores, 1, accuracy: 0.001)
        XCTAssertEqual(app.largest.pid, 10)
    }

    @MainActor func testMonitorSleepWakeClearsPreviousAndPreventsPostWakeSpike() async {
        let suite = "modaNitorTests.\(UUID().uuidString)", defaults = UserDefaults(suiteName: suite)!
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
        let center = NotificationCenter(), seenNil = OSAllocatedUnfairLock(initialState: [Bool]())
        let monitor = Monitor(defaults: defaults, logURL: folder.appendingPathComponent("log.json"),
                              historyURL: folder.appendingPathComponent("history.sqlite"), workspaceNotificationCenter: center) { before, _, _, _, _ in
            seenNil.withLock { $0.append(before == nil) }
            let raw = sample([process(10, "/opt/a", memory: 200 << 20)], at: before == nil ? 1 : 2, busy: before == nil ? 10 : 90, total: 100)
            return (raw, snapshot(Usage.group(raw, since: before, arguments: { _ in [] }).apps, busy: before == nil ? 0 : 0.2), false)
        }
        let t1 = await monitor.tick(); XCTAssertFalse(t1); XCTAssertTrue(monitor.hasPreviousSample)
        let t2 = await monitor.tick(); XCTAssertTrue(t2)
        center.post(name: NSWorkspace.willSleepNotification, object: nil); XCTAssertFalse(monitor.hasPreviousSample)
        let t3 = await monitor.tick(); XCTAssertFalse(t3)
        center.post(name: NSWorkspace.didWakeNotification, object: nil); XCTAssertFalse(monitor.hasPreviousSample)
        let t4 = await monitor.tick(); XCTAssertFalse(t4)
        let t5 = await monitor.tick(); XCTAssertTrue(t5)
        XCTAssertEqual(seenNil.withLock { $0 }, [true, false, true, true, false])
    }

    @MainActor func testMonitorStopFlushesWithoutBlockingMainThread() async throws {
        let suite = "modaNitorTests.\(UUID().uuidString)", defaults = UserDefaults(suiteName: suite)!
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let historyURL = folder.appendingPathComponent("history.sqlite")
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
        let monitor = Monitor(defaults: defaults, logURL: folder.appendingPathComponent("log.json"),
                              historyURL: historyURL, workspaceNotificationCenter: NotificationCenter()) { _, _, _, _, _ in
            let raw = sample([process(10, "/Applications/Demo.app/Contents/MacOS/Demo", memory: 256 << 20)], at: 1)
            return (raw, snapshot(Usage.group(raw, since: nil, arguments: { _ in [] }).apps), false)
        }
        let now = Date(); await monitor.tick(now: now); await monitor.tick(now: now + 1)
        let flushTask = monitor.stop(); XCTAssertNotNil(flushTask); XCTAssertNil(monitor.stop())
        await flushTask?.value
        let saved = try await HistoryStore(url: historyURL).apps(since: now - 120)
        XCTAssertEqual(saved.map(\.id), ["/Applications/Demo.app"])
        let quickFlush = await AppController.waitForShutdown(Task {}, timeout: .milliseconds(200))
        XCTAssertTrue(quickFlush)
        let slow = Task<Void, Never> { try? await Task.sleep(for: .seconds(10)) }; let begin = ContinuousClock.now
        let slowFlush = await AppController.waitForShutdown(slow, timeout: .milliseconds(50))
        XCTAssertFalse(slowFlush)
        XCTAssertLessThan(ContinuousClock.now - begin, .milliseconds(500)); slow.cancel()
    }

    @MainActor func testMonitorStopDiscardsInFlightTickAndBlocksRestart() async {
        let suite = "modaNitorTests.\(UUID().uuidString)", defaults = UserDefaults(suiteName: suite)!
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
        let entered = OSAllocatedUnfairLock(initialState: false), release = DispatchSemaphore(value: 0)
        var updates = 0
        let monitor = Monitor(defaults: defaults, logURL: folder.appendingPathComponent("log.json"),
                              historyURL: folder.appendingPathComponent("history.sqlite"), workspaceNotificationCenter: NotificationCenter()) { _, _, _, _, _ in
            entered.withLock { $0 = true }
            _ = release.wait(timeout: .now() + 2)
            let raw = sample([process(10, "/opt/a", memory: 256 << 20)], at: 1)
            return (raw, snapshot(Usage.group(raw, since: nil, arguments: { _ in [] }).apps), false)
        }
        monitor.onUpdate = { updates += 1 }
        let inFlight = Task { @MainActor in await monitor.tick() }
        await waitUntil { entered.withLock { $0 } }
        _ = monitor.stop()
        release.signal()
        let published = await inFlight.value
        XCTAssertFalse(published)
        XCTAssertFalse(monitor.hasPreviousSample)
        XCTAssertNil(monitor.snapshot)
        XCTAssertEqual(updates, 0)
        monitor.start()
        let afterStop = await monitor.tick()
        XCTAssertFalse(afterStop)
        XCTAssertNil(monitor.snapshot)
    }

    func testDevToolClassificationAndFalsePositives() {
        let cases: [(String, [String], DevToolKind)] = [
            ("/opt/homebrew/bin/claude", [], .claude), ("/Users/u/.local/share/claude/versions/2.1.12", [], .claude),
            ("/usr/local/bin/node", ["node", "/opt/lib/node_modules/@openai/codex/bin/codex.js"], .codex),
            ("/tmp/codex-aarch64-apple-darwin", [], .codex), ("/opt/codex/bin/cli", [], .codex),
            ("/opt/homebrew/bin/opencode", [], .opencode), ("/usr/local/bin/node", ["node", "/app/node_modules/next/dist/bin/next", "dev"], .next),
            ("/usr/local/bin/node", ["node", "/app/node_modules/next/dist/server/lib/start-server.js"], .next),
            ("/usr/local/bin/node", ["next-server (v15.1.0)"], .next),
            ("/usr/local/bin/node", ["node", "--no-warnings", "--enable-source-maps", "--max-old-space-size=4096", "--inspect", "--require", "./p.js", "/app/node_modules/.bin/next", "dev"], .next),
            ("/usr/local/bin/node", ["node", "/app/node_modules/.bin/vite"], .vite), ("/opt/homebrew/bin/uv", ["uv", "run", "pytest"], .uv),
            ("/opt/homebrew/bin/python3.12", ["python3.12", "-m", "http.server"], .python), ("/usr/local/bin/node", ["node", "/app/server.js"], .node),
            ("/opt/homebrew/bin/qemu-system-aarch64", [], .qemu), ("/opt/homebrew/bin/tart", [], .tart),
            ("/usr/bin/swift-frontend", [], .swift), ("/Users/a/.cargo/bin/cargo", [], .cargo), ("/opt/homebrew/bin/go", [], .go),
        ]
        for (path, args, expected) in cases { XCTAssertEqual(DevAttribution.classify(path: path, arguments: args)?.kind, expected, path) }
        let labeledCases: [(String, [String], DevToolKind, String)] = [
            ("/opt/homebrew/bin/python3.12", ["python3.12", "-m", "http.server"], .python, "Python · http.server"),
            ("/opt/homebrew/bin/python3", ["python3", "agent.py", "--model", "claude"], .python, "Python · agent.py"),
            ("/opt/homebrew/bin/python3", ["python3", "eval.py", "--model", "codex"], .python, "Python · eval.py"),
            ("/usr/local/bin/node", ["node", "server.js", "--mode", "next"], .node, "Node.js · server.js"),
            ("/opt/homebrew/bin/uv", ["uv", "run", "pytest", "-k", "next"], .uv, "uv"),
            ("/opt/homebrew/bin/python3", ["python3", "-c", "print('a.py')"], .python, "Python"),
            ("/usr/local/bin/node", ["node", "-e", "require('./a.js')"], .node, "Node.js"),
            ("/usr/local/bin/node", ["node", "--eval", "import('next')"], .node, "Node.js"),
        ]
        for (path, args, kind, label) in labeledCases {
            XCTAssertEqual(DevAttribution.classify(path: path, arguments: args), DevToolMatch(kind: kind, label: label), args.joined(separator: " "))
        }
        for nonMatch in ["/Applications/Google Chrome.app/Contents/MacOS/Google Chrome", "/Applications/Ghostty.app/Contents/MacOS/Ghostty",
                         "/Applications/Goodnotes.app/Contents/MacOS/Goodnotes", "/usr/local/bin/nextcloud", "/usr/libexec/uvcassistant",
                         "/Applications/SwiftBar.app/Contents/MacOS/SwiftBar", "/usr/libexec/logd"] {
            XCTAssertNil(DevAttribution.classify(path: nonMatch), nonMatch)
        }
    }

    func testSafeTerminateEligibilityGuards() {
        let myUID = getuid(), myPID = getpid()
        let leader = process(100, "/Applications/Term.app/Contents/MacOS/Term", uid: myUID)
        let child = process(200, "/opt/homebrew/bin/node", ppid: 100, owner: 100, uid: myUID)
        let grouped = Usage.group(sample([leader, child]), since: nil, arguments: { _ in [] })
        let app = grouped.apps.first { $0.id == "/Applications/Term.app" }!
        XCTAssertTrue(DevAttribution.canTerminate(child, in: app, ownerByPID: grouped.ownerByPID, myUID: myUID, myPID: myPID))
        for bad in [process(0, child.path, ppid: 100, owner: 100, uid: myUID), process(1, child.path, ppid: 100, owner: 100, uid: myUID),
                    process(-5, child.path, ppid: 100, owner: 100, uid: myUID), process(myPID, child.path, ppid: 100, owner: 100, uid: myUID),
                    process(201, child.path, ppid: 100, owner: 100, uid: myUID + 1), process(202, "/usr/libexec/node", ppid: 100, owner: 100, uid: myUID), leader] {
            XCTAssertFalse(DevAttribution.canTerminate(bad, in: app, ownerByPID: [bad.pid: app.id], myUID: myUID, myPID: myPID))
        }
        let sysApp = groups([process(50, "/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder", uid: myUID)]).values.first!
        XCTAssertFalse(DevAttribution.canTerminate(child, in: sysApp, ownerByPID: [child.pid: sysApp.id], myUID: myUID, myPID: myPID))
        XCTAssertFalse(DevAttribution.canTerminate(child, in: app, ownerByPID: [:], myUID: myUID, myPID: myPID))
        var signals: [(pid_t, Int32)] = []
        XCTAssertFalse(DevAttribution.terminate(leader, in: app, ownerByPID: grouped.ownerByPID, myUID: myUID, myPID: myPID, isAlive: { _, _ in true }, sendSignal: { signals.append(($0, $1)); return 0 }))
        XCTAssertTrue(DevAttribution.terminate(child, in: app, ownerByPID: grouped.ownerByPID, myUID: myUID, myPID: myPID, isAlive: { _, _ in false }, sendSignal: { signals.append(($0, $1)); return 0 }))
        XCTAssertTrue(signals.isEmpty)
        XCTAssertTrue(DevAttribution.terminate(child, in: app, ownerByPID: grouped.ownerByPID, myUID: myUID, myPID: myPID, isAlive: { _, _ in true }, sendSignal: { signals.append(($0, $1)); return 0 }))
        XCTAssertEqual(signals.map(\.0), [200]); XCTAssertEqual(signals.map(\.1), [SIGTERM])
        XCTAssertTrue(DevAttribution.terminate(child, in: app, ownerByPID: grouped.ownerByPID, myUID: myUID, myPID: myPID, isAlive: { _, _ in true }, sendSignal: { _, _ in -1 }, lastError: { ESRCH }))
        XCTAssertFalse(DevAttribution.terminate(child, in: app, ownerByPID: grouped.ownerByPID, myUID: myUID, myPID: myPID, isAlive: { _, _ in true }, sendSignal: { _, _ in -1 }, lastError: { EPERM }))

        let claudeGUI = process(300, "/Applications/Claude.app/Contents/MacOS/Claude", uid: myUID)
        let claudeHelper = process(301, "/Applications/Claude.app/Contents/Frameworks/Claude Helper.app/Contents/MacOS/Claude Helper", ppid: 300, owner: 300, uid: myUID)
        let claudeCLI = process(302, "/opt/homebrew/bin/claude", ppid: 300, owner: 300, uid: myUID)
        let claudeRaw = sample([claudeGUI, claudeHelper, claudeCLI])
        let claudeGroup = Usage.group(claudeRaw, since: nil, arguments: { _ in [] })
        let inspected = DevAttribution.inspect(app: claudeGroup.apps[0], processes: claudeRaw.processes, ownerByPID: claudeGroup.ownerByPID,
                                               myUID: myUID, myPID: myPID, arguments: { _ in [] }, workingDirectory: { _ in nil }, listeningPorts: { _ in [] })
        XCTAssertEqual(inspected.map(\.pid), [302])
    }

    func testLibprocParsersHandleEmptyAndDeniedGracefully() {
        var vnode = proc_vnodepathinfo(); let vnodeSize = Int32(MemoryLayout<proc_vnodepathinfo>.stride)
        XCTAssertNil(DevAttribution.parseWorkingDirectory(from: vnode, returnSize: 0))
        XCTAssertNil(DevAttribution.parseWorkingDirectory(from: vnode, returnSize: vnodeSize - 1))
        XCTAssertNil(DevAttribution.parseWorkingDirectory(from: vnode, returnSize: vnodeSize))
        withUnsafeMutableBytes(of: &vnode.pvi_cdir.vip_path) { buf in for (i, b) in "/tmp/demo".utf8.enumerated() { buf[i] = b } }
        XCTAssertEqual(DevAttribution.parseWorkingDirectory(from: vnode, returnSize: vnodeSize), "/tmp/demo")
        let sockSize = Int32(MemoryLayout<socket_fdinfo>.stride)
        func v4Sock(_ addr: String, state: Int32 = TSI_S_LISTEN, kind: Int32 = Int32(SOCKINFO_TCP), port: UInt16 = 3000) -> socket_fdinfo {
            var s = socket_fdinfo(); s.psi.soi_kind = kind; s.psi.soi_family = AF_INET
            s.psi.soi_proto.pri_tcp.tcpsi_state = state
            s.psi.soi_proto.pri_tcp.tcpsi_ini.insi_lport = Int32(port.bigEndian)
            s.psi.soi_proto.pri_tcp.tcpsi_ini.insi_laddr.ina_46.i46a_addr4.s_addr = inet_addr(addr)
            return s
        }
        func v6Sock(_ bytes: [UInt8]) -> socket_fdinfo {
            var s = socket_fdinfo(); s.psi.soi_kind = Int32(SOCKINFO_TCP); s.psi.soi_family = AF_INET6
            s.psi.soi_proto.pri_tcp.tcpsi_state = TSI_S_LISTEN
            s.psi.soi_proto.pri_tcp.tcpsi_ini.insi_lport = Int32(UInt16(3000).bigEndian)
            withUnsafeMutableBytes(of: &s.psi.soi_proto.pri_tcp.tcpsi_ini.insi_laddr.ina_6) { buf in for (i, b) in bytes.enumerated() { buf[i] = b } }
            return s
        }
        XCTAssertNil(DevAttribution.parseListeningTCPPort(from: v4Sock("127.0.0.1"), returnSize: 0))
        for addr in ["0.0.0.0", "127.0.0.1", "127.42.0.1"] {
            let parsed = DevAttribution.parseListeningTCPPort(from: v4Sock(addr), returnSize: sockSize)
            XCTAssertEqual(parsed, ListeningPort(port: 3000, isLocalhost: true), addr)
            XCTAssertEqual(parsed?.displayText, "localhost:3000")
        }
        let lan4 = DevAttribution.parseListeningTCPPort(from: v4Sock("192.168.1.10"), returnSize: sockSize)
        XCTAssertEqual(lan4, ListeningPort(port: 3000, isLocalhost: false)); XCTAssertEqual(lan4?.displayText, ":3000")
        for bytes: [UInt8] in [
            Array(repeating: 0, count: 16),
            Array(repeating: 0, count: 15) + [1],
            Array(repeating: 0, count: 10) + [0xFF, 0xFF, 0, 0, 0, 0],
            Array(repeating: 0, count: 10) + [0xFF, 0xFF, 127, 0, 0, 1],
        ] {
            XCTAssertEqual(DevAttribution.parseListeningTCPPort(from: v6Sock(bytes), returnSize: sockSize), ListeningPort(port: 3000, isLocalhost: true))
        }
        for bytes: [UInt8] in [
            Array(repeating: 0, count: 10) + [0xFF, 0xFF, 192, 168, 1, 10],
            [0x20, 0x01, 0x0d, 0xb8] + Array(repeating: 0, count: 11) + [1],
        ] {
            XCTAssertEqual(DevAttribution.parseListeningTCPPort(from: v6Sock(bytes), returnSize: sockSize), ListeningPort(port: 3000, isLocalhost: false))
        }
        XCTAssertNil(DevAttribution.parseListeningTCPPort(from: v4Sock("127.0.0.1", state: TSI_S_CLOSED), returnSize: sockSize))
        XCTAssertNil(DevAttribution.parseListeningTCPPort(from: v4Sock("127.0.0.1", kind: Int32(SOCKINFO_UN)), returnSize: sockSize))
        XCTAssertNil(DevAttribution.parseListeningTCPPort(from: v4Sock("127.0.0.1", port: 0), returnSize: sockSize))
        XCTAssertNil(DevAttribution.workingDirectory(for: -1)); XCTAssertEqual(DevAttribution.listeningPorts(for: -1), []); XCTAssertEqual(DevAttribution.listeningPorts(for: 0), [])
        XCTAssertNil(DevAttribution.shortPath("   ")); XCTAssertEqual(DevAttribution.shortPath("/Users/u", home: "/Users/u"), "~")
        XCTAssertEqual(DevAttribution.shortPath("/Users/u/code/app", home: "/Users/u"), "~/code/app")
        XCTAssertEqual(DevAttribution.shortPath("/Users/u/a/b/c/modanitor/feat", home: "/Users/u"), "~/…/modanitor/feat")
        XCTAssertEqual(DevAttribution.shortPath("/opt/a/b/c/server", home: "/Users/u"), "/…/c/server")
    }

    func testPopoverTelemetryAndMenuBarReadout() {
        let a = groups([process(1, "/opt/idle", memory: gigabyte)]).values.first!, b = groups([process(2, "/opt/heavy", memory: 8 * gigabyte)]).values.first!
        let c = Usage.group(sample([process(3, "/opt/cpu", cpu: 8_000_000_000, memory: gigabyte)], at: 1),
                            since: sample([process(3, "/opt/cpu", cpu: 0, memory: gigabyte)], at: 0), arguments: { _ in [] }).apps[0]
        let d = groups([process(4, "/opt/mid", memory: 4 * gigabyte)]).values.first!
        let snap = Snapshot(apps: [a, b, c, d], ownerByPID: [:], busy: 0.25, pressure: .normal, swapUsed: 1 << 30, totalMemory: 32 * gigabyte, coreCount: 10,
                            blockers: [], power: PowerState(hasBattery: true, pluggedIn: true, charging: true, percent: 85, loadWatts: 22),
                            hot: false, memoryUsed: 16 * gigabyte, thermal: .nominal)
        XCTAssertEqual(PopoverTelemetry.topApps(from: snap).map(\.id), ["/opt/cpu", "/opt/heavy", "/opt/mid"])
        let calm = Diagnosis.report(snap, slow: nil), slow = Diagnosis.report(snap, slow: .cpu)
        XCTAssertEqual(MenuBarReadout.title(snapshot: snap, report: calm, enabled: false), "")
        XCTAssertEqual(MenuBarReadout.title(snapshot: snap, report: calm, enabled: true), "25% · 16G")
        ModaLocale.shared.preference = .chinese
        XCTAssertEqual(MenuBarReadout.title(snapshot: snap, report: slow, enabled: true), "变慢"); XCTAssertEqual(PopoverTelemetry.thermalLabel(.nominal), "正常")
        XCTAssertEqual(PopoverTelemetry.thermalDetail(.nominal), "散热良好"); XCTAssertEqual(PopoverTelemetry.thermalDetail(.fair), "未降速"); XCTAssertEqual(PopoverTelemetry.thermalDetail(.serious), "正在降速")
        ModaLocale.shared.preference = .english
        XCTAssertEqual(MenuBarReadout.title(snapshot: snap, report: slow, enabled: true), "Slow"); XCTAssertEqual(PopoverTelemetry.thermalLabel(.nominal), "Nominal")
        XCTAssertEqual(PopoverTelemetry.thermalDetail(.nominal), "Cool"); XCTAssertEqual(PopoverTelemetry.thermalDetail(.fair), "No throttling"); XCTAssertEqual(PopoverTelemetry.thermalDetail(.serious), "Throttling")
        XCTAssertEqual(PopoverTelemetry.memorySummary(snap).detail, "Swap 1.0 GB")

        let hidden = MenuBarReadout.presentation(snapshot: snap, report: calm, enabled: false)
        XCTAssertEqual(hidden.title, "")
        XCTAssertTrue(MenuBarReadout.needsUpdate(previous: nil, next: hidden))
        XCTAssertFalse(MenuBarReadout.needsUpdate(previous: hidden, next: hidden))
        let visible = MenuBarReadout.presentation(snapshot: snap, report: calm, enabled: true)
        XCTAssertEqual(visible.title, "25% · 16G")
        XCTAssertTrue(MenuBarReadout.needsUpdate(previous: hidden, next: visible))
        XCTAssertFalse(MenuBarReadout.needsUpdate(previous: visible, next: visible))
        let slowPresentation = MenuBarReadout.presentation(snapshot: snap, report: slow, enabled: false)
        XCTAssertEqual(slowPresentation.title, "Slow")
        XCTAssertTrue(MenuBarReadout.needsUpdate(previous: hidden, next: slowPresentation))
    }

    func testPollTimingUsesBackgroundLeeway() {
        let warmup = Monitor.pollTiming(published: false, hasSnapshot: false, isWatched: false)
        XCTAssertEqual(warmup.interval, .seconds(1))
        XCTAssertEqual(warmup.tolerance, .milliseconds(200))
        let watched = Monitor.pollTiming(published: true, hasSnapshot: true, isWatched: true)
        XCTAssertEqual(watched.interval, .seconds(3))
        XCTAssertEqual(watched.tolerance, .milliseconds(500))
        let idle = Monitor.pollTiming(published: true, hasSnapshot: true, isWatched: false)
        XCTAssertEqual(idle.interval, .seconds(10))
        XCTAssertEqual(idle.tolerance, .seconds(2))
    }

    @MainActor private func waitUntil(_ condition: @escaping @MainActor () -> Bool) async {
        for _ in 0..<100 where !condition() {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }
}

@MainActor
final class MockNotificationClient: NotificationCenterClient {
    var delegate: UNUserNotificationCenterDelegate?
    var status: UNAuthorizationStatus = .notDetermined
    var authorizationStatusHandler: (() async -> UNAuthorizationStatus)?
    var requestAuthorizationResult: Result<Bool, Error> = .success(true)
    var requestAuthorizationHandler: ((UNAuthorizationOptions) async throws -> Bool)?
    var addError: Error?
    var addedRequests: [UNNotificationRequest] = []

    func authorizationStatus() async -> UNAuthorizationStatus {
        if let authorizationStatusHandler {
            return await authorizationStatusHandler()
        }
        return status
    }

    func requestAuthorization(options: UNAuthorizationOptions) async throws -> Bool {
        if let requestAuthorizationHandler {
            return try await requestAuthorizationHandler(options)
        }
        return try requestAuthorizationResult.get()
    }

    func add(_ request: UNNotificationRequest) async throws {
        if let addError { throw addError }
        addedRequests.append(request)
    }
}
