import AppKit
import ModaAppCore
import ModaDesign
import SwiftUI
import XCTest
@testable import modaNitor

/// 读真实系统，保证底层接口在当前系统版本上仍然可用。
final class LiveTests: XCTestCase {
    func testReadsThisMac() throws {
        let first = Sampler.take()
        // 让自己占满一个核心，验证算出来的占用确实接近 1。
        let deadline = Date() + 1
        while Date() < deadline {}
        let second = Sampler.take()
        let me = try XCTUnwrap(second.processes[getpid()])
        XCTAssertFalse(me.estimated)
        XCTAssertGreaterThan(me.memory, 1 << 20)
        XCTAssertTrue(Sampler.isAlive(me.pid, started: me.started))
        XCTAssertFalse(Sampler.isAlive(me.pid, started: me.started + 1))
        XCTAssertGreaterThan(second.hostTicks.total, first.hostTicks.total)
        let before = try XCTUnwrap(first.processes[getpid()])
        let cores = Double(me.cpuNanos - before.cpuNanos) / Double(second.uptimeNanos - first.uptimeNanos)
        XCTAssertGreaterThan(cores, 0.4)
        XCTAssertLessThan(cores, 2)
        XCTAssertFalse(Sampler.arguments(getpid()).isEmpty)
        // launchd 属于 root，只能走估计值。
        XCTAssertEqual(second.processes[1]?.estimated, true)
        XCTAssertEqual(Usage.group(second, since: first).apps.reduce(0) { $0 + $1.count }, second.processes.count)
    }

    @MainActor func testQuitsARealProcess() throws {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sleep")
        task.arguments = ["60"]
        try task.run()
        defer { if task.isRunning { task.terminate() } }
        let live = try XCTUnwrap(Sampler.take().processes[task.processIdentifier])
        func target(started: UInt64) throws -> Quitter.Target {
            let reading = ProcessReading(pid: live.pid, ppid: live.ppid, uid: live.uid, started: started, path: live.path,
                                         responsible: live.pid, cpuNanos: 0, memory: live.memory, estimated: false)
            let raw = RawSample(uptimeNanos: 0, processes: [reading.pid: reading], hostTicks: (0, 0), pressure: .normal, swapUsed: 0)
            return try XCTUnwrap(Quitter.target(for: Usage.group(raw, since: nil).apps[0], running: []))
        }
        // 启动时间对不上说明 pid 已被别的进程占用，不能误杀。
        XCTAssertTrue(Quitter.quit(try target(started: live.started + 1)))
        usleep(200_000)
        XCTAssertTrue(task.isRunning)
        XCTAssertTrue(Quitter.quit(try target(started: live.started)))
        task.waitUntilExit()
        XCTAssertEqual(task.terminationStatus, SIGTERM)
        XCTAssertFalse(Quitter.isRunning(try target(started: live.started)))
    }

    @MainActor func testPopoverOpensAndCloses() async throws {
        _ = NSApplication.shared
        let monitor = Monitor(defaults: UserDefaults(suiteName: "modaNitorTests.popover")!,
                              logURL: FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString)/log.json"))
        let controller = AppController(monitor: monitor)
        let window = NSWindow(contentRect: CGRect(x: 200, y: 500, width: 40, height: 24), styleMask: .borderless, backing: .buffered, defer: false)
        let button = NSButton(frame: CGRect(x: 0, y: 0, width: 40, height: 24))
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(button)
        window.orderFrontRegardless()
        defer { window.close() }
        controller.togglePopover(button)
        XCTAssertTrue(monitor.isWatched)
        controller.togglePopover(button)
        for _ in 0..<20 where monitor.isWatched { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertFalse(monitor.isWatched)
    }

    /// 截图供人工检查：MODANITOR_RENDER=<目录> swift test --filter testRenderPages
    @MainActor func testRenderPages() async throws {
        guard let directory = ProcessInfo.processInfo.environment["MODANITOR_RENDER"] else { throw XCTSkip("未指定截图目录") }
        _ = NSApplication.shared
        ModaTheme.registerBrandFont()
        let suite = "modaNitorTests.render"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let logURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString)/log.json")
        let monitor = Monitor(defaults: defaults, logURL: logURL)
        await monitor.tick()
        try await Task.sleep(for: .seconds(3))
        await monitor.tick()
        await monitor.loadMaximumCapacity()
        let snapshot = try XCTUnwrap(monitor.snapshot)
        print("busy", snapshot.busy, "pressure", snapshot.pressure, "power", snapshot.power)
        for app in snapshot.apps.sorted(by: { $0.memory > $1.memory }).prefix(14) {
            print(app.name, Format.memory(app.memory), Format.cores(app.cores), app.count, app.chain, app.isSystem ? "system" : "", Quitter.target(for: app) == nil ? "" : "quittable")
        }
        print(monitor.report as Any)
        let controller = AppController(monitor: monitor)
        controller.expandedApp = snapshot.apps.max { $0.vmMemory < $1.vmMemory }?.id
        let actions = AppActions(openPage: { _ in }, openTarget: { _ in }, quit: { _ in })
        for (language, dark) in [(ModaLanguage.chinese, false), (.english, true)] {
            ModaLocale.shared.preference = language
            let suffix = dark ? "en-dark" : "zh-light"
            for page in Page.allCases {
                controller.page = page
                try render(SettingsView(controller: controller, monitor: monitor), CGSize(width: 760, height: 640), dark, "\(directory)/\(page.rawValue)-\(suffix).png")
            }
            try render(PopoverView(monitor: monitor, actions: actions), nil, dark, "\(directory)/popover-\(suffix).png")
        }
    }

    @MainActor private func render(_ view: some View, _ size: CGSize?, _ dark: Bool, _ path: String) throws {
        let host = NSHostingView(rootView: view.appLocale().background(ModaTheme.canvas))
        host.safeAreaRegions = []
        let frame = CGRect(origin: .zero, size: size ?? host.fittingSize)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
        host.frame = frame
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date() + 0.4)
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: path))
    }
}
