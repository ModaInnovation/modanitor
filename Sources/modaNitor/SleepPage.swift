import ModaAppCore
import ModaDesign
import SwiftUI

struct SleepPage: View {
    @ObservedObject var controller: AppController
    @ObservedObject var monitor: Monitor

    private var rows: [(app: AppUsage, since: Date)] {
        guard let snapshot = monitor.snapshot else { return [] }
        var earliest: [String: Date] = [:]
        for blocker in snapshot.blockers {
            guard let owner = snapshot.ownerByPID[blocker.pid] else { continue }
            earliest[owner] = min(earliest[owner] ?? .distantFuture, blocker.since)
        }
        return snapshot.apps.compactMap { app in earliest[app.id].map { (app, $0) } }.sorted { $0.since < $1.since }
    }

    var body: some View {
        ModaSettingsCard {
            if rows.isEmpty {
                ModaSettingRow(tr("没有应用阻止休眠", "No app is preventing sleep"), "checkmark.circle") { EmptyView() }
            }
            ForEach(Array(rows.enumerated()), id: \.element.app.id) { index, row in
                if index > 0 { ModaSettingsDivider() }
                ModaSettingRow(row.app.name, detail: tr("已阻止 \(Format.duration(Date().timeIntervalSince(row.since)))", "Awake for \(Format.duration(Date().timeIntervalSince(row.since)))")) {
                    if row.app.isSystem {
                        Text(tr("系统", "System")).font(ModaTypography.caption).foregroundStyle(ModaTheme.quiet)
                    } else if Quitter.target(for: row.app, running: monitor.runningApplications) != nil {
                        Button(tr("退出", "Quit")) { controller.quit(row.app) }.buttonStyle(ActionStyle(size: .small))
                    }
                }
            }
        }
        ModaSettingsSection(tr("提醒", "Alerts")) {
            ModaSettingRow(tr("有应用阻止休眠超过 1 小时，就通知我", "Notify me when an app prevents sleep for over an hour"),
                           detail: tr("点过「这是我要的」的不会通知。", "Skips anything you marked as intended.")) {
                Toggle("", isOn: controller.notifications.binding(for: .sleep)).labelsHidden()
                    .accessibilityLabel(tr("阻止休眠通知", "Sleep alerts"))
            }
        }
        .onAppear { Task { await controller.notifications.refreshAuthorizationStatus() } }
        NotificationHint(notifications: controller.notifications)
    }
}
