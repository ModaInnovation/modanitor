import ModaAppCore
import ModaDesign
import ModaDiagnostics
import ModaUpdate
import SwiftUI

enum Page: String, CaseIterable, Hashable {
    case usage, history, sleep, power, slowdowns, general, updates

    var title: String {
        switch self {
        case .usage: tr("占用", "Usage")
        case .history: tr("历史", "History")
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
    @ObservedObject private var updates = UpdateCenter.shared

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
            case .history: HistoryPage(controller: controller, monitor: monitor)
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
    }
}

// MARK: - 占用

struct MetricPicker: View {
    @Binding var byCPU: Bool

    var body: some View {
        ModaSegmentedPicker(tr("指标", "Metric"), selection: $byCPU, options: [false, true]) { $0 ? tr("处理器", "CPU") : tr("内存", "Memory") }
    }
}

struct SearchField: View {
    @Binding var text: String
    @FocusState private var focused: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: ModaRadius.control, style: .continuous)
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").font(.system(size: 11.5, weight: .medium)).foregroundStyle(ModaTheme.textTertiary).accessibilityHidden(true)
            TextField(tr("搜索应用或进程", "Search apps or processes"), text: $text)
                .textFieldStyle(.plain)
                .font(ModaTypography.caption)
                .focused($focused)
                .onExitCommand { text = "" }
            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 11.5)).foregroundStyle(ModaTheme.textTertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(tr("清除搜索", "Clear search"))
            }
        }
        .padding(.horizontal, 9)
        .frame(maxWidth: .infinity)
        .frame(height: 28)
        .background(ModaTheme.surfaceWell, in: shape)
        .overlay(shape.strokeBorder(focused ? ModaTheme.selectedBorder : ModaTheme.separator, lineWidth: 0.75))
        .background {
            Button("") { focused = true }.keyboardShortcut("f").opacity(0).accessibilityHidden(true)
        }
    }
}

struct NoMatches: View {
    @Binding var query: String
    var message: String?

    var body: some View {
        ModaEmptyState(symbol: "magnifyingglass", title: tr("没有匹配的应用或进程", "No matching apps or processes"), message: message,
                       actionTitle: tr("清除搜索", "Clear search")) { query = "" }
            .frame(maxWidth: .infinity)
    }
}

struct ShowAllButton: View {
    @Binding var showAll: Bool
    let limit: Int
    let total: Int

    var body: some View {
        Button(showAll ? tr("只看前 \(limit) 个", "Show top \(limit)") : tr("显示全部 \(total) 个", "Show all \(total)")) { showAll.toggle() }
            .buttonStyle(.plain)
            .foregroundStyle(ModaTheme.accentText)
            .font(ModaTypography.body)
            .frame(maxWidth: .infinity, minHeight: 36)
            .contentShape(Rectangle())
    }
}

struct DisclosureChevron: View {
    let expanded: Bool

    var body: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(ModaTheme.quiet)
            .rotationEffect(.degrees(expanded ? 90 : 0))
            .frame(width: 10)
            .accessibilityHidden(true)
    }
}

struct AppIcon: View {
    let id: String

    var body: some View {
        // 已经删除的应用取不到图标，用通用符号代替。
        if id.hasSuffix(".app"), FileManager.default.fileExists(atPath: id) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: id)).resizable().frame(width: 18, height: 18)
        } else {
            Image(systemName: id.hasSuffix(".app") ? "app.dashed" : Usage.isSystemPath(id) ? "gearshape" : "terminal")
                .font(.system(size: 12)).foregroundStyle(ModaTheme.quiet).frame(width: 18, height: 18)
        }
    }
}

private enum Column {
    static let memory: CGFloat = 128
    static let cpu: CGFloat = 116
    static let count: CGFloat = 44
    static let action: CGFloat = 62
}

struct UsagePage: View {
    @ObservedObject var controller: AppController
    @ObservedObject var monitor: Monitor
    @AppStorage("usageSort") private var byCPU = false
    @ViewState private var showAll = false
    private let shortList = 12

