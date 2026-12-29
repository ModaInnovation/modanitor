import AppKit
import ModaAppCore
import ModaDesign
import SwiftUI

struct MetricPicker: View {
    @Binding var byCPU: Bool

    var body: some View {
        ModaSegmentedPicker(tr("指标", "Metric"), selection: $byCPU, options: [false, true]) { $0 ? tr("处理器", "CPU") : tr("内存", "Memory") }
    }
}

struct SortHeader: View {
    let title: String
    let ascending: Bool?
    let width: CGFloat?
    var alignment = Alignment.leading
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(title).fontWeight(ascending == nil ? .regular : .semibold)
                Image(systemName: ascending.map { $0 ? "chevron.up" : "chevron.down" } ?? "chevron.up.chevron.down")
                    .font(.system(size: 8, weight: .semibold)).opacity(ascending == nil ? 0.55 : 1).accessibilityHidden(true)
            }
            .font(ModaTypography.caption)
            .foregroundStyle(ascending == nil ? ModaTheme.quiet : ModaTheme.accentText)
            .lineLimit(1)
            .frame(maxWidth: width ?? .infinity, alignment: alignment)
            .frame(height: 32)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(tr("按\(title)排序", "Sort by \(title)"))
        .accessibilityValue(ascending.map { $0 ? tr("正序", "Ascending") : tr("倒序", "Descending") } ?? "")
    }
}

struct SearchField: View {
    @Binding var text: String
    var prompt = tr("搜索应用或进程", "Search apps or processes")
    @FocusState private var focused: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: ModaRadius.control, style: .continuous)
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").font(.system(size: 11.5, weight: .medium)).foregroundStyle(ModaTheme.textTertiary).accessibilityHidden(true)
            TextField(prompt, text: $text)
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
    var size: CGFloat = 18
    @ObservedObject private var icons = AppIconCache.shared

    var body: some View {
        Group {
            // 已经删除的应用取不到图标，用通用符号代替。body 只读内存缓存。
            if id.hasSuffix(".app"), let image = icons.cachedImage(for: id) {
                Image(nsImage: image).resizable().frame(width: size, height: size)
            } else {
                Image(systemName: id.hasSuffix(".app") ? "app.dashed" : Usage.isSystemPath(id) ? "gearshape" : "terminal")
                    .font(.system(size: size * 2 / 3)).foregroundStyle(ModaTheme.quiet).frame(width: size, height: size)
            }
        }
        .task(id: id) {
            guard id.hasSuffix(".app"), !icons.contains(id) else { return }
            await Task.detached(priority: .utility) { AppIconCache.shared.prewarm([id]) }.value
        }
    }
}

enum UsageInspection {
    struct Key: Equatable {
        let appID: String
        let refreshNonce: Int
    }

    static func key(appID: String, refreshNonce: Int) -> Key {
        Key(appID: appID, refreshNonce: refreshNonce)
    }
}

struct NotificationHint: View {
    @ObservedObject var notifications: Notifications

    var body: some View {
        if notifications.denied {
            ModaInlineBanner(tone: .warning, message: tr("系统没有允许 modaNitor 发送通知。", "modaNitor isn’t allowed to send notifications."),
                             actionTitle: tr("打开系统设置", "Open System Settings"), onAction: notifications.openSystemSettings)
        }
    }
}

struct WriteAlertControls: View {
    @ObservedObject var notifications: Notifications
    @ViewState var expanded: Bool

    private var rule: WriteRule { notifications.writeRule }
    private var title: String { tr("持续写入预警", "Sustained write alerts") }
    private var rate: Binding<Double> {
        Binding(get: { rule.megabytes }, set: { value in
            let limits = WriteRule.rates
            notifications.writeRule = WriteRule(megabytes: min(limits.upperBound, max(limits.lowerBound, value)),
                                                minutes: rule.minutes)
        })
    }
    private var duration: Binding<Int> {
        Binding(get: { rule.minutes }, set: { value in
            let limits = WriteRule.durations
            notifications.writeRule = WriteRule(megabytes: rule.megabytes,
                                                minutes: min(limits.upperBound, max(limits.lowerBound, value)))
        })
    }

    var body: some View {
        let speed = rule.megabytes.formatted(.number.grouping(.never))
        let summary = tr("≥ \(speed) MB/s · \(rule.minutes) 分钟", "≥ \(speed) MB/s · \(rule.minutes) min")
        HStack(spacing: 8) {
            Button { expanded.toggle() } label: {
                HStack(spacing: 6) {
                    DisclosureChevron(expanded: expanded)
                    Text(title).font(ModaTypography.rowTitle)
                    Spacer(minLength: 0)
                    Text(summary).font(ModaTypography.caption.monospacedDigit()).foregroundStyle(ModaTheme.quiet)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(tr("调整阈值、时长和忽略列表", "Edit rate, duration and muted apps"))
            Toggle(title, isOn: notifications.binding(for: .writes)).labelsHidden().toggleStyle(.modaSwitch)
        }
        .frame(minHeight: ModaSettingsLayout.rowMinHeight)
        if expanded {
            ModaSettingsDivider()
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Text(tr("平均写入", "Average"))
                    TextField(tr("每秒写入量", "Write rate"), value: rate, format: .number.grouping(.never))
                        .frame(width: 55)
                    Text("MB/s")
                    Stepper(tr("调整速率", "Adjust rate"), value: rate, in: WriteRule.rates, step: 0.1).labelsHidden()
                    Spacer(minLength: 0)
                    Text(tr("持续", "For"))
                    TextField(tr("持续时长", "Duration"), value: duration, format: .number).frame(width: 36)
                    Text(tr("分钟", "min"))
                    Stepper(tr("调整时长", "Adjust duration"), value: duration, in: WriteRule.durations).labelsHidden()
                }
                .monospacedDigit().controlSize(.small)
                Text(tr("按应用合计进程逻辑写入，和 SSD 物理写入量有别。短时峰值会过滤。展开磁盘活动中的应用可忽略预警。",
                        "Counts logical writes across an app’s processes. Physical SSD writes may differ. Brief spikes are filtered. Expand an app in Disk activity to mute it."))
                    .foregroundStyle(ModaTheme.quiet).fixedSize(horizontal: false, vertical: true)
            }
            .font(ModaTypography.caption).padding(.vertical, 9)
            ForEach(notifications.ignoredWrites.sorted(by: { ($0.value, $0.key) < ($1.value, $1.key) }), id: \.key) { id, name in
                ModaSettingsDivider()
                ModaSettingRow(tr("已忽略 \(name)", "Muted: \(name)")) {
                    Button(tr("恢复提醒", "Restore alerts")) {
                        notifications.setIgnored(WriteTarget(id: id, name: name), false)
                    }
                    .buttonStyle(ActionStyle(size: .small))
                }
            }
        }
    }
}
