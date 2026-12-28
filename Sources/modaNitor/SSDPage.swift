import Charts
import Combine
import ModaAppCore
import ModaDesign
import SwiftUI

extension SSDDevice {
    var label: String {
        let location = builtIn.map { $0 ? tr("内置", "Internal") : tr("外置", "External") }
        return [location, name, capacity.map { Format.disk(Double($0)) }].compactMap { $0 }.joined(separator: " · ")
    }
}

// 设置窗口关闭后仍保留视图。菜单弹窗也会加快采样，不能用采样频率判断本页是否可见。
private struct SSDWindowVisibility: NSViewRepresentable {
    @Binding var visible: Bool

    final class Observer: NSView {
        var visibility: Binding<Bool>?
        private var observation: AnyCancellable?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observation = nil
            guard let window else { return }
            observation = window.publisher(for: \.isVisible)
                .combineLatest(window.publisher(for: \.isMiniaturized)) { $0 && !$1 }
                .removeDuplicates()
                .receive(on: RunLoop.main)
                .sink { [weak self] in self?.visibility?.wrappedValue = $0 }
        }
    }

    func makeNSView(context: Context) -> Observer { Observer() }
    func updateNSView(_ view: Observer, context: Context) { view.visibility = $visible }
}

struct SSDPage: View {
    @ObservedObject var monitor: Monitor
    @ObservedObject var clock: HistoryClock
    let device: SSDDevice
    @Binding var range: HistoryRange
    @ViewState private var health: SSDHealth?
    @ViewState private var checked: Date?
    @ViewState private var visible = false
    @ViewState private var history: (range: HistoryRange, end: Date, points: [SSDPoint])?
    @ViewState private var readFailed = false