    var body: some View {
        if let snapshot = monitor.snapshot {
            let sorted = snapshot.apps.sorted {
                byCPU ? ($0.cores, $0.memory) > ($1.cores, $1.memory) : ($0.memory, $0.cores) > ($1.memory, $1.cores)
            }
            // 从诊断结果点进来的应用即使排在后面也要露出来。
            let searching = !controller.query.trimmingCharacters(in: .whitespaces).isEmpty
            let visible = showAll || searching ? sorted : sorted.enumerated().filter { $0.offset < shortList || $0.element.id == controller.expandedApp }.map(\.element)
            let matches = visible.compactMap { app in
                Usage.search(controller.query, name: app.name, id: app.id, processes: app.processes, processName: \.name).map { (app: app, processes: $0) }
            }
            // 查询运行中的应用较慢，整张表只查一次。
            let running = NSWorkspace.shared.runningApplications
            HStack {
                MetricPicker(byCPU: $byCPU)
                SearchField(text: $controller.query)
                Text(summary(snapshot)).font(ModaTypography.caption).foregroundStyle(ModaTheme.quiet).fixedSize()
            }
            ModaSettingsCard {
                if matches.isEmpty { NoMatches(query: $controller.query) } else { header }
                // 全部展开有几百行，只创建看得到的部分。
                LazyVStack(spacing: 0) {
                    ForEach(matches, id: \.app.id) { app, processes in
                        ModaSettingsDivider()
                        UsageRow(app: app, matches: processes.sorted { byCPU ? $0.cores > $1.cores : $0.memory > $1.memory }, byCPU: byCPU,
                                 share: byCPU ? app.cores / max(sorted.first?.cores ?? 1, 0.01) : Double(app.memory) / Double(max(sorted.first?.memory ?? 1, 1)),
                                 running: running, processes: snapshot.processesByPID, ownerByPID: snapshot.ownerByPID, controller: controller)
                    }
                }
                if sorted.count > shortList, !searching {
                    ModaSettingsDivider()
                    ShowAllButton(showAll: $showAll, limit: shortList, total: sorted.count)
                }
            }
        } else {
            Text(tr("正在检查…", "Checking…")).foregroundStyle(ModaTheme.quiet)
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text(tr("应用", "App")).frame(maxWidth: .infinity, alignment: .leading)
            Text(tr("内存", "Memory")).frame(width: byCPU ? 64 : Column.memory, alignment: .leading)
            Text(tr("处理器", "CPU")).frame(width: byCPU ? Column.cpu : 64, alignment: .leading)
            Text(tr("进程", "Procs")).frame(width: Column.count, alignment: .leading)
            Color.clear.frame(width: Column.action, height: 1)
        }
        .font(ModaTypography.caption)
        .foregroundStyle(ModaTheme.quiet)
        .frame(height: 32)
        .accessibilityHidden(true)
    }

    private func summary(_ snapshot: Snapshot) -> String {
        let pressure = switch snapshot.pressure {
        case .normal: tr("内存压力正常", "Memory pressure normal")
        case .warning: tr("内存紧张", "Memory is tight")
        case .critical: tr("内存严重不足", "Memory critically low")
        }
        return tr("\(pressure)，处理器 \(Int(snapshot.busy * 100))%", "\(pressure), CPU \(Int(snapshot.busy * 100))%")
    }
}

private struct UsageRow: View {
    let app: AppUsage
    /// 搜索命中的进程，没有搜索时为空。
    let matches: [ProcessUsage]
    let byCPU: Bool
    let share: Double
    let running: [NSRunningApplication]
    let processes: [pid_t: ProcessReading]
    let ownerByPID: [pid_t: String]
    @ObservedObject var controller: AppController
    @Environment(\.accessibilityReduceMotion) private var reducedMotion

