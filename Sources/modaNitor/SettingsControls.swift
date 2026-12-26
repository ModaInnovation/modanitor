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
    @ObservedObject private var icons = AppIconCache.shared

    var body: some View {
        Group {
            // 已经删除的应用取不到图标，用通用符号代替。body 只读内存缓存。
            if id.hasSuffix(".app"), let image = icons.cachedImage(for: id) {
                Image(nsImage: image).resizable().frame(width: 18, height: 18)
            } else {
                Image(systemName: id.hasSuffix(".app") ? "app.dashed" : Usage.isSystemPath(id) ? "gearshape" : "terminal")
                    .font(.system(size: 12)).foregroundStyle(ModaTheme.quiet).frame(width: 18, height: 18)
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