    var body: some View {
        let now = monitor.sampleDate ?? Date()
        ModaSettingsCard(paddingVertical: 12) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("NVMe SMART").font(ModaTypography.sectionTitle)
                    Spacer()
                    if let checked {
                        Text(HistoryRange.live.time(checked)).foregroundStyle(ModaTheme.quiet)
                    }
                }
                if let health { details(health) } else { ProgressView().controlSize(.small) }
            }
            .font(ModaTypography.caption)
        }
        // 只在查看当前设备时查询 SMART，日常轮询只取注册表计数。
        .background(SSDWindowVisibility(visible: $visible))
        .task(id: visible ? Int(now.timeIntervalSince1970 / 300) : nil) {
            guard visible, !Task.isCancelled else { return }
            let next = await Task.detached(priority: .utility, operation: device.readHealth).value
            guard !Task.isCancelled else { return }
            health = next
            checked = Date()
        }

        ModaSegmentedPicker(tr("时间范围", "Range"), selection: $range, options: HistoryRange.allCases) { $0.title }
            .controlSize(.small)
            .task(id: range.reloadToken(savedMinute: clock.savedMinute, extra: device.id)) {
                guard range != .live else { return }
                let end = Date(timeIntervalSince1970: floor(now.timeIntervalSince1970 / 60) * 60)
                do {
                    let points = try await monitor.ssdPoints(device.id, range: range, end: end)
                    guard !Task.isCancelled else { return }
                    history = (range, end, points)
                    readFailed = false
                } catch {
                    if !Task.isCancelled { readFailed = true }
                }
            }
        ModaSettingsCard(paddingVertical: 12) {
            VStack(alignment: .leading, spacing: 9) {
                HStack {
                    Text(tr("整盘写入", "Drive writes")).font(ModaTypography.sectionTitle)
                    Spacer()
                    if let written = device.written {
                        let total = Format.disk(Double(written), precise: true)
                        Text(tr("驱动加载以来 \(total)", "\(total) since driver loaded"))
                    } else {
                        Text(tr("当前写入计数不可用", "Current write counter unavailable"))
                    }
                }
                if range == .live {
                    trend(monitor.ssd.recent.filter { $0.device == device.id }, end: now)
                } else if readFailed {
                    Text(tr("无法读取写入历史。", "Couldn’t read write history."))
                } else if let history, history.range == range {
                    trend(history.points, end: history.end)
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .font(ModaTypography.caption.monospacedDigit())
        }
        VStack(alignment: .leading, spacing: 5) {
            Text(tr("趋势来自 IOKit 块设备驱动，每分钟汇总，保留 30 天。SMART 主机写入按每单位 512,000 字节换算。两者都不能反映闪存内部实际写入量。",
                    "Trends use IOKit block driver counters, saved by minute for 30 days. SMART host writes use 512,000 bytes per unit. Actual NAND writes are unavailable."))
            if device.temporary {
                Text(tr("无法唯一识别设备，只显示本次运行中这次连接的历史。", "No unique drive ID. History is limited to this connection and app session."))
            }
        }
        .font(ModaTypography.caption).foregroundStyle(ModaTheme.quiet).fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private func details(_ health: SSDHealth) -> some View {
        switch health {
        case let .smart(warning, used, bytes):
            HStack(alignment: .top, spacing: 12) {
                metric(tr("关键警告", "Critical warning"), warning == 0 ? tr("无", "None") : String(format: "0x%02X", warning))
                    .foregroundStyle(warning == 0 ? ModaTheme.ink : ModaTheme.danger)
                metric(tr("寿命已用（厂商估算）", "Est. endurance used"), used == 255 ? "≥255%" : "\(used)%")
                metric(tr("累计主机写入", "Lifetime host writes"), bytes.map { Format.disk($0, precise: true) } ?? tr("未报告", "Unreported"))
            }
            if warning != 0 {
                let reasons = [tr("备用空间不足", "Low spare capacity"), tr("温度超限", "Temperature out of range"),
                               tr("可靠性下降", "Degraded reliability"), tr("介质只读", "Read-only media"),
                               tr("易失性存储备份故障", "Volatile memory backup failure")]
                let active = reasons.enumerated().compactMap { warning & (1 << $0.offset) != 0 ? $0.element : nil }
                if !active.isEmpty {
                    Text(active.joined(separator: " · ")).foregroundStyle(ModaTheme.danger)
                }
            }
        case .unsupported:
            Text(tr("此设备未提供 NVMe SMART 健康数据。", "This drive does not expose NVMe SMART health data."))
        case .denied:
            Text(tr("当前用户无权读取健康数据。", "Permission denied for health data."))
        case .unavailable:
            Text(tr("暂时无法读取健康数据。", "Health data is currently unavailable."))
        }
    }

    private func metric(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).foregroundStyle(ModaTheme.quiet)
            Text(value).font(.system(size: 17, weight: .semibold).monospacedDigit())
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func trend(_ points: [SSDPoint], end: Date) -> some View {
        if points.isEmpty {
            Text(tr("这段时间还没有可比较的连续读数。", "No consecutive readings for this period yet."))
                .foregroundStyle(ModaTheme.quiet)
        } else {
            SSDTrend(points: points, range: range, end: end)
        }
    }
}

struct SSDTrend: View {
    let points: [SSDPoint]
    let range: HistoryRange
    let end: Date
    @ViewState private var cursor: Date?

    private func span(_ point: SSDPoint) -> Double {
        range == .live ? point.seconds : Double(range.step * 60)
    }

    func point(at date: Date) -> SSDPoint? {
        points.last { date >= $0.date && date < $0.date + span($0) }
    }

    var body: some View {
        let hovered = cursor.flatMap(point)
        let seconds = points.reduce(0) { $0 + $1.seconds }
        let amount = Format.disk(points.reduce(0) { $0 + $1.written })
        let observed = seconds < 60 ? tr("\(Int(seconds)) 秒", "\(Int(seconds)) s") : Format.shortDuration(seconds)
        HStack {
            Text(tr("已观测 \(observed) · 写入 \(amount)", "Observed \(observed) · \(amount) written"))
            Spacer()
            if let hovered {
                Text("\(range.time(hovered.date)) · \(Format.disk(hovered.rate, rate: true))")
            } else if cursor != nil {
                Text(tr("缺测", "No data"))
            } else {
                let time = range.time(end)
                Text(range == .live ? tr("近 3 分钟", "Last 3 min") : tr("截至 \(time)", "Through \(time)"))
            }
        }
        .foregroundStyle(ModaTheme.quiet)
        Chart {
            ForEach(points) { point in
                let duration = span(point)
                if point.written == 0 {
                    PointMark(x: .value("", point.date + duration / 2), y: .value("", 0.0)).symbolSize(7)
                } else {
                    RectangleMark(xStart: .value("", point.date), xEnd: .value("", point.date + duration * 0.9),
                                  yStart: .value("", 0.0), yEnd: .value("", point.rate))
                }
            }
            .foregroundStyle(ModaTheme.accent)
            if let cursor {
                RuleMark(x: .value("", cursor)).foregroundStyle(ModaTheme.quiet.opacity(0.6))
            }
        }
        .chartYScale(domain: 0...max(1, (points.map(\.rate).max() ?? 0) * 1.1))
        .historyAxes(range, end: end, unit: { Format.disk($0, rate: true) }) { cursor = $0 }
        .frame(height: 108)
        .accessibilityLabel(tr("整盘平均写入速率", "Average drive write rate"))
    }
}
