import ModaAppCore
import ModaDesign
import ModaDiagnostics
import ModaUpdate
import SwiftUI

enum Page: String, CaseIterable, Hashable {
    case usage, history, disk, network, sleep, power, slowdowns, general, updates

    var title: String {
        switch self {
        case .usage: tr("占用", "Usage")
        case .history: tr("历史", "History")
        case .disk: tr("磁盘活动", "Disk activity")
        case .network: tr("网络", "Network")
        case .sleep: tr("休眠", "Sleep")
        case .power: tr("供电", "Power")
        case .slowdowns: tr("卡顿记录", "Slowdowns")
        case .general: tr("通用")
        case .updates: tr("更新")
        }
    }

    var subtitle: String? {
        switch self {
        case .usage: tr("零散的进程归到真正打开它的应用。点名称查看说明。", "Processes are grouped under the app that opened them. Click a name for details.")
        case .history: tr("查看每个应用和进程过去的占用，已经退出的也在。", "See past usage for every app and process, including ones that have quit.")
        case .disk: tr("应用逻辑写入包含重复覆盖。可切换到 SSD，对照整盘写入趋势。",
                       "Logical app writes include overwrites. Compare drive activity under SSD health.")
        case .network: tr("看每个应用用了多少流量、连到哪里、经过哪里。", "See how much each app transfers, where it connects and what it passes through.")
        case .sleep: tr("查看是谁不让 Mac 自动休眠。", "See what is stopping your Mac from sleeping on its own.")
        case .power: tr("查看充电器和电池现在和过去的情况。", "Check the charger and battery, now and over time.")
        case .slowdowns: tr("卡完再打开，也能查到当时谁占得最多。只存在这台 Mac 上。", "See what was using the most during a slowdown, even after it’s over. Stored on this Mac only.")
        case .general, .updates: nil
        }
    }

    var symbol: String {
        switch self {
        case .usage: "chart.bar"
        case .history: "chart.xyaxis.line"
        case .disk: "internaldrive"
        case .network: "network"
        case .sleep: "moon"
        case .power: "bolt"
        case .slowdowns: "clock.arrow.circlepath"
        case .general: "gearshape"
        case .updates: "arrow.triangle.2.circlepath"
        }
    }

    var group: ModaSettingsNavGroup { self == .general || self == .updates ? .system : .primary }
}

struct SettingsView: View {
    @ObservedObject var controller: AppController
    @ObservedObject var monitor: Monitor
    @ObservedObject private var trace: FileTrace
    @ObservedObject private var updates = UpdateCenter.shared

    init(controller: AppController, monitor: Monitor) {
        self.controller = controller
        self.monitor = monitor
        trace = controller.fileTrace
    }

    var body: some View {
        ModaSettingsContainer(
            productSuffix: "Nitor",
            appIcon: AppController.appIcon,
            items: Page.allCases.map {
                ModaSettingsNavItem(id: $0, title: $0.title, symbol: $0.symbol, group: $0.group,
                                    hasBadge: $0 == .updates && updates.availableVersion != nil)
            },
            selection: $controller.page,
            pageTitle: controller.page.title,
            pageSubtitle: controller.page.subtitle
        ) {
            switch controller.page {
            case .usage: UsagePage(controller: controller, monitor: monitor)
            case .history: HistoryPage(controller: controller, monitor: monitor, historyClock: monitor.historyClock)
            case .disk:
                DiskPage(monitor: monitor, clock: monitor.historyClock, trace: trace,
                         notifications: controller.notifications, query: $controller.query, focus: $controller.writeFocus)
            case .network: NetworkPage(monitor: monitor, network: controller.network, query: $controller.query, tab: $controller.networkTab)
            case .sleep: SleepPage(controller: controller, monitor: monitor)
            case .power: PowerPage(monitor: monitor)
            case .slowdowns: SlowdownPage(monitor: monitor)
            case .general: GeneralPage(controller: controller, monitor: monitor, loginItem: controller.loginItem)
            case .updates:
                ModaUpdateView(
                    productSuffix: "Nitor",
                    appIcon: AppController.appIcon,
                    repositoryURL: URL(string: "https://github.com/ModaInnovation/modanitor")!,
                    releasesURL: URL(string: "https://github.com/ModaInnovation/modanitor/releases")!
                )
            }
        }
        // 再次点通知时也回到实时范围顶部。独立呈现追踪窗口，保留已授权的会话。
        .id(controller.diskOpenID)
        .sheet(item: $trace.target) { target in
            TraceSheet(target: target, trace: trace, monitor: monitor)
        }
    }
}

