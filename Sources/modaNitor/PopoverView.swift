import ModaAppCore
import ModaDesign
import SwiftUI

typealias ViewState<Value> = SwiftUI.State<Value>

enum PopoverTelemetry {
    static func topApps(from snapshot: Snapshot, limit: Int = 3) -> [AppUsage] {
        let cores = max(Double(snapshot.coreCount), 1), total = max(Double(snapshot.totalMemory), 1)
        return Array(snapshot.apps.sorted { a, b in
            let sa = (a.cores / cores) * 2.0 + Double(a.memory) / total
            let sb = (b.cores / cores) * 2.0 + Double(b.memory) / total
            return sa != sb ? sa > sb : (a.memory, a.cores, b.id) > (b.memory, b.cores, a.id)
        }.prefix(limit))
    }

    static func cpuPercent(_ snapshot: Snapshot) -> Int { min(max(Int((snapshot.busy * 100).rounded()), 0), 100) }
    static func pressureLabel(_ p: MemoryPressure) -> String { p == .critical ? tr("严重", "Critical") : p == .warning ? tr("紧张", "Tight") : tr("正常", "Normal") }
    static func thermalLabel(_ t: ThermalLevel) -> String {
        switch t {
        case .nominal: tr("正常", "Nominal"); case .fair: tr("微温", "Fair")
        case .serious: tr("偏热", "Serious"); case .critical: tr("过热", "Critical")
        }
    }

    static func thermalDetail(_ t: ThermalLevel) -> String {
        switch t {
        case .nominal: tr("散热良好", "Cool")
        case .fair: tr("未降速", "No throttling")
        case .serious, .critical: tr("正在降速", "Throttling")
        }
    }

    static func memorySummary(_ snapshot: Snapshot) -> (value: String, detail: String, ratio: Double) {
        let value = snapshot.memoryUsed > 0 ? Format.memory(snapshot.memoryUsed) : pressureLabel(snapshot.pressure)
        let ratio = snapshot.memoryUsed > 0 ? min(Double(snapshot.memoryUsed) / max(Double(snapshot.totalMemory), 1), 1)
            : (snapshot.pressure == .critical ? 0.95 : snapshot.pressure == .warning ? 0.78 : 0.25)
        let detail = snapshot.swapUsed > 0 ? tr("交换 \(Format.memory(snapshot.swapUsed))", "Swap \(Format.memory(snapshot.swapUsed))")
            : tr("无交换 · \(pressureLabel(snapshot.pressure))", "No swap · \(pressureLabel(snapshot.pressure))")
        return (value, detail, ratio)
    }

    static func powerSummary(_ power: PowerState) -> (value: String, detail: String, symbol: String) {
        let watts = power.loadWatts.map { tr("\(Int($0.rounded())) 瓦", "\(Int($0.rounded())) W") }
        guard power.hasBattery else { return (watts ?? tr("电源", "AC"), tr("桌面电源", "Wall power"), "powerplug.fill") }
        let state = !power.pluggedIn ? tr("电池", "Battery") : power.charging ? tr("充电中", "Charging")
            : (power.batteryMilliamps ?? 0) < -300 ? tr("掉电中", "Draining") : tr("已插电", "Plugged")
        return (power.percent.map { "\($0)%" } ?? "—", watts.map { "\(state) · \($0)" } ?? state, power.pluggedIn ? "bolt.fill" : "battery.75percent")
    }
}

