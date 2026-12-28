import ModaAppCore
import ModaDesign
import SwiftUI

struct TraceSheet: View {
    let target: TraceTarget
    @ObservedObject var trace: FileTrace
    @ObservedObject var monitor: Monitor
    @ViewState private var column = TraceColumn.writes
    @ViewState private var ascending = false

    private var status: TraceStatus { trace.report.status }

    var body: some View {
        let members = target.members(in: monitor.snapshot)
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                AppIcon(id: target.app)
                Text(verbatim: target.name).font(ModaTypography.sectionTitle)
                Text(verbatim: target.process?.label ?? tr("应用内进程", "App processes"))
                    .foregroundStyle(ModaTheme.quiet)
                Spacer(minLength: 0)
                Text(statusText).monospacedDigit().fixedSize()
                if status.active {
                    Button(status == .authorizing ? tr("取消", "Cancel") : tr("立即停止", "Stop Now")) { trace.stop() }
                        .buttonStyle(ActionStyle(destructive: true, size: .small))
                } else {
                    Button(status == .ready ? tr("授权并追踪", "Authorize & Trace") : tr("重新追踪", "Trace Again")) {
                        trace.start(in: monitor.snapshot)
                    }
                    .buttonStyle(ActionStyle(prominent: true, size: .small)).disabled(members.isEmpty)
                }
                Button(tr("关闭", "Close")) { trace.target = nil }
                    .buttonStyle(ActionStyle(size: .small)).keyboardShortcut(.cancelAction)
            }
            .lineLimit(1).truncationMode(.middle)
            if trace.report.rows.isEmpty {
                ModaSettingsCard {
                    ModaEmptyState(symbol: "doc.text.magnifyingglass", title: emptyTitle,
                                   message: tr("macOS 需要管理员授权才能用 fs_usage 观测所选进程的文件系统调用。只在本次窗口内展示路径和计数，不读取文件内容。",
                                               "macOS requires administrator approval for fs_usage to observe file calls for the selected processes. Paths and counts stay in this window. File contents are never read."))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                table
            }
            VStack(alignment: .leading, spacing: 4) {
                let count = trace.report.unattributed
                if count > 0 {
                    Text(tr("另有 \(count) 次读写无法确认进程或路径，已略过。", "\(count) other calls omitted because the process or path could not be verified."))
                        .foregroundStyle(ModaTheme.warning)
                }
                Text(tr("只追踪开始时当前用户的进程，任一退出即停止。按路径和进程汇总成功的读写调用，含缓存和重复覆盖。内存映射和短时活动可能漏计。— 表示字节数未知。",
                        "Only your processes present at the start are traced. If any exits, tracing stops. Counts include successful cached I/O and overwrites per path and process. Memory maps and brief activity may be missed. — indicates unknown bytes."))
                    .foregroundStyle(ModaTheme.quiet)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .font(ModaTypography.caption).padding(18).frame(width: 944, height: 464)
        .background(ModaTheme.canvas)
    }

    private var statusText: String {
        switch status {
        case .ready: tr("限时 30 秒", "30-second trace")
        case .authorizing: tr("等待管理员授权…", "Waiting for approval…")
        case .running(let seconds): tr("剩余 \(seconds) 秒", "\(seconds) s remaining")
        case .completed: tr("追踪完成", "Trace complete")
        case .stopped: tr("已停止", "Stopped")
        case .exited: tr("进程已退出或发生变化", "Process exited or changed")
        case .denied: tr("授权已取消、被拒绝或超时", "Approval canceled, denied or timed out")
        case .failed: tr("系统追踪不可用或中断，请重试", "Trace unavailable or interrupted. Try again.")
        case .limited: tr("已达采集上限，结果不完整", "Trace limit reached. Partial results.")
        case .tooMany: tr("超过 128 个进程，请选择单个 PID", "Over 128 processes. Select one PID.")
        }
    }

    private var emptyTitle: String {
        switch status {
        case .ready, .authorizing: tr("追踪文件读写", "Trace file activity")
        case .running: tr("等待可归因的读写…", "Waiting for identifiable file activity…")
        default: tr("未观测到可归因的读写", "No identifiable file activity observed")
        }
    }

    private var table: some View {
        let rows = trace.report.rows.values.sorted { column.before($0, $1, ascending: ascending) }
        let font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        let width = rows.reduce(CGFloat(231)) { current, row in
            max(current, ceil((row.id.path as NSString).size(withAttributes: [.font: font]).width) + 8)
        }
        return ModaSettingsCard(paddingHorizontal: 0) {
            ScrollView([.horizontal, .vertical]) {
                LazyVStack(spacing: 0, pinnedViews: .sectionHeaders) {
                    Section {
                        ForEach(rows) { row in
                            ModaSettingsDivider()
                            cells(row, pathWidth: width)
                        }
                    } header: {
                        cells(nil, pathWidth: width).foregroundStyle(ModaTheme.quiet).background(ModaTheme.card)
                    }
                }
                .padding(.horizontal, 10)
            }
            .clipShape(RoundedRectangle(cornerRadius: ModaRadius.card, style: .continuous))
        }
    }

    private func cells(_ row: TraceRow?, pathWidth: CGFloat) -> some View {
        HStack(spacing: 8) {
            Text(verbatim: row?.id.path ?? tr("路径", "Path")).textSelection(.enabled)
                .frame(width: pathWidth, alignment: .leading).help(row?.id.path ?? "")
            ForEach(TraceColumn.allCases, id: \.self) { key in
                Group {
                    if let row {
                        let amount = key.value(row)
                        let value = amount.map { key == .reads || key == .writes ? String($0) : Format.disk(Double($0)) }
                        Text(verbatim: value ?? "—").fontWeight(key == column ? .semibold : .regular)
                            .help(amount.map { String($0) } ?? tr("未知", "Unknown"))
                    } else {
                        header(key)
                    }
                }
                .frame(width: key == .reads || key == .writes ? 61 : 74, alignment: .trailing)
            }
            Text(verbatim: row?.last ?? tr("最近活动", "Last active")).frame(width: 73, alignment: .trailing)
            Text(verbatim: row == nil ? tr("应用", "App") : target.name)
                .frame(width: 84, alignment: .leading).padding(.leading, 6).help(target.name)
            Text(verbatim: row?.id.process ?? tr("进程", "Process"))
                .frame(width: 103, alignment: .leading).help(row?.id.process ?? "")
            Text(verbatim: row.map { String($0.id.pid) } ?? "PID").frame(width: 48, alignment: .trailing)
        }
        .monospacedDigit().lineLimit(1).truncationMode(.middle).frame(height: 28)
    }

    private func header(_ key: TraceColumn) -> some View {
        let title = switch key {
        case .reads: tr("读取次数", "Reads")
        case .writes: tr("写入次数", "Writes")
        case .readBytes: tr("读取量", "Read")
        case .writeBytes: tr("写入量", "Written")
        }
        return Button {
            ascending = column == key && !ascending
            column = key
        } label: {
            HStack(spacing: 2) {
                Text(title)
                if key == column {
                    Image(systemName: ascending ? "chevron.up" : "chevron.down").font(.system(size: 8, weight: .bold))
                }
            }
            .foregroundStyle(key == column ? ModaTheme.accentText : ModaTheme.quiet)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(tr("按\(title)排序", "Sort by \(title)"))
        .accessibilityValue(column == key ? (ascending ? tr("正序", "Ascending") : tr("倒序", "Descending")) : "")
    }
}
