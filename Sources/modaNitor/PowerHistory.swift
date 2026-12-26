import Charts
import ModaAppCore
import ModaDesign
import SwiftUI

/// 供电历史：上面看电量，下面看充电器够不够用。两张图时间对齐，悬停时一起显示。
struct PowerHistory: View {
    @ObservedObject var monitor: Monitor
    @ObservedObject private var historyClock: HistoryClock
    @AppStorage("powerRange") private var range = HistoryRange.day
    @ViewState private var points: [PowerPoint]?
    @ViewState private var hovered: PowerPoint?

    init(monitor: Monitor) {
        self.monitor = monitor
        _historyClock = ObservedObject(wrappedValue: monitor.historyClock)
    }

    var body: some View {
        ModaSegmentedPicker(tr("时间范围", "Range"), selection: $range, options: HistoryRange.allCases) { $0.title }
            .task(id: range.reloadToken(savedMinute: historyClock.savedMinute)) { points = await monitor.powerPoints(range) }
        ModaSettingsCard {
            if let points, !points.isEmpty {
                PowerCharts(points: points, range: range, hovered: $hovered).padding(.vertical, 12)
            } else if points != nil {
                ModaEmptyState(symbol: "chart.xyaxis.line", title: tr("还没有供电历史", "No power history yet"),
                               message: tr("modaNitor 运行一两分钟后，这里就会有曲线。", "Charts appear after modaNitor has been running for a minute or two."))
                    .frame(maxWidth: .infinity)
            }
        }
        Text(tr("每分钟记录一次，保留 7 天，只存在这台 Mac 上。", "Recorded every minute and kept for 7 days on this Mac only."))
            .font(ModaTypography.caption).foregroundStyle(ModaTheme.quiet)
    }
}

struct PowerCharts: View {
    let points: [PowerPoint]
    let range: HistoryRange
    @Binding var hovered: PowerPoint?

    var body: some View {
        let end = Date(), start = end - range.seconds
        VStack(alignment: .leading, spacing: 6) {
            // 固定一行的位置，悬停时图表不会上下跳。
            Text(hovered.map(summary) ?? tr("移动指针查看某一刻的数值", "Move the pointer over the chart for details"))
                .foregroundStyle(hovered == nil ? ModaTheme.quiet : ModaTheme.ink)
            title(tr("电量", "Battery level")) {
                LegendItem(title: tr("插着电", "Plugged in"), color: ModaTheme.success.opacity(0.3))
            }
            Chart {
                ForEach(PowerPoint.pluggedSpans(points, step: range.step), id: \.lowerBound) { span in
                    RectangleMark(xStart: .value("", max(span.lowerBound, start)), xEnd: .value("", min(span.upperBound, end)))
                        .foregroundStyle(ModaTheme.success.opacity(0.14))
                }
                ForEach(points) { line($0, $0.percent) }
                cursor(\.percent)
            }
            .chartYScale(domain: 0...100)
            .historyAxes(range, end: end, unit: { "\(Int($0))%" }, onHover: hover)
            .frame(height: 104)
            .accessibilityLabel(tr("电量曲线", "Battery level chart"))
            .accessibilityValue(points.last.map(summary) ?? "")
            if points.contains(where: { $0.loadWatts != nil }) {
                title(tr("功率", "Power draw")) {
                    LegendItem(title: tr("Mac 用电", "Mac usage"), color: ModaTheme.accent, line: true)
                    LegendItem(title: tr("充电器供电", "From charger"), color: ModaTheme.success.opacity(0.3))
                }
                .padding(.top, 8)
                Chart {
                    ForEach(points) { point in
                        if let input = point.inputWatts {
                            AreaMark(x: .value("", point.date), y: .value("", input), series: .value("", point.segment))
                                .foregroundStyle(ModaTheme.success.opacity(0.24))
                        }
                    }
                    ForEach(points) { point in if let load = point.loadWatts { line(point, load) } }
                    cursor(\.loadWatts)
                }
                .chartYScale(domain: 0...max((points.flatMap { [$0.inputWatts ?? 0, $0.loadWatts ?? 0] }.max() ?? 0) * 1.15, 10))
                .historyAxes(range, end: end, unit: { tr("\($0.formatted()) 瓦", "\($0.formatted()) W") }, onHover: hover)
                .frame(height: 120)
                .accessibilityLabel(tr("功率曲线", "Power chart"))
                .accessibilityValue(points.last.map(summary) ?? "")
                Text(tr("插着电时，线高出绿色区域，说明充电器不够用，正在消耗电池。", "While plugged in, a line above the green area means the charger can’t keep up and the battery is draining."))
                    .foregroundStyle(ModaTheme.quiet).fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(ModaTypography.caption.monospacedDigit())
    }

    private func title(_ text: String, @ViewBuilder legend: () -> some View) -> some View {
        HStack(spacing: 12) {
            Text(text).fontWeight(.semibold)
            Spacer()
            legend().foregroundStyle(ModaTheme.quiet)
        }
    }

    private func line(_ point: PowerPoint, _ value: Double) -> some ChartContent {
        LineMark(x: .value("", point.date), y: .value("", value), series: .value("", "line\(point.segment)"))
            .foregroundStyle(ModaTheme.accent)
            .lineStyle(StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
    }

    @ChartContentBuilder private func cursor(_ value: (PowerPoint) -> Double?) -> some ChartContent {
        if let hovered {
            RuleMark(x: .value("", hovered.date)).foregroundStyle(ModaTheme.quiet.opacity(0.5)).lineStyle(StrokeStyle(lineWidth: 1))
            if let value = value(hovered) {
                PointMark(x: .value("", hovered.date), y: .value("", value)).foregroundStyle(ModaTheme.accent).symbolSize(36)
            }
        }
    }

    private func hover(_ date: Date?) {
        hovered = date.flatMap { HistoryChart.nearest(to: $0, in: points, within: Double(range.step) * 60 * 2) }
    }

    private func summary(_ point: PowerPoint) -> String {
        var parts = [tr("电量 \(Int(point.percent.rounded()))%", "Battery \(Int(point.percent.rounded()))%")]
        if let load = point.loadWatts { parts.append(tr("用电 \(Int(load.rounded())) 瓦", "using \(Int(load.rounded())) W")) }
        if !point.pluggedIn {
            parts.append(tr("没插电", "unplugged"))
        } else if let input = point.inputWatts {
            parts.append(tr("充电器供电 \(Int(input.rounded())) 瓦", "charger \(Int(input.rounded())) W"))
        }
        return "\(range.time(point.date))  " + parts.joined(separator: tr("，", ", "))
    }
}