    private var expanded: Bool { controller.expandedApp == app.id }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    withAnimation(ModaMotion.animation(reducedMotion: reducedMotion)) { controller.expandedApp = expanded ? nil : app.id }
                } label: {
                    HStack(spacing: 7) {
                        DisclosureChevron(expanded: expanded)
                        AppIcon(id: app.id)
                        Text(verbatim: app.name).font(ModaTypography.body.weight(.medium)).lineLimit(1).truncationMode(.middle)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(app.name)
                .accessibilityLabel(app.name)
                .accessibilityValue("\(Format.memory(app.memory)), \(Format.cores(app.cores))")
                .accessibilityHint(expanded ? tr("收起说明", "Hide details") : tr("展开说明", "Show details"))
                value(Format.memory(app.memory), meter: !byCPU, width: byCPU ? 64 : Column.memory)
                value(Format.cores(app.cores), meter: byCPU, width: byCPU ? Column.cpu : 64)
                Text(verbatim: "\(app.count)").frame(width: Column.count, alignment: .leading)
                trailing.frame(width: Column.action, alignment: .trailing)
            }
            .font(ModaTypography.body.monospacedDigit())
            .frame(minHeight: 40)
            if !matches.isEmpty { VStack(spacing: 0) { ForEach(matches, id: \.name, content: processRow) }.padding(.bottom, 8) }
            if expanded { UsageDetail(app: app, processes: processes, ownerByPID: ownerByPID, controller: controller) }
        }
    }

    private func processRow(_ process: ProcessUsage) -> some View {
        HStack(spacing: 8) {
            Text(verbatim: process.name).lineLimit(1).truncationMode(.middle).help(process.name)
                .padding(.leading, 42).frame(maxWidth: .infinity, alignment: .leading)
            // 和上面一行的数字对齐，让开占用条的位置。
            Text(Format.memory(process.memory)).padding(.leading, byCPU ? 0 : 56).frame(width: byCPU ? 64 : Column.memory, alignment: .leading)
            Text(Format.cores(process.cores)).padding(.leading, byCPU ? 56 : 0).frame(width: byCPU ? Column.cpu : 64, alignment: .leading)
            Text(verbatim: "\(process.count)").frame(width: Column.count, alignment: .leading)
            Color.clear.frame(width: Column.action, height: 1)
        }
        .font(ModaTypography.caption.monospacedDigit())
        .foregroundStyle(ModaTheme.quiet)
        .frame(height: 26)
        .accessibilityElement(children: .combine)
    }

    private func value(_ text: String, meter: Bool, width: CGFloat) -> some View {
        HStack(spacing: 8) {
            if meter {
                Capsule().fill(ModaTheme.well)
                    .overlay(alignment: .leading) { Capsule().fill(ModaTheme.accent).frame(width: max(2, 48 * min(share, 1))) }
                    .frame(width: 48, height: 5)
                    .accessibilityHidden(true)
            }
            Text(text).lineLimit(1).fixedSize()
        }
        .frame(width: width, alignment: .leading)
    }

    @ViewBuilder private var trailing: some View {
        if app.isSystem {
            Text(tr("系统", "System")).font(ModaTypography.caption).foregroundStyle(ModaTheme.quiet)
        } else if Quitter.target(for: app, running: running) != nil {
            Button(tr("退出", "Quit")) { controller.quit(app) }
                .buttonStyle(ActionStyle(size: .small))
                .accessibilityLabel(tr(Format.chinese("退出 \(app.name)"), "Quit \(app.name)"))
        }
    }
}

private struct UsageDetail: View {
    private struct InspectionKey: Equatable {
        let appID: String
        let pid: pid_t
        let started: UInt64
        let children: [ProcessIdentity]
        let refreshNonce: Int
    }

    let app: AppUsage
    let processes: [pid_t: ProcessReading]
    let ownerByPID: [pid_t: String]
    @ObservedObject var controller: AppController
    @ViewState private var chain: [String] = []
    @ViewState private var devChildren: [AttributedProcess] = []
    @ViewState private var refreshNonce = 0

