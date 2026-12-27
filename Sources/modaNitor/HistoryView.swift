import Charts
import ModaAppCore
import ModaDesign
import SwiftUI

extension HistoryRange {
    var title: String {
        switch self {
        case .live: tr("实时", "Live")
        case .hour: tr("1 小时", "1 hour")
        case .day: tr("24 小时", "24 hours")
        case .week: tr("7 天", "7 days")
        case .month: tr("30 天", "30 days")
        }
    }

    func time(_ date: Date) -> String {
        date.formatted(Date.FormatStyle(date: seconds > 86400 ? .abbreviated : .omitted,
                                        time: self == .live ? .standard : .shortened, locale: ModaLocale.shared.locale))
    }

    fileprivate func axis(_ date: Date) -> String {
        let style = Date.FormatStyle(locale: ModaLocale.shared.locale)
        if self == .live { return date.formatted(style.hour().minute().second()) }
        return seconds > 86400 ? date.formatted(style.month(.defaultDigits).day()) : date.formatted(style.hour().minute())
    }

    /// 7 天聚合变化慢，不必每分钟全量重扫；已显示的结果继续留在屏幕上。
    func reloadToken(savedMinute: Int, extra: String = "") -> String {
        let stamp = seconds > 86400 ? savedMinute / 10 : savedMinute
        return extra.isEmpty ? "\(rawValue)-\(stamp)" : "\(rawValue)-\(extra)-\(stamp)"
    }
}

extension View {
    /// 所有历史曲线共用的坐标轴和悬停读数。
    func historyAxes(_ range: HistoryRange, end: Date, unit: @escaping (Double) -> String, onHover: @escaping (Date?) -> Void) -> some View {
        chartXScale(domain: end - range.seconds...end)
            .chartXAxis {
                AxisMarks(values: .automatic(desiredCount: 5)) { mark in
                    AxisGridLine().foregroundStyle(ModaTheme.separator)
                    // 太靠右的标签会被切掉一半，不如不显示。
                    AxisValueLabel { if let date = mark.as(Date.self), date < end - range.seconds * 0.06 { Text(range.axis(date)).font(.system(size: 10)).foregroundStyle(ModaTheme.quiet) } }
                }
            }
            .chartYAxis {
                AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) { mark in
                    AxisGridLine().foregroundStyle(ModaTheme.separator)
                    // 宽度一致，上下两张图的时间才能对齐。
                    AxisValueLabel { if let number = mark.as(Double.self) { Text(unit(number)).font(.system(size: 10)).foregroundStyle(ModaTheme.quiet).frame(minWidth: 34, alignment: .trailing) } }
                }
            }
            .chartOverlay { proxy in
                GeometryReader { geometry in
                    Rectangle().fill(.clear).contentShape(Rectangle()).onContinuousHover { phase in
                        guard case .active(let location) = phase, let frame = proxy.plotFrame else { return onHover(nil) }
                        onHover(proxy.value(atX: location.x - geometry[frame].minX))
                    }
                }
            }
    }
}

/// 图例里的一小块颜色。
struct LegendItem: View {
    let title: String
    let color: Color
    var line = false

    var body: some View {
        HStack(spacing: 5) {
            RoundedRectangle(cornerRadius: line ? 1 : 2).fill(color).frame(width: 10, height: line ? 2 : 10).accessibilityHidden(true)
            Text(title)
        }
    }
}

struct HistoryPage: View {
    @ObservedObject var controller: AppController
    @ObservedObject var monitor: Monitor
    @ObservedObject var historyClock: HistoryClock
    @AppStorage("historyRange") private var range = HistoryRange.hour
    @AppStorage("usageSort") private var byCPU = false
    @ViewState private var apps: [HistoryApp]?
    @ViewState private var sort: HistorySort?
    @ViewState private var showAll = false
    /// 展开的应用里正在看哪种进程，空字符串表示全部。
    @ViewState private var process = ""
    @ViewState private var confirmClear = false
    private let shortList = 15