// MARK: - 通用

struct GeneralPage: View {
    @ObservedObject var controller: AppController
    @ObservedObject var monitor: Monitor
    @ObservedObject var loginItem: LoginItemController

    var body: some View {
        ModaSettingsSection(tr("启动")) {
            ModaLoginItemRow(controller: loginItem)
        }
        ModaSettingsSection(tr("界面")) {
            ModaAppearanceRow()
            ModaSettingsDivider()
            ModaLanguageRow()
            ModaSettingsDivider()
            ModaSettingRow(tr("菜单栏实时数值", "Menu bar live readout"),
                           detail: tr("正常运行时在菜单栏图标旁显示精简占用，避免占满刘海屏空间。", "Show a compact usage readout beside the menu bar icon while healthy.")) {
                Toggle("", isOn: $controller.showMenuBarReadout).labelsHidden()
                    .accessibilityLabel(tr("菜单栏实时数值", "Menu bar live readout"))
            }
        }
        ModaSettingsSection(tr("提醒", "Alerts")) {
            ModaSettingRow(tr("Mac 变慢时通知我", "Notify me when my Mac slows down"),
                           detail: tr("菜单栏图标始终会提示，这里再加一条系统通知。", "The menu bar icon always shows it. This adds a notification.")) {
                Toggle("", isOn: controller.notifications.binding(for: .slow)).labelsHidden()
                    .accessibilityLabel(tr("变慢通知", "Slowdown alerts"))
            }
            ModaSettingsDivider()
            WriteAlertControls(notifications: controller.notifications, expanded: true)
            ModaSettingsDivider()
            ModaSettingRow(tr("测试通知", "Test notification"),
                           detail: tr("发送一条测试通知，确认系统通知正常。", "Send a test notification to confirm alerts are delivered.")) {
                Button(tr("发送测试通知", "Send Test Notification")) {
                    Task { await controller.notifications.sendTestNotification() }
                }
                .buttonStyle(ActionStyle(size: .small))
            }
            if !monitor.dismissed.isEmpty {
                ModaSettingsDivider()
                let count = monitor.dismissed.count
                ModaSettingRow(tr("已关闭 \(count) 项提醒", count == 1 ? "1 muted alert" : "\(count) muted alerts")) {
                    Button(tr("恢复提醒", "Restore alerts")) { monitor.restoreDismissed() }.buttonStyle(ActionStyle(size: .small))
                }
            }
        }
        ModaSettingsSection(tr("网络", "Network")) {
            ModaSettingRow(tr("查询代理站点的国家或地区", "Look up where proxied sites are"),
                           detail: tr("把域名经你的代理发给 Cloudflare DNS（cloudflare-dns.com），用来显示国旗。", "Sends host names through your proxy to Cloudflare DNS (cloudflare-dns.com) to show flags.")) {
                Toggle("", isOn: Binding(get: { controller.network.locatesSites }, set: { controller.network.locatesSites = $0; controller.objectWillChange.send() }))
                    .labelsHidden().accessibilityLabel(tr("查询代理站点的国家或地区", "Look up where proxied sites are"))
            }
        }
        NotificationHint(notifications: controller.notifications)
        ModaDiagnosticsSection(config: AppController.feedback, center: .shared)
            .onAppear {
                loginItem.refresh()
                Task { await controller.notifications.refreshAuthorizationStatus() }
            }
    }
}
