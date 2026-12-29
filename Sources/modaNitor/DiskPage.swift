import Charts
import ModaAppCore
import ModaDesign
import SwiftUI

extension Format {
    static func disk(_ bytes: Double, rate: Bool = false, precise: Bool = false) -> String {
        let units = ["B", "KB", "MB", "GB", "TB", "PB"]
        var value = bytes, index = 0
        while value >= 1000, index < units.count - 1 {
            value /= 1000
            index += 1
        }
        let decimals = precise && index > 0 ? 2 : (value < 10 && index > 0 ? 1 : 0)
        let number = String(format: "%.*f", decimals, value)
        return "\(number) \(units[index])" + (rate ? "/s" : "")
    }
}

struct DiskPage: View {
    @ObservedObject var monitor: Monitor
    @ObservedObject var clock: HistoryClock
    let trace: FileTrace
    @ObservedObject var notifications: Notifications
    @Binding var query: String
    @Binding var focus: WriteTarget?
    @ViewState private var range = HistoryRange.live
    @ViewState private var history: DiskReport?
    @ViewState private var column = DiskColumn.writeRate
    @ViewState private var ascending = false
    @ViewState private var expanded: String?
    @ViewState private var selected: DiskProcess?
    @ViewState private var showAll = false
    @ViewState private var showSSD = false
    @ViewState private var driveID: String?

    private var live: Bool { range == .live }

    var body: some View {
        let drives = monitor.drives ?? []
        let selectedDrive = drives.first { $0.id == driveID } ?? drives.first
        HStack {
            ModaSegmentedPicker(tr("查看", "View"), selection: $showSSD, options: [false, true]) {
                $0 ? tr("SSD 健康", "SSD health") : tr("应用与进程", "Apps & PIDs")
            }
            if showSSD, let selectedDrive {
                Spacer()
                if drives.count > 1 {
                    ModaMenuPicker(tr("设备", "Drive"), selection: Binding(get: { selectedDrive.id }, set: { driveID = $0 }),
                                   options: drives.map(\.id)) { id in drives.first { $0.id == id }?.label ?? "—" }
                } else {
                    Text(selectedDrive.label).font(ModaTypography.caption)
                }
            }
        }
        .onChange(of: range) { _, _ in
            column = live ? .writeRate : .written
            ascending = false
            history = nil
        }
        if showSSD {
            if let selectedDrive {
                SSDPage(monitor: monitor, clock: clock, device: selectedDrive, range: $range)
                    .id("\(selectedDrive.id)-\(selectedDrive.connection)")
            } else {
                ModaEmptyState(symbol: "internaldrive", title: tr("暂无可用的 SSD 读数", "SSD readings unavailable"),
                               message: monitor.drives == nil
                                ? tr("暂时无法读取设备列表。", "The drive list is unavailable.")
                                : tr("系统未识别出可读取的固态整盘。", "No readable drive was identified as an SSD."))
                    .frame(maxWidth: .infinity)
            }
        } else {
            applications
        }
    }