struct PopoverView: View {
    @ObservedObject var monitor: Monitor
    let actions: AppActions
    var maxHeight: CGFloat?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let report = monitor.report, let snapshot = monitor.snapshot {
                let statusColor: Color = report.slow != nil ? ModaTheme.danger : report.findings.isEmpty ? ModaTheme.success : ModaTheme.warning
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 7) {
                        Circle().fill(statusColor).frame(width: 7, height: 7).accessibilityHidden(true)
                        Text(report.title).font(.system(size: 15.5, weight: .semibold)).accessibilityAddTraits(.isHeader)
                    }
                    Text(report.detail).font(ModaTypography.caption).foregroundStyle(ModaTheme.quiet)
                }
                .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 16).padding(.vertical, 13)
                ModaSettingsDivider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(report.findings) { finding in
                            FindingRow(finding: finding, monitor: monitor, running: monitor.runningApplications, actions: actions)
                            ModaSettingsDivider()
                        }
                        LiveMetricsSection(snapshot: snapshot)
                        let top = PopoverTelemetry.topApps(from: snapshot)
                        if !top.isEmpty {
                            ModaSettingsDivider()
                            TopAppsSection(apps: top, actions: actions)
                        }
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                .scrollIndicatorsFlash(onAppear: true)
            } else {
                Text(tr("正在检查…", "Checking…")).foregroundStyle(ModaTheme.quiet).padding(16)
            }
            ModaSettingsDivider()
            HStack {
                IconAction(title: tr("设置", "Settings"), symbol: "gearshape") { actions.open(.general) }
                IconAction(title: tr("退出 modaNitor", "Quit modaNitor"), symbol: "power") { NSApp.terminate(nil) }
                Spacer()
                Button(tr("查看占用", "See usage")) { actions.open(.usage) }.buttonStyle(ActionStyle(size: .small))
            }
            .padding(.leading, 10).padding(.trailing, 14).padding(.vertical, 8)
        }
        .frame(width: 340, alignment: .leading)
        .frame(maxHeight: maxHeight, alignment: .top)
        .foregroundStyle(ModaTheme.ink)
        // 系统的半透明底会透出后面的颜色，浅色模式下可能变成深灰，文字看不清。
        .background(ModaTheme.canvas)
    }
}

private struct LiveMetricsSection: View {
    let snapshot: Snapshot

    var body: some View {
        let cpu = PopoverTelemetry.cpuPercent(snapshot), mem = PopoverTelemetry.memorySummary(snapshot), power = PopoverTelemetry.powerSummary(snapshot.power)
        let draining = snapshot.power.hasBattery && snapshot.power.pluggedIn && !snapshot.power.charging && (snapshot.power.batteryMilliamps ?? 0) < -300
        let memTint: Color = snapshot.pressure == .critical ? ModaTheme.danger : snapshot.pressure == .warning ? ModaTheme.warning : ModaTheme.accent
        let thermalTint: Color = snapshot.thermal == .critical ? ModaTheme.danger : snapshot.thermal == .serious ? ModaTheme.warning : snapshot.thermal == .fair ? ModaTheme.accentText : ModaTheme.quiet
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                MetricTile(title: tr("处理器", "CPU"), symbol: "cpu", symbolColor: ModaTheme.accentText, value: "\(cpu)%", detail: tr("\(snapshot.coreCount) 核", "\(snapshot.coreCount) cores"), progress: Double(cpu) / 100, barColor: cpu >= 90 ? ModaTheme.danger : ModaTheme.accent)
                MetricTile(title: tr("内存", "Memory"), symbol: "memorychip", symbolColor: snapshot.pressure == .normal ? ModaTheme.accentText : memTint, value: mem.value, detail: mem.detail, progress: mem.ratio, barColor: memTint)
            }
            HStack(spacing: 8) {
                MetricTile(title: tr("供电", "Power"), symbol: power.symbol, symbolColor: draining ? ModaTheme.warning : ModaTheme.accentText, value: power.value, detail: power.detail)
                MetricTile(title: tr("温度", "Thermal"), symbol: "thermometer.medium", symbolColor: thermalTint, value: PopoverTelemetry.thermalLabel(snapshot.thermal), detail: PopoverTelemetry.thermalDetail(snapshot.thermal))
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
    }
}

