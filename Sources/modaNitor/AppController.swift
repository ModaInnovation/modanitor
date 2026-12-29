import AppKit
import Combine
import ModaAppCore
import ModaDesign
import ModaDiagnostics
import ModaUpdate
import SwiftUI

enum MenuBarReadout {
    static let defaultsKey = "showMenuBarReadout"

    struct Presentation: Equatable {
        var title: String
        var toolTip: String
        var accessibilityLabel: String
    }

    static func title(snapshot: Snapshot?, report: Report?, enabled: Bool) -> String {
        if report?.slow != nil { return tr("变慢", "Slow") }
        guard enabled, let snapshot else { return "" }
        let cpu = PopoverTelemetry.cpuPercent(snapshot)
        guard snapshot.memoryUsed > 0 else { return "\(cpu)%" }
        let gb = max(1, Int((Double(snapshot.memoryUsed) / Double(1 << 30)).rounded()))
        return "\(cpu)% · \(gb)G"
    }

    static func presentation(snapshot: Snapshot?, report: Report, enabled: Bool) -> Presentation {
        Presentation(
            title: title(snapshot: snapshot, report: report, enabled: enabled),
            toolTip: "modaNitor · \(report.title)",
            accessibilityLabel: "modaNitor, \(report.title)"
        )
    }

    static func needsUpdate(previous: Presentation?, next: Presentation) -> Bool {
        previous != next
    }
}

/// 菜单栏面板需要的动作，避免视图直接依赖控制器。
struct AppActions {
    let openPage: (Page) -> Void
    let openTarget: (Finding.Target) -> Void
    let quit: (AppUsage) -> Void

    func open(_ page: Page) { openPage(page) }
    func open(_ target: Finding.Target) { openTarget(target) }
}

@MainActor
final class AppController: NSObject, ObservableObject, NSApplicationDelegate, NSPopoverDelegate {
    static let feedback = FeedbackConfig(
        appName: "modaNitor",
        issueURL: URL(string: "https://github.com/ModaInnovation/modanitor/issues/new")!,
        supportEmail: FeedbackConfig.defaultSupportEmail
    )
    static var appIcon: NSImage { NSApplication.shared.applicationIconImage }

    let monitor: Monitor
    let fileTrace = FileTrace()
    let notifications: Notifications
    let loginItem = LoginItemController()
    @Published var writeFocus: WriteTarget?
    private(set) var diskOpenID = UUID()
    let network: NetworkMonitor
    @Published var networkTab = NetworkTab.traffic
    @Published var page: Page = .usage {
        didSet {
            if page != .disk {
                fileTrace.target = nil
                writeFocus = nil
            }
            window?.title = page.title
        }
    }
    @Published var expandedApp: String?
    @Published var expandedHistory: String?
    @Published var showMenuBarReadout: Bool {
        didSet {
            guard showMenuBarReadout != oldValue else { return }
            defaults.set(showMenuBarReadout, forKey: MenuBarReadout.defaultsKey)
            refresh()
        }
    }
    /// 占用、历史、磁盘活动和网络共用搜索词，切换页面后接着用。
    @Published var query = "" {
        didSet {
            if query != oldValue, writeFocus != nil { writeFocus = nil }
        }
    }
    private let defaults: UserDefaults
    private var status: NSStatusItem?
    private(set) var popover: NSPopover?
    private var window: ModaSettingsWindow?
    private var windowOpen = false
    private var terminating = false
    private var lastMenuBarPresentation: MenuBarReadout.Presentation?