    @ViewBuilder private var applications: some View {
        ModaSettingsCard {
            WriteAlertControls(notifications: notifications, expanded: false)
        }
        .task { await notifications.refreshAuthorizationStatus() }
        NotificationHint(notifications: notifications)
        HStack {
            ModaSegmentedPicker(tr("时间范围", "Range"), selection: $range, options: HistoryRange.allCases) { $0.title }
                .controlSize(.small)
            SearchField(text: $query)
        }
        .onChange(of: query) { _, _ in
            expanded = nil
            selected = nil
        }
        .task(id: range.reloadToken(savedMinute: clock.savedMinute)) {
            guard !live else { return }
            let end = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970 / 60) * 60)
            let next = await monitor.diskReport(since: end - range.seconds, until: end, step: range.step)
            if !Task.isCancelled { history = next }
        }
        if let focus {
            let running = monitor.snapshot?.apps.first { focus.matches($0.id) }
            HStack {
                Text(verbatim: focus.name).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                if monitor.snapshot != nil, running == nil {
                    Text(tr("已退出或不可用", "Exited or unavailable")).foregroundStyle(ModaTheme.quiet)
                }
                Spacer(minLength: 0)
                ignoreButton(focus)
                Button(tr("全部应用", "All apps")) { self.focus = nil; selected = nil }
                    .buttonStyle(ActionStyle(size: .small))
            }
            .font(ModaTypography.caption)
        }
        if live {
            let disk = monitor.disk
            content(DiskReport(total: disk.today, buckets: disk.recent, end: disk.recent.last?.date ?? Date()),
                    measured: disk.measured)
        } else if let history {
            content(history, measured: nil)
        } else {
            ProgressView().controlSize(.small).frame(maxWidth: .infinity)
        }
        Text(tr("只列出连续采样时有读写的进程。缓存命中的读取和短时进程可能漏计。每分钟存入本机，保留 30 天。",
                "Only processes with activity across consecutive readings appear. Cached reads and short-lived processes can be missed. Saved locally every minute for 30 days."))
            .font(ModaTypography.caption).foregroundStyle(ModaTheme.quiet).fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private func content(_ report: DiskReport, measured: Set<ProcessIdentity>?) -> some View {
        if report.total.seconds > 0 {
            let names = Dictionary(uniqueKeysWithValues: (monitor.snapshot?.apps ?? []).map { ($0.id, $0.name) })
            let apps = DiskApp.ranked(report, measured: measured, names: names, query: query, column: column,
                                      ascending: ascending, focus: focus)
            let app = apps.first { focus != nil || $0.id == expanded }
            let process = app?.processes.first { $0.id == selected }?.id
            if focus == nil || app != nil {
                DiskChart(report: report, range: range, app: app, process: process)
            }
            ModaSettingsCard {
                if apps.isEmpty, focus != nil {
                    missingTarget
                } else if apps.isEmpty, !query.isEmpty {
                    NoMatches(query: $query)
                } else if apps.isEmpty {
                    Text(tr("观测期间没有读写活动。", "No disk activity recorded.")).padding(.vertical, 12)
                } else {
                    HStack(spacing: 5) {
                        Text(tr("应用", "App")).frame(maxWidth: .infinity, alignment: .leading)
                        ForEach(DiskColumn.allCases, id: \.self) { header($0) }
                        Text(tr("文件", "Files")).frame(width: 27)
                    }
                    .font(ModaTypography.caption).foregroundStyle(ModaTheme.quiet).frame(height: 32)
                    LazyVStack(spacing: 0) {
                        ForEach(apps.enumerated().filter { showAll || !query.isEmpty || $0.offset < 15 || $0.element.id == expanded },
                                id: \.element.id) { _, item in
                            ModaSettingsDivider()
                            row(item)
                        }
                    }
                    if apps.count > 15, query.isEmpty {
                        ModaSettingsDivider()
                        ShowAllButton(showAll: $showAll, limit: 15, total: apps.count)
                    }
                }
            }
        } else if focus != nil, monitor.snapshot != nil {
            ModaSettingsCard { missingTarget }
        } else {
            ModaSettingsCard {
                ModaEmptyState(symbol: Page.disk.symbol, title: tr("暂无磁盘活动数据", "No disk activity data yet"),
                               message: live ? tr("等待连续两次可用的进程读数。", "Waiting for two consecutive process readings.")
                                   : tr("每分钟汇总一次，这段时间还没有记录。", "No minutes recorded in this range yet."))
                    .frame(maxWidth: .infinity)
            }
        }
    }

    private var missingTarget: some View {
        Text(tr("此范围内没有该应用的读写记录，可切换时间范围查看历史。", "No activity for this app in this range. Select another range to check its history."))
            .font(ModaTypography.caption).foregroundStyle(ModaTheme.quiet).padding(.vertical, 12)
    }

    private func header(_ key: DiskColumn) -> some View {
        let title = switch key {
        case .readRate: live ? tr("读取", "Read/s") : tr("平均读取", "Avg read/s")
        case .writeRate: live ? tr("写入", "Write/s") : tr("平均写入", "Avg write/s")
        case .read: live ? tr("今日读取", "Read today") : tr("累计读取", "Read")
        case .written: live ? tr("今日写入", "Written today") : tr("累计写入", "Written")
        }
        return Button {
            ascending = column == key && !ascending
            column = key
        } label: {
            HStack(spacing: 2) {
                Text(title).lineLimit(1).minimumScaleFactor(0.85)
                if column == key {
                    Image(systemName: ascending ? "chevron.up" : "chevron.down").font(.system(size: 8, weight: .bold))
                }
            }
            .frame(width: 71, height: 32, alignment: .trailing).contentShape(Rectangle())
            .foregroundStyle(column == key ? ModaTheme.accentText : ModaTheme.quiet)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(tr("按\(title)排序", "Sort by \(title)"))
        .accessibilityValue(column == key ? (ascending ? tr("正序", "Ascending") : tr("倒序", "Descending")) : "")
    }

    @ViewBuilder private func row(_ app: DiskApp) -> some View {
        let open = focus != nil || expanded == app.id
        HStack(spacing: 5) {
            appButton(app, open: open)
            traceButton(app, process: nil)
        }
        if open, focus == nil {
            ignoreButton(WriteTarget(id: WriteTarget.key(app.id), name: app.name))
                .padding(.leading, 16).padding(.bottom, 4)
        }
        ForEach(open ? app.processes : app.matches) { row in
            HStack(spacing: 5) {
                processButton(row, app: app)
                traceButton(app, process: row.id)
            }
        }
    }

    private func ignoreButton(_ target: WriteTarget) -> some View {
        let ignored = notifications.ignoredWrites[target.id] != nil
        return Button(ignored ? tr("恢复写入预警", "Restore write alerts") : tr("忽略写入预警", "Mute write alerts")) {
            notifications.setIgnored(target, !ignored)
        }
        .buttonStyle(ActionStyle(size: .small))
    }

    private func traceButton(_ app: DiskApp, process: DiskProcess?) -> some View {
        let target = TraceTarget(app: app.id, name: app.name, process: process)
        let enabled = !target.members(in: monitor.snapshot).isEmpty
        let name = process?.label ?? app.name
        return Button { trace.target = target } label: {
            Image(systemName: "doc.text.magnifyingglass").frame(width: 27, height: 27).contentShape(Rectangle())
        }
        .buttonStyle(.plain).foregroundStyle(ModaTheme.accentText)
        .disabled(!enabled).opacity(enabled ? 1 : 0.3)
        .accessibilityLabel(tr("追踪 \(name) 的文件读写", "Trace files for \(name)"))
        .help(enabled ? tr("追踪 \(name) 的文件读写", "Trace files for \(name)")
              : tr("当前用户没有可追踪的运行中进程。", "No eligible running process for this user."))
    }

    private func appButton(_ app: DiskApp, open: Bool) -> some View {
        Button {
            focus = nil
            expanded = open ? nil : app.id
            selected = nil
        } label: {
            HStack(spacing: 5) {
                DisclosureChevron(expanded: open)
                AppIcon(id: app.id)
                Text(verbatim: app.name).font(ModaTypography.body.weight(.medium))
                    .lineLimit(1).truncationMode(.middle).frame(maxWidth: .infinity, alignment: .leading)
                numbers(app.amounts)
            }
            .frame(minHeight: 38).contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(app.name)
        .accessibilityHint(open ? tr("收起进程", "Hide processes") : tr("展开进程并查看曲线", "Show processes and chart"))
    }

    private func processButton(_ row: DiskRow, app: DiskApp) -> some View {
        let process = row.id
        return Button {
            if focus == nil { expanded = app.id }
            selected = selected == process ? nil : process
        } label: {
            HStack(spacing: 5) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: process.name).lineLimit(1).truncationMode(.middle)
                    Text(verbatim: "PID \(process.identity.pid)").font(.system(size: 10, design: .monospaced))
                }
                .padding(.leading, 16).frame(maxWidth: .infinity, alignment: .leading)
                numbers(row.amounts)
            }
            .font(ModaTypography.caption)
            .foregroundStyle(selected == process ? ModaTheme.accentText : ModaTheme.quiet)
            .frame(minHeight: 36).contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(process.label + " · " + Date(timeIntervalSince1970: Double(process.identity.started) / 1e6).formatted())
        .accessibilityAddTraits(selected == process ? .isSelected : [])
    }

    private func numbers(_ amounts: DiskAmounts) -> some View {
        ForEach(DiskColumn.allCases, id: \.self) { key in
            Text(key.value(amounts).map { Format.disk($0, rate: key == .readRate || key == .writeRate) } ?? "—")
                .font(ModaTypography.caption.monospacedDigit()).fontWeight(column == key ? .semibold : .regular)
                .lineLimit(1).minimumScaleFactor(0.85).frame(width: 71, alignment: .trailing)
                .help(amounts.rate == nil ? tr("没有可比较的当前读数，保留已观测的累计量。", "No comparable live reading. Recorded totals are retained.") : "")
        }
    }
}

