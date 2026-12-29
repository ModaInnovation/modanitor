import AppKit
import Darwin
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
        if getuid() != 0 {
            XCTAssertNil(second.processes[1])
            let withEstimated = Sampler.take(includeEstimated: true)
            XCTAssertEqual(withEstimated.processes[1]?.estimated, true)
        }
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

    @MainActor func testMainMenuShowsAppAndOpensPages() throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let controller = AppController(monitor: Monitor(defaults: UserDefaults(suiteName: "modaNitorTests.menu")!,
                                                        logURL: folder.appendingPathComponent("log.json"),
                                                        historyURL: folder.appendingPathComponent("history.sqlite")))
        controller.buildMainMenu()
        defer { NSApp.mainMenu = nil }
        let menus = try XCTUnwrap(NSApp.mainMenu).items.compactMap(\.submenu)
        XCTAssertEqual(menus.count, 3)
        XCTAssertEqual(menus[0].title, "modaNitor")
        XCTAssertTrue(menus[0].items.contains { $0.action == #selector(NSApplication.terminate(_:)) && $0.keyEquivalent == "q" })
        XCTAssertEqual(menus[2].items.compactMap { $0.representedObject as? Page }, Page.allCases)
        let power = try XCTUnwrap(menus[2].items.firstIndex { $0.representedObject as? Page == .power })
        menus[2].performActionForItem(at: power)
        XCTAssertEqual(controller.page, .power)
        let settingsWindow = try XCTUnwrap(NSApp.windows.first { $0 is ModaSettingsWindow })
        XCTAssertEqual(settingsWindow.title, Page.power.title)
        controller.page = .sleep
        XCTAssertEqual(settingsWindow.title, Page.sleep.title)
        NSApp.windows.filter { $0 is ModaSettingsWindow }.forEach { $0.close() }
    }

    func testLibprocReadsOwnWorkingDirectoryAndListeningPort() throws {
        XCTAssertEqual(DevAttribution.workingDirectory(for: getpid()), FileManager.default.currentDirectoryPath)
        let fd4 = socket(AF_INET, SOCK_STREAM, 0); XCTAssertGreaterThanOrEqual(fd4, 0); defer { close(fd4) }
        var addr4 = sockaddr_in(sin_len: UInt8(MemoryLayout<sockaddr_in>.size), sin_family: sa_family_t(AF_INET),
                                sin_port: 0, sin_addr: in_addr(s_addr: inet_addr("127.0.0.1")), sin_zero: (0, 0, 0, 0, 0, 0, 0, 0))
        var len4 = socklen_t(MemoryLayout<sockaddr_in>.size)
        XCTAssertEqual(withUnsafePointer(to: &addr4) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd4, $0, len4) } }, 0)
        XCTAssertEqual(listen(fd4, 1), 0)
        XCTAssertEqual(withUnsafeMutablePointer(to: &addr4) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd4, $0, &len4) } }, 0)
        let port4 = UInt16(bigEndian: addr4.sin_port); XCTAssertGreaterThan(port4, 0)

        let fd6 = socket(AF_INET6, SOCK_STREAM, 0); XCTAssertGreaterThanOrEqual(fd6, 0); defer { close(fd6) }
        var addr6 = sockaddr_in6(sin6_len: UInt8(MemoryLayout<sockaddr_in6>.size), sin6_family: sa_family_t(AF_INET6),
                                 sin6_port: 0, sin6_flowinfo: 0, sin6_addr: in6addr_loopback, sin6_scope_id: 0)
        var len6 = socklen_t(MemoryLayout<sockaddr_in6>.size)
        XCTAssertEqual(withUnsafePointer(to: &addr6) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd6, $0, len6) } }, 0)
        XCTAssertEqual(listen(fd6, 1), 0)
        XCTAssertEqual(withUnsafeMutablePointer(to: &addr6) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd6, $0, &len6) } }, 0)
        let port6 = UInt16(bigEndian: addr6.sin6_port); XCTAssertGreaterThan(port6, 0)

        let ports = DevAttribution.listeningPorts(for: getpid())
        XCTAssertTrue(ports.contains(ListeningPort(port: port4, isLocalhost: true)))
        XCTAssertTrue(ports.contains(ListeningPort(port: port6, isLocalhost: true)))
    }

    @MainActor func testPopoverHealthyStateRendersLiveMetrics() async throws {
        let suite = "modaNitorTests.\(UUID().uuidString)", defaults = UserDefaults(suiteName: suite)!
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
        let monitor = Monitor(defaults: defaults, logURL: folder.appendingPathComponent("log.json"),
                              historyURL: folder.appendingPathComponent("history.sqlite"), workspaceNotificationCenter: NotificationCenter()) { _, _, _, _, _ in
            let raw = sample([process(10, "/Applications/Xcode.app/Contents/MacOS/Xcode", memory: 4 * gigabyte),
                              process(20, "/Applications/Safari.app/Contents/MacOS/Safari", memory: 2 * gigabyte),
                              process(30, "/opt/homebrew/bin/node", memory: gigabyte),
                              process(40, "/opt/homebrew/bin/cargo", memory: gigabyte / 2)], at: 1)
            let snap = Snapshot(apps: Usage.group(raw, since: nil, arguments: { _ in [] }).apps, ownerByPID: [:], busy: 0.28,
                                pressure: .normal, swapUsed: gigabyte, totalMemory: 32 * gigabyte, coreCount: 10, blockers: [],
                                power: PowerState(hasBattery: true, pluggedIn: true, charging: true, percent: 85, loadWatts: 24),
                                hot: false, memoryUsed: 18 * gigabyte, thermal: .nominal)
            return (raw, snap, false)
        }
        await monitor.tick(); await monitor.tick()
        XCTAssertNil(monitor.report?.slow); XCTAssertEqual(monitor.report?.findings, [])
        let actions = AppActions(openPage: { _ in }, openTarget: { _ in }, quit: { _ in })
        for (lang, dark) in [(ModaLanguage.chinese, false), (.english, true)] {
            ModaLocale.shared.preference = lang
            let host = NSHostingView(rootView: PopoverView(monitor: monitor, actions: actions).appLocale())
            host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            XCTAssertGreaterThanOrEqual(host.fittingSize.width, 340); XCTAssertGreaterThanOrEqual(host.fittingSize.height, 200)
        }
    }

    @MainActor func testPopoverFitsManyFindingsAndShrinksAfterDismissal() async throws {
        let suite = "modaNitorTests.\(UUID().uuidString)", defaults = UserDefaults(suiteName: suite)!
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
        let monitor = Monitor(
            defaults: defaults, logURL: folder.appendingPathComponent("log.json"),
            historyURL: folder.appendingPathComponent("history.sqlite"), workspaceNotificationCenter: NotificationCenter()
        ) { _, _, _, _, now in
            let processes = (10...13).map { process(pid_t($0), "/opt/App\($0)", uid: getuid()) }
            let raw = sample(processes)
            let usage = Usage.group(raw, since: nil, arguments: { _ in [] })
            let blockers = processes.map { SleepBlocker(pid: $0.pid, since: now - 7200, reason: "") }
            return (raw, snapshot(usage.apps, owners: usage.ownerByPID, blockers: blockers), false)
        }
        await monitor.tick()
        await monitor.tick()
        let findings = try XCTUnwrap(monitor.report?.findings)
        XCTAssertEqual(findings.count, 4)
        let actions = AppActions(openPage: { _ in }, openTarget: { _ in }, quit: { _ in })
        let host = NSHostingController(rootView: PopoverView(monitor: monitor, actions: actions, maxHeight: 560).appLocale())
        host.sizingOptions = .preferredContentSize
        XCTAssertEqual(host.view.fittingSize, CGSize(width: 340, height: 560))
        let window = NSWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.setContentSize(host.view.fittingSize)
        host.view.layoutSubtreeIfNeeded()

        func scrollView(in view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView { return scroll }
            return view.subviews.lazy.compactMap { scrollView(in: $0) }.first
        }
        let scroll = try XCTUnwrap(scrollView(in: host.view))
        let document = try XCTUnwrap(scroll.documentView)
        XCTAssertEqual(scroll.documentVisibleRect.minY, 0, accuracy: 1)
        XCTAssertGreaterThan(document.bounds.height, scroll.documentVisibleRect.height)
        document.scrollToVisible(CGRect(x: 0, y: document.bounds.maxY - 1, width: 1, height: 1))
        XCTAssertEqual(scroll.documentVisibleRect.maxY, document.bounds.maxY, accuracy: 1)

        for finding in findings { monitor.dismiss(finding.id) }
        for _ in 0..<20 where host.view.fittingSize.height >= 560 {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertLessThan(host.view.fittingSize.height, 560)
    }

    @MainActor func testPopoverOpensAndCloses() async throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let monitor = Monitor(defaults: UserDefaults(suiteName: "modaNitorTests.popover")!, logURL: folder.appendingPathComponent("log.json"),
                              historyURL: folder.appendingPathComponent("history.sqlite"))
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

    /// 菜单栏的深浅由系统和壁纸决定，弹窗底色要跟应用自己的外观，否则浅色模式的深色文字落在深色底上会看不清。
    @MainActor func testPopoverFollowsAppAppearanceInsteadOfMenuBar() async throws {
        let app = NSApplication.shared, preference = ModaAppearancePreference.shared, original = preference.mode
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { preference.mode = original; try? FileManager.default.removeItem(at: folder) }
        let monitor = Monitor(defaults: UserDefaults(suiteName: "modaNitorTests.popover")!, logURL: folder.appendingPathComponent("log.json"),
                              historyURL: folder.appendingPathComponent("history.sqlite"))
        await monitor.tick()
        await monitor.tick()
        for (mode, menuBar) in [(ModaAppearanceMode.light, NSAppearance.Name.darkAqua), (.dark, .aqua)] {
            preference.mode = mode
            let controller = AppController(monitor: monitor)
            let visible = try XCTUnwrap(NSScreen.screens.first).visibleFrame
            let window = NSWindow(contentRect: CGRect(x: visible.midX, y: visible.maxY - 24, width: 40, height: 24), styleMask: .borderless, backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: menuBar)
            window.isReleasedWhenClosed = false
            let button = NSButton(frame: CGRect(x: 0, y: 0, width: 40, height: 24))
            window.contentView?.addSubview(button)
            window.orderFrontRegardless()
            defer { window.close() }
            let existing = Set(app.windows.map(ObjectIdentifier.init))
            controller.togglePopover(button)
            let panel = try XCTUnwrap(app.windows.first { !existing.contains(ObjectIdentifier($0)) && $0.isVisible })
            XCTAssertEqual(panel.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]), mode.nsAppearanceName)
            try await Task.sleep(for: .milliseconds(500))
            let content = try XCTUnwrap(controller.popover?.contentViewController?.view)
            // 底色盖住整个外框（含箭头），内容四周留白一致。
            let frame = try XCTUnwrap(content.superview)
            let box = try XCTUnwrap(frame.subviews.compactMap { $0 as? NSBox }.first)
            XCTAssertEqual(box.frame, frame.bounds)
            XCTAssertEqual(content.frame.minX, frame.bounds.width - content.frame.maxX, accuracy: 1)
            XCTAssertEqual(controller.popover?.hasFullSizeContent, false)
            let bitmap = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: content.bounds))
            content.cacheDisplay(in: content.bounds, to: bitmap)
            // 左边距中部没有文字和控件，只有底色。
            let base = try XCTUnwrap(bitmap.colorAt(x: bitmap.pixelsWide / 50, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.sRGB))
            XCTAssertEqual(base.alphaComponent, 1, accuracy: 0.01)
            if mode == .light { XCTAssertGreaterThan(base.brightnessComponent, 0.9) } else { XCTAssertLessThan(base.brightnessComponent, 0.2) }
            controller.togglePopover(button)
            for _ in 0..<20 where monitor.isWatched { try await Task.sleep(for: .milliseconds(100)) }
        }
    }

    /// 截图供人工检查：MODANITOR_RENDER=<目录> swift test --filter testRenderPages
    @MainActor func testRenderPages() async throws {
        guard let directory = ProcessInfo.processInfo.environment["MODANITOR_RENDER"] else { throw XCTSkip("未指定截图目录") }
        _ = NSApplication.shared
        ModaTheme.registerBrandFont()
        let suite = "modaNitorTests.render"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let logURL = folder.appendingPathComponent("log.json"), historyURL = folder.appendingPathComponent("history.sqlite")
        try await seed(historyURL)
        try SlowdownLog(events: [Slowdown(start: Date() - 21_000, end: Date() - 20_400, kind: .memory, cause: "Docker")]).save(to: logURL)
        let monitor = Monitor(defaults: defaults, logURL: logURL, historyURL: historyURL)
        await monitor.tick()
        try await Task.sleep(for: .seconds(3))
        await monitor.tick()
        await monitor.loadMaximumCapacity()
        let snapshot = try XCTUnwrap(monitor.snapshot)
        print("busy", snapshot.busy, "pressure", snapshot.pressure, "power", snapshot.power)
        for app in snapshot.apps.sorted(by: { $0.memory > $1.memory }).prefix(14) {
            print(app.name, Format.memory(app.memory), Format.cores(app.cores), app.count, Usage.chain(for: app, in: snapshot.processesByPID), app.isSystem ? "system" : "", Quitter.target(for: app) == nil ? "" : "quittable")
        }
        print(monitor.report as Any)
        // 截图只查询常见公共站点，不把本机访问的其他域名发出去。
        let common = ["google.com", "googleapis.com", "github.com", "apple.com", "openai.com", "chatgpt.com", "anthropic.com", "cloudflare.com", "telegram.org", "microsoft.com", "gstatic.com"]
        let locator = SiteLocator { host in common.contains(NetworkSite.mainDomain(host)) ? await SiteLocator.query(host) : [] }
        let controller = AppController(monitor: monitor, network: NetworkMonitor(locator: locator))
        let locates = controller.network.locatesSites
        controller.network.locatesSites = true
        defer { controller.network.locatesSites = locates }
        controller.expandedApp = snapshot.apps.max { $0.vmMemory < $1.vmMemory }?.id
        controller.expandedHistory = "/Applications/Docker.app"
        // 页面在下面离屏渲染，不会自己触发 watch，这里代替它保持打开。
        let watching = Task { await controller.network.watch() }
        controller.network.start()
        defer {
            watching.cancel()
            controller.network.stop()
        }
        try await Task.sleep(for: .seconds(18))
        // 各应用相加可以因代理重复计算而超过整机，但不该差出一个数量级。
        let used = monitor.traffic.today.bytes, whole = used[TrafficMeter.machine] ?? DiskBytes()
        print("网络 整机", whole, "应用", used.filter { $0.key != TrafficMeter.machine }.values.reduce(DiskBytes(), +), "已识别站点", controller.network.topology.sites.count)
        let actions = AppActions(openPage: { _ in }, openTarget: { _ in }, quit: { _ in })
        for (language, dark) in [(ModaLanguage.chinese, false), (.english, true)] {
            ModaLocale.shared.preference = language
            let suffix = dark ? "en-dark" : "zh-light"
            for page in Page.allCases {
                controller.page = page
                try await render(SettingsView(controller: controller, monitor: monitor), CGSize(width: 760, height: 640), dark, "\(directory)/\(page.rawValue)-\(suffix).png")
            }
            controller.page = .network
            for tab in NetworkTab.allCases {
                controller.networkTab = tab
                try await render(SettingsView(controller: controller, monitor: monitor), CGSize(width: 760, height: 760), dark, "\(directory)/network-\(tab)-\(suffix).png")
            }
            // 未开启查询时的提示。
            controller.network.locatesSites = false
            try await render(SettingsView(controller: controller, monitor: monitor), CGSize(width: 760, height: 760), dark, "\(directory)/network-prompt-\(suffix).png")
            controller.network.locatesSites = true
            if let app = TrafficView.ranked(DiskReport(total: monitor.traffic.today, end: Date()), measured: nil, names: [:], query: "", sort: nil).first(where: { $0.id.hasSuffix(".app") }) {
                let sites = AppSites(monitor: monitor, clock: monitor.historyClock, app: app.id, range: .live).padding(14).frame(width: 520).background(ModaTheme.card)
                try await render(sites, CGSize(width: 520, height: 280), dark, "\(directory)/network-app-sites-\(suffix).png")
            }
            if ProcessInfo.processInfo.environment["MODANITOR_PROBE"] != nil {
                await controller.network.probeOutside()
                try await render(SettingsView(controller: controller, monitor: monitor), CGSize(width: 760, height: 760), dark, "\(directory)/network-path-\(suffix).png")
                controller.network.hideOutside()
            }
            controller.networkTab = .traffic
            let sites = controller.network.map?.sites(owners: controller.network.owners, limit: 10, codes: controller.network.codes, rate: controller.network.rate)
            for id in [NetworkMap.host, NetworkMap.proxy, NetworkMap.carrier, "site"] {
                guard let node = id == "site" ? sites?.proxied.first?.node : controller.network.map?.nodes.first(where: { $0.id == id }) else { continue }
                let detail = NetworkNodeDetail(node: node, monitor: monitor, network: controller.network).padding(14).frame(width: 440).background(ModaTheme.canvas)
                try await render(detail, nil, dark, "\(directory)/network-\(id)-\(suffix).png")
            }
            controller.query = "docker"
            for page in [Page.usage, .history] {
                controller.page = page
                try await render(SettingsView(controller: controller, monitor: monitor), CGSize(width: 760, height: 640), dark, "\(directory)/\(page.rawValue)-search-\(suffix).png")
            }
            controller.query = ""
            try await render(PopoverView(monitor: monitor, actions: actions), nil, dark, "\(directory)/popover-\(suffix).png")
        }
    }

    /// 模拟一天的数据：Docker 一直在涨并在中途退出过，Tart 只跑过一小段。中间拔过一次电，睡眠过一次，还有一段充电器不够用。
    private func seed(_ url: URL) async throws {
        let store = HistoryStore(url: url), now = Int(Date().timeIntervalSince1970 / 60), giga = Double(1 << 30)
        for age in stride(from: 1430, through: 1, by: -1) {
            var rows: [SeriesKey: MinuteUsage] = [:]
            func add(_ app: String, _ name: String, _ process: String, _ memory: Double, _ cores: Double) {
                rows[SeriesKey(app: app, name: name, process: process)] = MinuteUsage(memory: memory * giga, peakMemory: memory * giga * 1.1, cores: cores, peakCores: cores * 2)
            }
            let wave = sin(Double(age) / 60), docker = "/Applications/Docker.app"
            if !(600...720).contains(age) {
                let vm = 3 + wave + ((300...380).contains(age) ? 2.2 : 0)
                add(docker, "Docker", "", vm + 0.6, 0.5 + wave * 0.3)
                add(docker, "Docker", "VirtualMachine", vm, 0.4 + wave * 0.3)
                add(docker, "Docker", "com.docker.backend", 0.35, 0.08)
                add(docker, "Docker", "Docker Desktop", 0.25, 0.02)
            }
            add("/Applications/Google Chrome.app", "Google Chrome", "", 5 + wave * 0.4, 0.2)
            if (340...360).contains(age) { add("/opt/homebrew/Cellar/tart/2.43.0/libexec/tart.app", "Tart", "", 8.5, 3) }
            try await store.save(now - age, rows)
            if (700...900).contains(age) { continue }
            let unplugged = (380...600).contains(age), short = (80...200).contains(age)
            let percent = unplugged ? 100 - (600 - age) / 4 : age < 380 ? min(100, 45 + (380 - age) / 3 - (short ? (200 - age) / 5 : age < 80 ? 24 : 0)) : 100
            let load = short ? 58 + wave * 4 : 24 + wave * 8
            try await store.savePower(now - age, PowerState(hasBattery: true, pluggedIn: !unplugged, percent: percent,
                                                            inputWatts: unplugged ? 0 : short ? 48 : percent < 100 ? 48 : load + 1, loadWatts: load))
        }
    }

    @MainActor private func render(_ view: some View, _ size: CGSize?, _ dark: Bool, _ path: String) async throws {
        let host = NSHostingView(rootView: view.appLocale().background(ModaTheme.canvas))
        host.safeAreaRegions = []
        let frame = CGRect(origin: .zero, size: size ?? host.fittingSize)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
        host.frame = frame
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(700))
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: path))
    }
}