    init(monitor: Monitor, defaults: UserDefaults = .standard, notifications: Notifications? = nil, network: NetworkMonitor? = nil) {
        self.network = network ?? NetworkMonitor()
        self.monitor = monitor
        self.defaults = defaults
        self.notifications = notifications ?? Notifications(defaults: defaults)
        self.showMenuBarReadout = defaults.bool(forKey: MenuBarReadout.defaultsKey)
        super.init()
        self.network.monitor = monitor
        monitor.onDiskInterval = { [weak self] interval, snapshot in
            self?.notifications.updateWrites(interval, in: snapshot)
        }
        self.notifications.onSelectWrites = { [weak self] target in
            self?.diskOpenID = UUID()
            self?.query = ""
            self?.writeFocus = target
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard AppLaunch.current().claimInstance(onReopenFailure: {
            DiagnosticCenter.shared.recordError($0, category: "launch", event: "reopen_failed")
        }) else { exit(0) }
        notifications.onOpenPage = { [weak self] in self?.open($0) }
        notifications.start()
        ModaAppearancePreference.shared.applyToApplication()
        UpdateCenter.shared.onEvent = DiagnosticCenter.shared.updateEventHandler()
        UpdateCenter.shared.start()

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = Self.menuBarIcon
        item.button?.imagePosition = .imageLeading
        item.button?.font = .monospacedDigitSystemFont(ofSize: 12.5, weight: .medium)
        item.button?.target = self
        item.button?.action = #selector(togglePopover(_:))
        status = item
        buildMainMenu()

        monitor.onUpdate = { [weak self] in self?.refresh() }
        monitor.onSaveFailure = { DiagnosticCenter.shared.recordError($0, category: "log", event: "save_failed") }
        monitor.start()
        network.start()
        refresh()
        NotificationCenter.default.addObserver(self, selector: #selector(refresh), name: ModaLocale.changedNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(buildMainMenu), name: ModaLocale.changedNotification, object: nil)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !terminating else { return .terminateLater }
        network.stop()
        fileTrace.target = nil
        let trace = fileTrace.task
        let history = monitor.stop()
        guard trace != nil || history != nil else { return .terminateNow }
        let flushTask = Task {
            await trace?.value
            if let history { await history.value }
        }
        terminating = true
        Task { @MainActor in
            let flushed = await Self.waitForShutdown(flushTask)
            if !flushed { DiagnosticCenter.shared.record(level: .error, category: "log", event: "shutdown_flush_timeout") }
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        fileTrace.target = nil
        terminating = true
        network.stop()
        _ = monitor.stop()
    }

    static func waitForShutdown(_ task: Task<Void, Never>, timeout: Duration = .seconds(2)) async -> Bool {
        await withCheckedContinuation { continuation in
            var resumed = false, waiter: Task<Void, Never>?, timer: Task<Void, Never>?
            let finish: @MainActor (Bool) -> Void = { completed in
                guard !resumed else { return }
                resumed = true; waiter?.cancel(); timer?.cancel(); continuation.resume(returning: completed)
            }
            waiter = Task { @MainActor in await task.value; finish(true) }
            timer = Task { @MainActor in try? await Task.sleep(for: timeout); finish(false) }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        open(.usage)
        return false
    }

    @objc private func refresh() {
        window?.title = page.title
        guard let report = monitor.report else { return }
        let next = MenuBarReadout.presentation(snapshot: monitor.snapshot, report: report, enabled: showMenuBarReadout)
        if MenuBarReadout.needsUpdate(previous: lastMenuBarPresentation, next: next) {
            let button = status?.button
            button?.title = next.title
            button?.toolTip = next.toolTip
            button?.setAccessibilityLabel(next.accessibilityLabel)
            lastMenuBarPresentation = next
        }
        notifications.update(with: report)
    }

    // MARK: - 菜单栏面板

    private func popoverHeightLimit(for button: NSView) -> CGFloat? {
        guard let window = button.window, let screen = window.screen else { return nil }
        let anchor = window.convertToScreen(button.convert(button.bounds, to: nil))
        let visible = screen.visibleFrame
        // 菜单栏自动隐藏时，可用区域可能包含按钮本身。另给弹窗箭头和边缘留出空间。
        return max(0, min(visible.maxY, anchor.minY) - visible.minY - 32)
    }

    @objc func togglePopover(_ sender: NSView) {
        if let popover, popover.isShown { return popover.performClose(sender) }
        let next = NSPopover()
        next.behavior = .transient
        // 不指定时会沿用菜单栏的深浅，与内容配色对不上。
        next.appearance = NSApp.effectiveAppearance
        next.delegate = self
        let host = NSHostingController(rootView: PopoverView(monitor: monitor, actions: AppActions(
            openPage: { [weak self] in self?.open($0) },
            openTarget: { [weak self] in self?.open($0) },
            quit: { [weak self] in self?.quit($0) }
        ), maxHeight: popoverHeightLimit(for: sender)).appLocale().modaAppearance())
        host.sizingOptions = .preferredContentSize
        next.contentViewController = host
        popover = next
        updateWatching()
        next.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
        // 底色铺在弹窗外框上，连箭头一起盖住。不能用 hasFullSizeContent：发布包按旧版 SDK 标记，系统会多算一圈边距。
        if let frame = host.view.superview {
            let base = NSBox(frame: frame.bounds)
            base.boxType = .custom
            base.borderWidth = 0
            base.fillColor = ModaTheme.nsCanvas
            base.autoresizingMask = [.width, .height]
            frame.addSubview(base, positioned: .below, relativeTo: host.view)
        }
        host.view.window?.makeKey()
    }

    func popoverDidClose(_ notification: Notification) {
        popover = nil
        updateWatching()
    }

    private func updateWatching() { monitor.isWatched = popover != nil || windowOpen }

    // MARK: - 主窗口

    func openHistory(_ app: AppUsage) {
        query = ""
        expandedHistory = app.id
        page = .history
    }

    func open(_ target: Finding.Target) {
        switch target {
        case .app(let id):
            query = ""
            expandedApp = id
            open(.usage)
        case .sleep: open(Page.sleep)
        case .power: open(Page.power)
        }
    }

    func open(_ page: Page) {
        popover?.performClose(nil)
        self.page = page
        if window == nil {
            window = ModaSettingsWindow(
                title: page.title,
                tabCount: Page.allCases.count,
                onSelectTabIndex: { [weak self] in self?.page = Page.allCases[$0] },
                onWillClose: { [weak self] in
                    self?.fileTrace.target = nil
                    self?.writeFocus = nil
                    self?.windowOpen = false
                    self?.query = ""
                    self?.updateWatching()
                }
            ) {
                SettingsView(controller: self, monitor: monitor).appLocale().modaAppearance()
            }
        }
        window?.title = page.title
        windowOpen = true
        updateWatching()
        window?.present()
    }

    // MARK: - 应用菜单

    /// 主窗口打开时显示在屏幕左上角；没有它，系统连应用名都不显示。
    @objc func buildMainMenu() {
        let main = NSMenu()
        func add(_ title: String) -> NSMenu {
            let menu = NSMenu(title: title)
            main.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = menu
            return menu
        }

        let app = add("modaNitor")
        app.addItem(withTitle: tr("关于 modaNitor", "About modaNitor"), action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        app.addItem(withTitle: tr("检查更新…", "Check for Updates…"), action: #selector(checkUpdates), keyEquivalent: "").target = self
        app.addItem(.separator())
        app.addItem(withTitle: tr("设置…", "Settings…"), action: #selector(showSettings), keyEquivalent: ",").target = self
        app.addItem(.separator())
        app.addItem(withTitle: tr("隐藏 modaNitor", "Hide modaNitor"), action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(withTitle: tr("退出 modaNitor", "Quit modaNitor"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        let edit = add(tr("编辑", "Edit"))
        edit.addItem(withTitle: tr("剪切", "Cut"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: tr("复制", "Copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: tr("粘贴", "Paste"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: tr("全选", "Select All"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")

        let window = add(tr("窗口", "Window"))
        window.addItem(withTitle: tr("最小化", "Minimize"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        window.addItem(withTitle: tr("关闭", "Close"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        window.addItem(.separator())
        for (index, page) in Page.allCases.enumerated() {
            let item = window.addItem(withTitle: page.title, action: #selector(selectPage(_:)), keyEquivalent: String(index + 1))
            item.target = self
            item.representedObject = page
        }
        NSApp.mainMenu = main
    }

    @objc private func selectPage(_ sender: NSMenuItem) {
        if let page = sender.representedObject as? Page { open(page) }
    }

    @objc private func showSettings() { open(.general) }

    @objc private func checkUpdates() {
        open(.updates)
        UpdateCenter.shared.check()
    }

    // MARK: - 退出其他应用

    func quit(_ app: AppUsage) {
        popover?.performClose(nil)
        guard let target = Quitter.target(for: app) else { return }
        let alert = NSAlert()
        alert.messageText = tr("退出「\(app.name)」？", "Quit “\(app.name)”?")
        alert.informativeText = app.vmMemory > 0
            ? tr("虚拟机和里面正在运行的任务会停止。", "Its virtual machine and anything running inside will stop.")
            : tr("没有保存的内容可能会丢失。", "Unsaved work may be lost.")
        alert.addButton(withTitle: tr("退出", "Quit")).hasDestructiveAction = true
        // 默认选中取消，避免误按回车。
        alert.buttons[0].keyEquivalent = ""
        alert.addButton(withTitle: tr("取消")).keyEquivalent = "\u{1b}"
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        guard Quitter.quit(target) else { return showStillRunning(app) }
        Task { [weak self] in
            // 正常退出通常几秒内完成；还在的话多半是在等用户确认保存。
            for _ in 0..<20 {
                try? await Task.sleep(for: .milliseconds(500))
                guard let self, !self.terminating else { return }
                if !Quitter.isRunning(target) {
                    ModaHUD.shared.show(symbol: "checkmark.circle", message: tr(Format.chinese("已退出 \(app.name)"), "Quit \(app.name)"), tone: .success)
                    self.monitor.start()
                    return
                }
            }
            guard let self, !self.terminating else { return }
            self.showStillRunning(app)
        }
    }

    private func showStillRunning(_ app: AppUsage) {
        ModaHUD.shared.show(symbol: "exclamationmark.circle",
                            message: tr(Format.chinese("\(app.name) 还没有退出，可能在等你确认"), "\(app.name) hasn’t quit yet. It may be waiting for you"), tone: .warning)
    }

    func stopChildProcess(_ child: AttributedProcess, in app: AppUsage) {
        guard DevAttribution.canTerminate(child.process, in: app, ownerByPID: monitor.snapshot?.ownerByPID ?? [:]) else { return }
        let alert = NSAlert()
        alert.messageText = tr("停止「\(child.label)」？", "Stop “\(child.label)”?")
        var lines = ["PID \(child.pid)"]
        if !child.ports.isEmpty { lines.append(child.ports.map(\.displayText).joined(separator: ", ")) }
        if let shortCWD = child.shortCWD { lines.append(shortCWD) }
        lines.append(tr("将发送 SIGTERM 请求正常停止，未保存的内容可能会丢失。", "Sends SIGTERM to stop this process cleanly. Unsaved work may be lost."))
        alert.informativeText = lines.joined(separator: "\n")
        alert.addButton(withTitle: tr("停止", "Stop")).hasDestructiveAction = true
        alert.buttons[0].keyEquivalent = ""
        alert.addButton(withTitle: tr("取消")).keyEquivalent = "\u{1b}"
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        if !Sampler.isAlive(child.pid, started: child.started) {
            ModaHUD.shared.show(symbol: "checkmark.circle", message: tr("已停止 \(child.label)", "Stopped \(child.label)"), tone: .success)
            if !terminating { monitor.start() }
            return
        }
        guard DevAttribution.terminate(child.process, in: app, ownerByPID: monitor.snapshot?.ownerByPID ?? [:]) else {
            return ModaHUD.shared.show(symbol: "exclamationmark.circle", message: tr("未能停止 \(child.label)", "Could not stop \(child.label)"), tone: .warning)
        }
        Task { [weak self] in
            for _ in 0..<10 {
                try? await Task.sleep(for: .milliseconds(500))
                guard let self, !self.terminating else { return }
                if !Sampler.isAlive(child.pid, started: child.started) {
                    ModaHUD.shared.show(symbol: "checkmark.circle", message: tr("已停止 \(child.label)", "Stopped \(child.label)"), tone: .success)
                    return self.monitor.start()
                }
            }
            guard let self, !self.terminating else { return }
            ModaHUD.shared.show(symbol: "exclamationmark.circle", message: tr("\(child.label) 仍在运行", "\(child.label) is still running"), tone: .warning)
        }
    }

    static let menuBarIcon: NSImage = {
        let image = NSImage(size: CGSize(width: 18, height: 18), flipped: true) { _ in
            NSColor.black.setStroke()
            NSColor.black.setFill()
            let line = NSBezierPath()
            line.move(to: CGPoint(x: 2.2, y: 9.6))
            for point in [CGPoint(x: 4.8, y: 9.6), CGPoint(x: 7, y: 4), CGPoint(x: 10.2, y: 14), CGPoint(x: 12, y: 9.6)] { line.line(to: point) }
            line.lineWidth = 1.7
            line.lineCapStyle = .round
            line.lineJoinStyle = .round
            line.stroke()
            NSBezierPath(ovalIn: CGRect(x: 13.6, y: 8.2, width: 2.8, height: 2.8)).fill()
            return true
        }
        image.isTemplate = true
        return image
    }()
}