    private var inspectionKey: InspectionKey {
        let myUID = getuid()
        let myPID = getpid()
        let owned = processes.values.compactMap { process -> ProcessIdentity? in
            guard ownerByPID[process.pid] == app.id, process.uid == myUID,
                  process.pid > 1, process.pid != myPID, !Usage.isSystemPath(process.path) else { return nil }
            return ProcessIdentity(pid: process.pid, started: process.started)
        }.sorted { ($0.pid, $0.started) < ($1.pid, $1.started) }
        return InspectionKey(appID: app.id, pid: app.largest.pid, started: app.largest.started, children: owned, refreshNonce: refreshNonce)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(Diagnosis.explanation(app)).foregroundStyle(ModaTheme.quiet).fixedSize(horizontal: false, vertical: true)
            if chain.count > 1 {
                HStack(spacing: 6) {
                    Text(tr("启动来源", "Started by")).foregroundStyle(ModaTheme.quiet)
                    ForEach(Array(chain.enumerated()), id: \.offset) { index, name in
                        if index > 0 { Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold)).foregroundStyle(ModaTheme.quiet).accessibilityHidden(true) }
                        Text(verbatim: name).font(ModaTypography.mono).lineLimit(1).truncationMode(.middle)
                    }
                }
            }
            if !devChildren.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(tr("开发与 AI 子进程", "Dev & AI processes")).foregroundStyle(ModaTheme.quiet)
                        Spacer()
                        Button { refreshNonce &+= 1 } label: {
                            Image(systemName: "arrow.clockwise").font(.system(size: 10, weight: .semibold)).foregroundStyle(ModaTheme.quiet)
                        }
                        .buttonStyle(.plain)
                        .help(tr("刷新监听端口和目录", "Refresh ports and working directory"))
                        .accessibilityLabel(tr("刷新", "Refresh"))
                    }
                    .padding(.top, 2)
                    ForEach(devChildren) { child in
                        let liveMemory = processes[child.pid].flatMap { $0.started == child.started ? $0.memory : nil } ?? child.memory
                        AttributedChildRow(child: child, memory: liveMemory) { controller.stopChildProcess(child, in: app) }
                    }
                }
            }
            Button(tr("查看历史", "See history")) { controller.openHistory(app) }.buttonStyle(ActionStyle(size: .small)).padding(.top, 2)
        }
        .font(ModaTypography.caption)
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ModaTheme.well, in: RoundedRectangle(cornerRadius: ModaRadius.row, style: .continuous))
        .padding(.bottom, 10)
        .task(id: inspectionKey) {
            let app = self.app
            let processes = self.processes
            let ownerByPID = self.ownerByPID
            let (resolvedChain, resolvedChildren) = await Task.detached(priority: .utility) {
                (Usage.chain(for: app, in: processes),
                 DevAttribution.inspect(app: app, processes: processes, ownerByPID: ownerByPID))
            }.value
            guard !Task.isCancelled else { return }
            chain = resolvedChain
            devChildren = resolvedChildren
            // 刚启动的开发服务器可能稍后才绑定端口，展开期间轻量复查两次。
            for _ in 0..<2 {
                let pending = devChildren.filter { $0.ports.isEmpty }.map(\.pid)
                guard !pending.isEmpty else { break }
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled else { return }
                let updatedPorts = await Task.detached(priority: .utility) {
                    Dictionary(uniqueKeysWithValues: pending.map { ($0, DevAttribution.listeningPorts(for: $0)) })
                }.value
                guard !Task.isCancelled else { return }
                var next = devChildren
                var changed = false
                for index in next.indices {
                    if let ports = updatedPorts[next[index].pid], !ports.isEmpty, next[index].ports != ports {
                        next[index].ports = ports
                        changed = true
                    }
                }
                if changed { devChildren = next }
            }
        }
    }
}

private struct AttributedChildRow: View {
    let child: AttributedProcess
    let memory: UInt64
    let onStop: () -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: ModaRadius.control, style: .continuous)
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(verbatim: child.label).font(ModaTypography.caption.weight(.medium)).lineLimit(1).truncationMode(.middle)
                Text(verbatim: "PID \(child.pid)").font(ModaTypography.mono).foregroundStyle(ModaTheme.textTertiary).fixedSize()
                ForEach(child.ports.prefix(3), id: \.self) { port in
                    let pill = Capsule()
                    Text(verbatim: port.displayText)
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(ModaTheme.accentText)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(ModaTheme.accentSubtle, in: pill)
                        .overlay(pill.strokeBorder(ModaTheme.selectedBorder, lineWidth: 0.5))
                        .fixedSize()
                }
                Spacer(minLength: 4)
                Text(Format.memory(memory)).font(ModaTypography.caption.monospacedDigit()).foregroundStyle(ModaTheme.quiet).fixedSize()
                if child.canStop {
                    Button(tr("停止", "Stop"), action: onStop)
                        .buttonStyle(ActionStyle(destructive: true, size: .small))
                        .accessibilityLabel(tr("停止 \(child.label)", "Stop \(child.label)"))
                }
            }
            if let shortCWD = child.shortCWD {
                HStack(spacing: 4) {
                    Image(systemName: "folder").font(.system(size: 9.5)).foregroundStyle(ModaTheme.textTertiary).accessibilityHidden(true)
                    Text(verbatim: shortCWD).font(.system(size: 11, design: .monospaced)).foregroundStyle(ModaTheme.quiet)
                        .lineLimit(1).truncationMode(.middle)
                }
                .help(child.cwd ?? shortCWD)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(ModaTheme.card.opacity(0.6), in: shape)
        .overlay(shape.strokeBorder(ModaTheme.separator, lineWidth: 0.5))
    }
}

// MARK: - 休眠