    var body: some View {
        HStack {
            ModaSegmentedPicker(tr("时间范围", "Range"), selection: $range, options: HistoryRange.standard) { $0.title }
            SearchField(text: $controller.query)
            MetricPicker(byCPU: $byCPU)
        }
        .task(id: range.reloadToken(savedMinute: historyClock.savedMinute)) {
            var next = await monitor.historyApps(range)
            // 先保住已显示的列表，进程明细查完再替换，避免刷新时闪一下。
            if apps == nil { apps = next }
            let paths = next.map(\.id)
            await Task.detached(priority: .utility) { AppIconCache.shared.prewarm(paths) }.value
            let processes = await monitor.historyProcesses(range)
            for index in next.indices { next[index].processes = processes[next[index].id] ?? [] }
            apps = next
        }

        if let apps, !apps.isEmpty {
            let sorted = HistorySort.apply(sort, to: apps, byCPU: byCPU)
            let searching = !controller.query.trimmingCharacters(in: .whitespaces).isEmpty
            let visible = showAll || searching ? sorted : sorted.enumerated().filter { $0.offset < shortList || $0.element.id == controller.expandedHistory }.map(\.element)
            let matches = visible.compactMap { app in
                Usage.search(controller.query, name: app.name, id: app.id, processes: app.processes, processName: \.id).map { (app: app, processes: $0) }
            }
            ModaSettingsCard {
                if matches.isEmpty {
                    NoMatches(query: $controller.query, message: tr("可以换个时间范围再试。占用很小的进程没有记录。", "Try another time range. Very small processes aren’t recorded."))
                } else {
                    HStack(spacing: 8) {
                        header(.name, tr("应用", "App"), width: nil)
                        header(.average, tr("平均", "Average"), width: 74)
                        header(.peak, tr("最高", "Peak"), width: 74)
                        header(.time, tr("运行时长", "Active"), width: 122)
                    }
                }
                LazyVStack(spacing: 0) {
                    ForEach(matches, id: \.app.id) { app, processes in
                        ModaSettingsDivider()
                        row(app)
                        if !processes.isEmpty {
                            VStack(spacing: 0) {
                                ForEach(processes.sorted { byCPU ? $0.cores > $1.cores : $0.memory > $1.memory }) { processRow($0, in: app) }
                            }
                            .padding(.bottom, 8)
                        }
                        if controller.expandedHistory == app.id {
                            HistoryDetail(app: app, range: range, byCPU: byCPU, monitor: monitor, historyClock: historyClock, process: $process)
                        }
                    }
                }
                if sorted.count > shortList, !searching {
                    ModaSettingsDivider()
                    ShowAllButton(showAll: $showAll, limit: shortList, total: sorted.count)
                }
            }
        } else if apps != nil {
            ModaSettingsCard {
                ModaEmptyState(symbol: "chart.xyaxis.line", title: tr("还没有历史数据", "No history yet"),
                               message: tr("modaNitor 运行一两分钟后，这里就会有数据。", "Data appears after modaNitor has been running for a minute or two."))
                    .frame(maxWidth: .infinity)
            }
        }
        if apps != nil {
            HStack {
                Text(tr("占用和供电保留 7 天，磁盘活动保留 30 天。仅保存在本机。占用很小的不计入占用历史。",
                        "Usage and power are kept locally for 7 days, disk activity for 30 days. Usage history skips small processes."))
                    .font(ModaTypography.caption).foregroundStyle(ModaTheme.quiet).fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button(tr("清空历史", "Clear history")) { confirmClear = true }.buttonStyle(ActionStyle(destructive: true, size: .small))
            }
            .confirmationDialog(tr("清空全部历史数据？", "Clear all history?"), isPresented: $confirmClear) {
                Button(tr("清空", "Clear"), role: .destructive) {
                    controller.expandedHistory = nil
                    Task {
                        await monitor.clearHistory()
                        self.apps = await monitor.historyApps(range)
                    }
                }
                Button(tr("取消"), role: .cancel) {}
            } message: {
                Text(tr("占用、磁盘活动和供电历史都会清空，无法恢复。", "This permanently clears usage, disk activity and power history."))
            }
        }
    }

