import Foundation
import ModaAppCore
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
        let result = groups([process(10, docker), process(11, vm, owner: 10, memory: 4 * gigabyte)])
        XCTAssertEqual(result.count, 1)
        let app = result["/Applications/Docker.app"]
        XCTAssertEqual(app?.memory, 5 * gigabyte)
        XCTAssertEqual(app?.vmMemory, 4 * gigabyte)
        XCTAssertEqual(app?.chain, ["com.docker.backend", "VirtualMachine"])
        XCTAssertEqual(app?.isSystem, false)
    }

    func testNestedHelpersMergeIntoOutermostBundle() {
        let helper = "/Applications/A.app/Contents/Frameworks/A Helper.app/Contents/MacOS/A Helper"
        XCTAssertEqual(groups([process(1000, "/Applications/A.app/Contents/MacOS/A"), process(1001, helper)]).keys.sorted(), ["/Applications/A.app"])
    }

    func testChainStartsFromWhoeverOpenedTheLargestProcess() {
        let bundle = "/Applications/C.app/Contents/MacOS/"
        let result = groups([process(10, bundle + "Updater"), process(20, bundle + "C"), process(21, bundle + "Renderer", owner: 20, memory: 3 * gigabyte)])
        XCTAssertEqual(result.values.first?.chain, ["C", "Renderer"])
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
        _ = log.feed(.cpu, usage: ["A": 1], at: start + 3600)
        XCTAssertEqual(log.events.first?.end, start + 20)
        XCTAssertNil(log.current)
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
}
