import ModaAppCore
import ModaDesign
import SwiftUI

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
