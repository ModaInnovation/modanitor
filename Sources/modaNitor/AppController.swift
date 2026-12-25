import AppKit
import Combine
import ModaAppCore
import ModaDesign
import ModaDiagnostics
import ModaUpdate
import SwiftUI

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
    let notifications = Notifications()
    let loginItem = LoginItemController()
    @Published var page: Page = .usage {
        didSet { window?.title = page.title }
    }
    @Published var expandedApp: String?
    @Published var expandedHistory: String?
    /// 占用和历史共用的搜索词，切换页面后接着用。
    @Published var query = ""
    private var status: NSStatusItem?
    private var popover: NSPopover?
    private var window: ModaSettingsWindow?
    private var windowOpen = false

    init(monitor: Monitor) {
        self.monitor = monitor
        super.init()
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
        item.button?.target = self
        item.button?.action = #selector(togglePopover(_:))
        status = item
        buildMainMenu()

        monitor.onUpdate = { [weak self] in self?.refresh() }
        monitor.onSaveFailure = { DiagnosticCenter.shared.recordError($0, category: "log", event: "save_failed") }
        monitor.start()
        refresh()
        NotificationCenter.default.addObserver(self, selector: #selector(refresh), name: ModaLocale.changedNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(buildMainMenu), name: ModaLocale.changedNotification, object: nil)
    }

    func applicationWillTerminate(_ notification: Notification) { monitor.stop() }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        open(.usage)
        return false
    }

    @objc private func refresh() {
        window?.title = page.title
        guard let report = monitor.report else { return }
        let button = status?.button
        button?.title = report.slow == nil ? "" : tr("变慢", "Slow")
        button?.toolTip = "modaNitor · \(report.title)"
        button?.setAccessibilityLabel("modaNitor, \(report.title)")
        notifications.update(with: report)
    }

    // MARK: - 菜单栏面板

    @objc func togglePopover(_ sender: NSView) {
        if let popover, popover.isShown { return popover.performClose(sender) }
        let next = NSPopover()
        next.behavior = .transient
        next.delegate = self
        let host = NSHostingController(rootView: PopoverView(monitor: monitor, actions: AppActions(
            openPage: { [weak self] in self?.open($0) },
            openTarget: { [weak self] in self?.open($0) },
            quit: { [weak self] in self?.quit($0) }
        )).appLocale().modaAppearance())
        host.sizingOptions = .preferredContentSize
        next.contentViewController = host
        popover = next
        updateWatching()
        next.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
        host.view.window?.makeKey()
    }

    func popoverDidClose(_ notification: Notification) {
        popover = nil
        updateWatching()
    }

    private func updateWatching() {
        monitor.isWatched = popover != nil || windowOpen
        monitor.isWindowOpen = windowOpen
    }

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
        Task {
            // 正常退出通常几秒内完成；还在的话多半是在等用户确认保存。
            for _ in 0..<20 {
                try? await Task.sleep(for: .milliseconds(500))
                if !Quitter.isRunning(target) {
                    ModaHUD.shared.show(symbol: "checkmark.circle", message: tr(Format.chinese("已退出 \(app.name)"), "Quit \(app.name)"), tone: .success)
                    monitor.start()
                    return
                }
            }
            showStillRunning(app)
        }
    }

    private func showStillRunning(_ app: AppUsage) {
        ModaHUD.shared.show(symbol: "exclamationmark.circle",
                            message: tr(Format.chinese("\(app.name) 还没有退出，可能在等你确认"), "\(app.name) hasn’t quit yet. It may be waiting for you"), tone: .warning)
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