private struct MetricTile: View {
    let title: String; let symbol: String; let symbolColor: Color; let value: String; let detail: String
    var progress: Double? = nil; var barColor: Color = ModaTheme.accent

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: ModaRadius.row, style: .continuous)
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Image(systemName: symbol).font(.system(size: 10, weight: .semibold)).foregroundStyle(symbolColor).accessibilityHidden(true)
                Text(title).font(.system(size: 11, weight: .medium)).foregroundStyle(ModaTheme.quiet)
                Spacer(minLength: 0)
            }
            Text(verbatim: value).font(.system(size: 15, weight: .semibold).monospacedDigit()).lineLimit(1)
            if let progress {
                Capsule().fill(ModaTheme.separator).overlay(alignment: .leading) {
                    GeometryReader { proxy in Capsule().fill(barColor).frame(width: max(3, proxy.size.width * min(max(progress, 0), 1))) }
                }.frame(height: 3.5).accessibilityHidden(true)
            }
            Text(detail).font(.system(size: 10.5)).foregroundStyle(ModaTheme.textTertiary).lineLimit(1).truncationMode(.tail)
        }
        .padding(.horizontal, 10).padding(.vertical, 8).frame(maxWidth: .infinity, alignment: .leading)
        .background(ModaTheme.well, in: shape).overlay(shape.strokeBorder(ModaTheme.separator, lineWidth: 0.5))
        .accessibilityElement(children: .combine)
    }
}

private struct TopAppsSection: View {
    let apps: [AppUsage]
    let actions: AppActions

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(tr("活跃应用", "Top Active Apps")).font(.system(size: 11, weight: .medium)).foregroundStyle(ModaTheme.quiet).padding(.horizontal, 4)
            ForEach(apps) { app in
                Button { actions.open(.app(app.id)) } label: {
                    HStack(spacing: 7) {
                        AppIcon(id: app.id)
                        Text(verbatim: app.name).font(ModaTypography.caption.weight(.medium)).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 4)
                        Text(Format.cores(app.cores)).font(.system(size: 11).monospacedDigit()).foregroundStyle(app.cores >= 0.5 ? ModaTheme.accentText : ModaTheme.quiet).fixedSize()
                        Text(Format.memory(app.memory)).font(.system(size: 11, weight: .medium).monospacedDigit()).foregroundStyle(ModaTheme.ink).frame(minWidth: 50, alignment: .trailing).fixedSize()
                    }
                    .padding(.horizontal, 6).padding(.vertical, 4).contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain).accessibilityLabel(app.name).accessibilityValue("\(Format.cores(app.cores)), \(Format.memory(app.memory))")
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
    }
}

private struct FindingRow: View {
    let finding: Finding
    @ObservedObject var monitor: Monitor
    let running: [NSRunningApplication]
    let actions: AppActions

    private var color: Color {
        switch finding.level {
        case .bad: ModaTheme.danger
        case .warning: ModaTheme.warning
        case .info: ModaTheme.textTertiary
        }
    }

    private var quitApp: AppUsage? {
        guard let id = finding.quitID, let app = monitor.snapshot?.apps.first(where: { $0.id == id }),
              Quitter.target(for: app, running: running) != nil else { return nil }
        return app
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Circle().fill(color).frame(width: 7, height: 7).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(finding.title).font(.system(size: 13, weight: .semibold))
                Text(finding.detail).font(ModaTypography.body).foregroundStyle(ModaTheme.quiet)
                HStack(spacing: 6) {
                    if let app = quitApp {
                        Button(tr("退出", "Quit")) { actions.quit(app) }
                            .buttonStyle(ActionStyle(prominent: true, size: .small))
                            .accessibilityLabel(tr(Format.chinese("退出 \(app.name)"), "Quit \(app.name)"))
                    }
                    Button(tr("查看详情", "Details")) { actions.open(finding.target) }
                        .buttonStyle(ActionStyle(size: .small))
                    if finding.level != .bad {
                        Button(tr("不再提醒", "Mute alert")) { monitor.dismiss(finding.id) }
                            .buttonStyle(ActionStyle(size: .small))
                            .help(tr("只关闭这项提醒，可在「通用」中恢复。", "Mute just this alert. You can restore it in General."))
                    }
                }
                .padding(.top, 7)
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .accessibilityElement(children: .contain)
    }
}
