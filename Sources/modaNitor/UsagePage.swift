import AppKit
import ModaAppCore
import ModaDesign
import SwiftUI

private enum Column {
    static let metric: CGFloat = 102
    static let meterWidth: CGFloat = 28
    static let meterSpacing: CGFloat = 6
    static let count: CGFloat = 36
    static let action: CGFloat = 46
}

struct UsagePage: View {
    @ObservedObject var controller: AppController
    @ObservedObject var monitor: Monitor
    @AppStorage("usageSort") private var byCPU = false
    @ViewState private var ascending: Bool?
    @ViewState private var showAll = false
    private let shortList = 12

    var body: some View {
        if let snapshot = monitor.snapshot {
            let sort = UsageSort(byCPU: byCPU, ascending: ascending)
            let sorted = snapshot.apps.sorted(by: sort.precedes)
            // 从诊断结果点进来的应用即使排在后面也要露出来。
            let searching = !controller.query.trimmingCharacters(in: .whitespaces).isEmpty
            let visible = showAll || searching ? sorted : sorted.enumerated().filter { $0.offset < shortList || $0.element.id == controller.expandedApp }.map(\.element)
            let matches = visible.compactMap { app in
                Usage.search(controller.query, name: app.name, id: app.id, processes: app.processes, processName: \.name).map { (app: app, processes: $0) }
            }
            let running = monitor.runningApplications
            HStack {
                SearchField(text: $controller.query)
                Text(summary(snapshot)).font(ModaTypography.caption).foregroundStyle(ModaTheme.quiet).fixedSize()
            }
            ModaSettingsCard {
                if matches.isEmpty { NoMatches(query: $controller.query) } else { header(sort) }
                // 全部展开有几百行，只创建看得到的部分。
                LazyVStack(spacing: 0) {
                    ForEach(matches, id: \.app.id) { app, processes in
                        ModaSettingsDivider()
                        UsageRow(app: app, matches: processes.sorted(by: sort.precedes), byCPU: byCPU,
                                 share: sort.share(of: app, in: sorted),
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

    private func header(_ sort: UsageSort) -> some View {
        HStack(spacing: 8) {
            Text(tr("应用", "App")).frame(maxWidth: .infinity, alignment: .leading)
            metricHeader(tr("内存", "Memory"), cpu: false, sort: sort)
            metricHeader(tr("处理器", "CPU"), cpu: true, sort: sort)
            Text(tr("进程", "Procs")).frame(width: Column.count, alignment: .leading)
            Color.clear.frame(width: Column.action, height: 1)
        }
        .font(ModaTypography.caption)
        .foregroundStyle(ModaTheme.quiet)
        .frame(height: 32)
    }

    private func metricHeader(_ title: String, cpu: Bool, sort: UsageSort) -> some View {
        SortHeader(title: title, ascending: sort.byCPU == cpu ? sort.ascending : nil, width: Column.metric) {
            let next = sort.next(byCPU: cpu)
            byCPU = next.byCPU
            ascending = next.ascending
        }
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
                value(Format.memory(app.memory), meter: !byCPU)
                value(Format.cores(app.cores), meter: byCPU)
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
            let inset = Column.meterWidth + Column.meterSpacing
            Text(Format.memory(process.memory)).padding(.leading, byCPU ? 0 : inset).frame(width: Column.metric, alignment: .leading)
            Text(Format.cores(process.cores)).padding(.leading, byCPU ? inset : 0).frame(width: Column.metric, alignment: .leading)
            Text(verbatim: "\(process.count)").frame(width: Column.count, alignment: .leading)
            Color.clear.frame(width: Column.action, height: 1)
        }
        .font(ModaTypography.caption.monospacedDigit())
        .foregroundStyle(ModaTheme.quiet)
        .frame(height: 26)
        .accessibilityElement(children: .combine)
    }

    private func value(_ text: String, meter: Bool) -> some View {
        HStack(spacing: Column.meterSpacing) {
            if meter {
                Capsule().fill(ModaTheme.well)
                    .overlay(alignment: .leading) { Capsule().fill(ModaTheme.accent).frame(width: max(2, Column.meterWidth * min(share, 1))) }
                    .frame(width: Column.meterWidth, height: 5)
                    .accessibilityHidden(true)
            }
            Text(text).lineLimit(1).fixedSize()
        }
        .frame(width: Column.metric, alignment: .leading)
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
    let app: AppUsage
    let processes: [pid_t: ProcessReading]
    let ownerByPID: [pid_t: String]
    @ObservedObject var controller: AppController
    @ViewState private var chain: [String] = []
    @ViewState private var devChildren: [AttributedProcess] = []
    @ViewState private var refreshNonce = 0

    private var inspectionKey: UsageInspection.Key {
        UsageInspection.key(appID: app.id, refreshNonce: refreshNonce)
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
