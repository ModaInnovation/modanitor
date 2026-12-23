import ModaAppCore
import ModaDesign
import SwiftUI

typealias ViewState<Value> = SwiftUI.State<Value>

struct PopoverView: View {
    @ObservedObject var monitor: Monitor
    let actions: AppActions

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let report = monitor.report {
                VStack(alignment: .leading, spacing: 3) {
                    Text(report.title)
                        .font(.system(size: 16, weight: .semibold))
                        .accessibilityAddTraits(.isHeader)
                    Text(report.detail)
                        .font(ModaTypography.body)
                        .foregroundStyle(ModaTheme.quiet)
                }
                .fixedSize(horizontal: false, vertical: true)
                .padding(16)
                ForEach(report.findings) { finding in
                    ModaSettingsDivider()
                    FindingRow(finding: finding, monitor: monitor, actions: actions)
                }
            } else {
                Text(tr("正在检查…", "Checking…"))
                    .foregroundStyle(ModaTheme.quiet)
                    .padding(16)
            }
            ModaSettingsDivider()
            HStack {
                IconAction(title: tr("设置", "Settings"), symbol: "gearshape") { actions.open(.general) }
                IconAction(title: tr("退出 modaNitor", "Quit modaNitor"), symbol: "power") { NSApp.terminate(nil) }
                Spacer()
                Button(tr("查看占用", "See usage")) { actions.open(.usage) }
                    .buttonStyle(ActionStyle(size: .small))
            }
            .padding(.leading, 10)
            .padding(.trailing, 14)
            .padding(.vertical, 8)
        }
        .frame(width: 340, alignment: .leading)
        .foregroundStyle(ModaTheme.ink)
    }
}

private struct FindingRow: View {
    let finding: Finding
    @ObservedObject var monitor: Monitor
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
              Quitter.target(for: app) != nil else { return nil }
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
                        Button(tr("这是我要的", "This is intended")) { monitor.dismiss(finding.id) }
                            .buttonStyle(ActionStyle(size: .small))
                            .help(tr("以后不再提醒这一项，可在「通用」里恢复。", "Stops reminding you about this. You can restore it in General."))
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