struct DiskPoint: TimelinePoint, Identifiable {
    let date: Date
    let rate: DiskBytes
    var segment = 0
    var id: Date { date }
}

struct DiskChart: View {
    let range: HistoryRange
    let end: Date
    let seconds: Double
    let series: [DiskPoint]
    let total: DiskBytes
    let title: String
    let network: Bool
    @ViewState private var cursor: Date?

    // 提前按所选应用或进程合计，移动指针时只需查找最近的点。
    init(report: DiskReport, range: HistoryRange, app: DiskApp?, process: DiskProcess?, network: Bool = false) {
        self.range = range
        self.network = network
        end = report.end
        seconds = report.total.seconds
        total = report.total.sum(app: app?.id, process: process)
        title = (network ? process?.name : process?.label) ?? app?.name ?? tr("全部应用", "All apps")
        var result: [DiskPoint] = []
        var missing = false
        for bucket in report.buckets {
            guard let rate = bucket.rate(app: app, process: process) else {
                missing = true
                continue
            }
            var point = DiskPoint(date: bucket.date, rate: rate)
            if let last = result.last {
                let gap = range == .live ? bucket.seconds + 1 : Double(range.step * 60)
                point.segment = last.segment + (missing || point.date.timeIntervalSince(last.date) > gap ? 1 : 0)
            }
            missing = false
            result.append(point)
        }
        series = result
    }