struct SleepPage: View {
    @ObservedObject var controller: AppController
    @ObservedObject var monitor: Monitor

    private var rows: [(app: AppUsage, since: Date)] {
        guard let snapshot = monitor.snapshot else { return [] }
        var earliest: [String: Date] = [:]
        for blocker in snapshot.blockers {
            guard let owner = snapshot.ownerByPID[blocker.pid] else { continue }
            earliest[owner] = min(earliest[owner] ?? .distantFuture, blocker.since)
        }
        return snapshot.apps.compactMap { app in earliest[app.id].map { (app, $0) } }.sorted { $0.since < $1.since }
    }

    var body: some View {
        ModaSettingsCard {
            if rows.isEmpty {
                ModaSettingRow(tr("没有应用阻止休眠", "No app is preventing sleep"), "checkmark.circle") { EmptyView() }
            }
            ForEach(Array(rows.enumerated()), id: \.element.app.id) { index, row in
                if index > 0 { ModaSettingsDivider() }
                ModaSettingRow(row.app.name, detail: tr("已阻止 \(Format.duration(Date().timeIntervalSince(row.since)))", "Awake for \(Format.duration(Date().timeIntervalSince(row.since)))")) {
                    if row.app.isSystem {
                        Text(tr("系统", "System")).font(ModaTypography.caption).foregroundStyle(ModaTheme.quiet)
                    } else if Quitter.target(for: row.app) != nil {
                        Button(tr("退出", "Quit")) { controller.quit(row.app) }.buttonStyle(ActionStyle(size: .small))
                    }
                }
            }
        }
        ModaSettingsSection(tr("提醒", "Alerts")) {
            ModaSettingRow(tr("有应用阻止休眠超过 1 小时，就通知我", "Notify me when an app prevents sleep for over an hour"),
                           detail: tr("点过「这是我要的」的不会通知。", "Skips anything you marked as intended.")) {
                Toggle("", isOn: controller.notifications.binding(for: .sleep)).labelsHidden()
                    .accessibilityLabel(tr("阻止休眠通知", "Sleep alerts"))
            }
        }
        .onAppear { Task { await controller.notifications.refreshAuthorizationStatus() } }
        NotificationHint(notifications: controller.notifications)
    }
}

// MARK: - 供电

struct PowerPage: View {
    @ObservedObject var monitor: Monitor

    var body: some View {
        let power = monitor.snapshot?.power ?? PowerState()
        if power.hasBattery { PowerHistory(monitor: monitor) }
        ModaSettingsSection(tr("充电器", "Charger")) {
            if let watts = power.adapterWatts, watts > 0 {
                ModaSettingRow(tr("供电功率", "Power"), detail: Diagnosis.isLowPower(watts, performanceCores: monitor.performanceCores)
                    ? tr("平时够用。想在高负载时也稳定，换用功率更高的充电器，直接插在 Mac 上。", "Fine for everyday use. For sustained heavy work, plug a higher-wattage charger straight into your Mac.") : nil) {
                    value(tr("\(watts) 瓦", "\(watts) W"))
                }
                if let volts = power.adapterVolts, let amps = power.adapterAmps {
                    ModaSettingsDivider()
                    ModaSettingRow(tr("电压和电流", "Voltage and current")) { value(String(format: "%.0f V · %.1f A", volts, amps)) }
                }
            } else {
                ModaSettingRow(power.hasBattery ? tr("没有连接充电器", "No charger connected") : tr("这台 Mac 直接用电源供电", "This Mac runs on wall power")) { EmptyView() }
            }
        }
        if power.hasBattery {
            ModaSettingsSection(tr("电池", "Battery")) {
                ModaSettingRow(tr("电量", "Charge"), detail: status(power)) { value(power.percent.map { "\($0)%" } ?? "—") }
                ModaSettingsDivider()
                ModaSettingRow(tr("最大容量", "Maximum capacity"), detail: tr("与「系统设置」一致，相对于全新时。", "Same as System Settings, relative to new.")) {
                    value(monitor.maximumCapacity ?? "—")
                }
                ModaSettingsDivider()
                ModaSettingRow(tr("循环次数", "Cycle count")) { value(power.cycles.map(String.init) ?? "—") }
            }
            .task { await monitor.loadMaximumCapacity() }
        }
    }