    private func row(_ app: HistoryApp) -> some View {
        let expanded = controller.expandedHistory == app.id
        return Button {
            process = ""
            controller.expandedHistory = expanded ? nil : app.id
        } label: {
            HStack(spacing: 8) {
                HStack(spacing: 7) {
                    DisclosureChevron(expanded: expanded)
                    AppIcon(id: app.id)
                    Text(verbatim: app.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                numbers(byCPU ? Format.cores(app.cores) : Format.memory(UInt64(app.memory)),
                        byCPU ? Format.cores(app.peakCores) : Format.memory(UInt64(app.peakMemory)),
                        Format.shortDuration(Double(app.minutes) * 60))
            }
            .font(ModaTypography.body.monospacedDigit())
            .frame(minHeight: 40)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(app.name)
        .accessibilityHint(expanded ? tr("收起曲线", "Hide chart") : tr("展开曲线", "Show chart"))
    }

    /// 搜索命中的进程，点一下直接看它自己的曲线。
    private func processRow(_ item: HistoryProcess, in app: HistoryApp) -> some View {
        let selected = controller.expandedHistory == app.id && process == item.id
        return Button {
            process = selected ? "" : item.id
            controller.expandedHistory = selected ? nil : app.id
        } label: {
            HStack(spacing: 8) {
                Text(verbatim: item.id).fontWeight(selected ? .semibold : .regular).lineLimit(1).truncationMode(.middle)
                    .padding(.leading, 42).frame(maxWidth: .infinity, alignment: .leading)
                numbers(byCPU ? Format.cores(item.cores) : Format.memory(UInt64(item.memory)),
                        byCPU ? Format.cores(item.peakCores) : Format.memory(UInt64(item.peakMemory)),
                        Format.shortDuration(Double(item.minutes) * 60))
            }
            .font(ModaTypography.caption.monospacedDigit())
            .foregroundStyle(selected ? ModaTheme.accentText : ModaTheme.quiet)
            .frame(height: 26)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(item.id)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityHint(selected ? tr("收起曲线", "Hide chart") : tr("展开曲线", "Show chart"))
    }

    private func header(_ column: HistorySort.Column, _ title: String, width: CGFloat?) -> some View {
        let active = sort?.column == column ? sort : nil
        return Button { sort = HistorySort.next(sort, clicking: column) } label: {
            HStack(spacing: 4) {
                Text(title).fontWeight(active == nil ? .regular : .semibold)
                Image(systemName: active.map { $0.ascending ? "chevron.up" : "chevron.down" } ?? "chevron.up.chevron.down")
                    .font(.system(size: 8, weight: .semibold)).opacity(active == nil ? 0.55 : 1).accessibilityHidden(true)
            }
            .font(ModaTypography.caption)
            .foregroundStyle(active == nil ? ModaTheme.quiet : ModaTheme.accentText)
            .lineLimit(1)
            // 整列都能点，不只是文字。
            .frame(maxWidth: width ?? .infinity, alignment: .leading)
            .frame(height: 32)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(tr("按\(title)排序", "Sort by \(title)"))
        .accessibilityValue(active.map { $0.ascending ? tr("正序", "Ascending") : tr("倒序", "Descending") } ?? "")
    }

    @ViewBuilder private func numbers(_ average: String, _ peak: String, _ time: String) -> some View {
        Text(average).frame(width: 74, alignment: .leading)
        Text(peak).frame(width: 74, alignment: .leading)
        Text(time).lineLimit(1).frame(width: 122, alignment: .leading)
    }
}

/// 展开后的曲线，以及这个应用里各种进程各自的历史。
private struct HistoryDetail: View {
    let app: HistoryApp
    let range: HistoryRange
    let byCPU: Bool
    @ObservedObject var monitor: Monitor
    @ObservedObject var historyClock: HistoryClock
    @Binding var process: String
    @ViewState private var points: [HistoryPoint] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HistoryChart(points: points, range: range, byCPU: byCPU, slowdowns: monitor.slowdowns)
            if app.processes.count > 1 {
                VStack(spacing: 1) {
                    processRow("", tr("全部进程", "All processes"), app.memory, app.peakMemory, app.cores, app.peakCores)
                    // 从搜索结果点进来的进程即使排在后面也要露出来。
                    let sorted = app.processes.sorted { byCPU ? $0.cores > $1.cores : $0.memory > $1.memory }
                    ForEach(sorted.enumerated().filter { $0.offset < 8 || $0.element.id == process }.map(\.element)) {
                        processRow($0.id, $0.id, $0.memory, $0.peakMemory, $0.cores, $0.peakCores)
                    }
                }
            }
        }
        .padding(12)
        .background(ModaTheme.well, in: RoundedRectangle(cornerRadius: ModaRadius.row, style: .continuous))
        .padding(.bottom, 10)
        .task(id: range.reloadToken(savedMinute: historyClock.savedMinute, extra: process)) {
            points = await monitor.historyPoints(app: app.id, process: process, range)
        }
    }

    private func processRow(_ id: String, _ title: String, _ memory: Double, _ peakMemory: Double, _ cores: Double, _ peakCores: Double) -> some View {
        let selected = process == id
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        return Button { process = id } label: {
            HStack(spacing: 8) {
                Text(verbatim: title).fontWeight(selected ? .semibold : .regular).lineLimit(1).truncationMode(.middle).frame(maxWidth: .infinity, alignment: .leading)
                Text(tr("平均 ", "Avg ") + (byCPU ? Format.cores(cores) : Format.memory(UInt64(memory)))).frame(width: 110, alignment: .leading)
                Text(tr("最高 ", "Peak ") + (byCPU ? Format.cores(peakCores) : Format.memory(UInt64(peakMemory)))).frame(width: 110, alignment: .leading)
            }
            .font(ModaTypography.caption.monospacedDigit())
            .foregroundStyle(selected ? ModaTheme.selectedText : ModaTheme.ink)
            .padding(.horizontal, 8)
            .frame(height: 26)
            .background(selected ? ModaTheme.selectedFill : .clear, in: shape)
            .overlay { if selected { shape.strokeBorder(ModaTheme.selectedBorder, lineWidth: 0.75) } }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct HistoryChart: View {
    let points: [HistoryPoint]
    let range: HistoryRange
    let byCPU: Bool
    let slowdowns: [Slowdown]
    @ViewState private var hovered: HistoryPoint?

    private func value(_ point: HistoryPoint) -> Double { byCPU ? point.cores : point.memory / Double(1 << 30) }
    private func label(_ average: Double, _ peak: Double) -> String {
        byCPU ? tr("平均 \(Format.cores(average))，最高 \(Format.cores(peak))", "Avg \(Format.cores(average)), peak \(Format.cores(peak))")
            : tr("平均 \(Format.memory(UInt64(average)))，最高 \(Format.memory(UInt64(peak)))", "Avg \(Format.memory(UInt64(average))), peak \(Format.memory(UInt64(peak)))")
    }

    var body: some View {
        let end = Date(), start = end - range.seconds
        let visibleSlowdowns = slowdowns.filter { $0.end > start }
        VStack(alignment: .leading, spacing: 6) {
            // 固定一行的位置，悬停时图表不会上下跳。
            HStack {
                Text(hovered.map { "\(range.time($0.date))  \(byCPU ? label($0.cores, $0.peakCores) : label($0.memory, $0.peakMemory))" }
                    ?? tr("移动指针查看某一刻的数值", "Move the pointer over the chart for details"))
                Spacer()
                if !visibleSlowdowns.isEmpty {
                    LegendItem(title: tr("卡顿时段", "Slowdown"), color: ModaTheme.danger.opacity(0.28))
                }
            }
            .font(ModaTypography.caption.monospacedDigit())
            .foregroundStyle(hovered == nil ? ModaTheme.quiet : ModaTheme.ink)
            Chart {
                ForEach(visibleSlowdowns) { event in
                    // 很短的卡顿在长时间范围里会细到看不见，至少画出千分之四的宽度。
                    RectangleMark(xStart: .value("", max(event.start, start)), xEnd: .value("", max(event.end, event.start + range.seconds * 0.004)))
                        .foregroundStyle(ModaTheme.danger.opacity(0.18))
                }
                ForEach(points) { point in
                    AreaMark(x: .value("", point.date), y: .value("", value(point)), series: .value("", point.segment))
                        .foregroundStyle(ModaTheme.accent.opacity(0.14))
                    LineMark(x: .value("", point.date), y: .value("", value(point)), series: .value("", point.segment))
                        .foregroundStyle(ModaTheme.accent)
                        .lineStyle(StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
                }
                // 只有一个点的时段画不出线，用圆点表示。
                ForEach(lonely) { PointMark(x: .value("", $0.date), y: .value("", value($0))).foregroundStyle(ModaTheme.accent).symbolSize(16) }
                if let hovered {
                    RuleMark(x: .value("", hovered.date)).foregroundStyle(ModaTheme.quiet.opacity(0.5)).lineStyle(StrokeStyle(lineWidth: 1))
                    PointMark(x: .value("", hovered.date), y: .value("", value(hovered))).foregroundStyle(ModaTheme.accent).symbolSize(36)
                }
            }
            .chartYScale(domain: 0...max((points.map(value).max() ?? 0) * 1.15, 0.1))
            .historyAxes(range, end: end, unit: { byCPU ? tr("\($0.formatted()) 核", "\($0.formatted()) c") : "\($0.formatted()) GB" }) { date in
                hovered = date.flatMap { Self.nearest(to: $0, in: points, within: Double(range.step) * 60 * 2) }
            }
            .frame(height: 132)
            .accessibilityLabel(tr("历史曲线", "History chart"))
            .accessibilityValue(points.last.map { byCPU ? label($0.cores, $0.peakCores) : label($0.memory, $0.peakMemory) } ?? "")
        }
    }

    private var lonely: [HistoryPoint] {
        let counts = Dictionary(grouping: points, by: \.segment).mapValues(\.count)
        return points.filter { counts[$0.segment] == 1 }
    }

    /// 断开的时段没有数据，不能显示成旁边的数值。
    static func nearest<Point: TimelinePoint>(to date: Date, in points: [Point], within limit: TimeInterval) -> Point? {
        points.min { abs($0.date.timeIntervalSince(date)) < abs($1.date.timeIntervalSince(date)) }
            .flatMap { abs($0.date.timeIntervalSince(date)) <= limit ? $0 : nil }
    }
}