    var body: some View {
        let hover = cursor.flatMap { HistoryChart.nearest(to: $0, in: series, within: range == .live ? 6 : Double(range.step * 60)) }
        let value = hover?.rate ?? total
        ModaSettingsCard(paddingVertical: 10) {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 10) {
                    Text(verbatim: hover.map { range.time($0.date) } ?? title)
                        .lineLimit(1).truncationMode(.middle).fontWeight(.semibold)
                    Spacer(minLength: 0)
                    let read = Format.disk(value.read, rate: hover != nil)
                    let written = Format.disk(value.written, rate: hover != nil)
                    let today = range == .live && hover == nil
                    if network {
                        LegendItem(title: today ? tr("今日下载 \(read)", "Down today \(read)") : tr("下载 \(read)", "Down \(read)"),
                                   color: NetworkTint.down, line: true)
                        LegendItem(title: today ? tr("今日上传 \(written)", "Up today \(written)") : tr("上传 \(written)", "Up \(written)"),
                                   color: NetworkTint.up, line: true)
                    } else {
                        LegendItem(title: today ? tr("今日读取 \(read)", "Read today \(read)") : tr("读取 \(read)", "Read \(read)"),
                                   color: ModaTheme.success, line: true)
                        LegendItem(title: today ? tr("今日写入 \(written)", "Written today \(written)") : tr("写入 \(written)", "Written \(written)"),
                                   color: ModaTheme.accent, line: true)
                    }
                }
                Chart {
                    ForEach(series) { point in
                        line(point, point.rate.read, "read", network ? NetworkTint.down : ModaTheme.success)
                        line(point, point.rate.written, "written", network ? NetworkTint.up : ModaTheme.accent)
                    }
                    if let hover {
                        RuleMark(x: .value("", hover.date)).foregroundStyle(ModaTheme.quiet.opacity(0.5))
                    }
                }
                .chartYScale(domain: 0...max(1, (series.map { max($0.rate.read, $0.rate.written) }.max() ?? 0) * 1.1))
                .historyAxes(range, end: end, unit: { Format.disk($0, rate: true) }) { cursor = $0 }
                .frame(height: 100)
                .accessibilityLabel(network ? tr("\(title)收发速率", "Download and upload rates for \(title)")
                                    : tr("\(title)读写速率", "Read and write rates for \(title)"))
                Text(coverage).foregroundStyle(ModaTheme.quiet)
            }
            .font(ModaTypography.caption.monospacedDigit())
        }
    }

    private var coverage: String {
        let duration = seconds < 60 ? tr("\(Int(seconds)) 秒", "\(Int(seconds)) s") : Format.shortDuration(seconds)
        if range == .live {
            return tr("近 3 分钟速率 · 今日已观测 \(duration)", "Last 3 min · Observed \(duration) today")
        }
        let end = range.time(self.end)
        return seconds < range.seconds - 1
            ? tr("记录不完整 · 已观测 \(duration) · 截至 \(end)", "Partial history · Observed \(duration) · Through \(end)")
            : tr("已观测 \(duration) · 截至 \(end)", "Observed \(duration) · Through \(end)")
    }

    private func line(_ point: DiskPoint, _ value: Double, _ key: String, _ color: Color) -> some ChartContent {
        LineMark(x: .value("", point.date), y: .value("", value), series: .value("", "\(key)\(point.segment)"))
            .foregroundStyle(color).lineStyle(StrokeStyle(lineWidth: 1.6, lineJoin: .round)).symbol(.circle).symbolSize(5)
    }
}