    private func status(_ power: PowerState) -> String {
        if !power.pluggedIn { return tr("正在使用电池", "On battery") }
        if power.charging { return tr("正在充电", "Charging") }
        if let current = power.batteryMilliamps, current < -300 { return tr("插着电，但还在掉电", "Plugged in, but draining") }
        return tr("已接通电源，没有在充电", "Plugged in, not charging")
    }

    private func value(_ text: String) -> some View {
        Text(verbatim: text).font(ModaTypography.body.monospacedDigit()).foregroundStyle(ModaTheme.quiet)
    }
}

// MARK: - 卡顿记录

struct SlowdownPage: View {
    @ObservedObject var monitor: Monitor
    @ViewState private var confirmClear = false

    private var events: [Slowdown] { monitor.slowdowns }

    var body: some View {
        if events.isEmpty {
            ModaSettingsCard {
                ModaEmptyState(symbol: "checkmark.circle", title: tr("还没有卡顿记录", "No slowdowns yet"),
                               message: tr("内存不足、处理器跑满或过热持续 15 秒以上，会记在这里。", "Low memory, a full CPU or overheating for 15 seconds or more shows up here."))
                    .frame(maxWidth: .infinity)
            }
        } else {
            ModaSettingsCard {
                row(tr("时间", "Time"), tr("持续", "Duration"), tr("占用最多", "Using the most"), tr("类型", "Type"))
                    .font(ModaTypography.caption).foregroundStyle(ModaTheme.quiet).frame(height: 32)
                ForEach(events) { event in
                    ModaSettingsDivider()
                    row(event.start.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: ModaLocale.shared.locale)),
                        event == monitor.log.current ? tr("正在发生", "Ongoing") : Format.shortDuration(event.end.timeIntervalSince(event.start)),
                        event.cause, event.kind.title)
                        .font(ModaTypography.body.monospacedDigit()).frame(minHeight: 38)
                }
            }
            HStack {
                Spacer()
                Button(tr("清空记录", "Clear")) { confirmClear = true }
                    .buttonStyle(ActionStyle(destructive: true, size: .small))
                    .disabled(monitor.log.events.isEmpty)
            }
            .confirmationDialog(tr("清空全部卡顿记录？", "Clear all slowdowns?"), isPresented: $confirmClear) {
                Button(tr("清空", "Clear"), role: .destructive) { monitor.clearLog() }
                Button(tr("取消"), role: .cancel) {}
            } message: {
                Text(tr("清空后无法恢复。", "This can’t be undone."))
            }
        }
    }

    private func row(_ time: String, _ duration: String, _ cause: String, _ kind: String) -> some View {
        HStack(spacing: 10) {
            Text(time).frame(width: 150, alignment: .leading)
            Text(duration).frame(width: 90, alignment: .leading)
            Text(verbatim: cause).lineLimit(1).truncationMode(.middle).frame(maxWidth: .infinity, alignment: .leading)
            Text(kind).frame(width: 84, alignment: .leading)
        }
        .lineLimit(1)
        .accessibilityElement(children: .combine)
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
            ModaSettingRow(tr("测试通知", "Test notification"),
                           detail: tr("发送一条测试通知，确认系统通知正常。", "Send a test notification to confirm alerts are delivered.")) {
                Button(tr("发送测试通知", "Send Test Notification")) {
                    Task { await controller.notifications.sendTestNotification() }
                }
                .buttonStyle(ActionStyle(size: .small))
            }
            if !monitor.dismissed.isEmpty {
                ModaSettingsDivider()
                ModaSettingRow(tr("已忽略 \(monitor.dismissed.count) 项提醒", "\(monitor.dismissed.count) dismissed")) {
                    Button(tr("恢复提醒", "Restore")) { monitor.restoreDismissed() }.buttonStyle(ActionStyle(size: .small))
                }
            }
        }
        NotificationHint(notifications: controller.notifications)
        ModaDiagnosticsSection(config: AppController.feedback, center: .shared, extraSectionsProvider: { [] })
            .onAppear {
                loginItem.refresh()
                Task { await controller.notifications.refreshAuthorizationStatus() }
            }
    }
}

private struct NotificationHint: View {
    @ObservedObject var notifications: Notifications

    var body: some View {
        if notifications.denied {
            ModaInlineBanner(tone: .warning, message: tr("系统没有允许 modaNitor 发送通知。", "modaNitor isn’t allowed to send notifications."),
                             actionTitle: tr("打开系统设置", "Open System Settings"), onAction: notifications.openSystemSettings)
        }
    }
}
