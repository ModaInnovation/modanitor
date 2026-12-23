import AppKit
import ModaAppCore
import SwiftUI
import UserNotifications

/// 系统通知。默认全部关闭，用户打开开关时才申请权限。
@MainActor
final class Notifications: ObservableObject {
    enum Kind: String { case slow = "notifySlow", sleep = "notifySleep" }

    static let slowInterval: TimeInterval = 600

    @Published private(set) var denied = false
    @Published private var enabled: Set<String>
    private let defaults: UserDefaults
    private var lastSlow: Date?
    private var announced: Set<String> = []

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        enabled = Set([Kind.slow, .sleep].map(\.rawValue).filter { defaults.bool(forKey: $0) })
    }

    func binding(for kind: Kind) -> Binding<Bool> {
        Binding(get: { self.enabled.contains(kind.rawValue) }, set: { self.set(kind, $0) })
    }

    private func set(_ kind: Kind, _ on: Bool) {
        store(kind, on)
        guard on else { return }
        Task {
            let granted = (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) ?? false
            denied = !granted
            if !granted { store(kind, false) }
        }
    }

    private func store(_ kind: Kind, _ on: Bool) {
        if on { enabled.insert(kind.rawValue) } else { enabled.remove(kind.rawValue) }
        defaults.set(on, forKey: kind.rawValue)
    }

    func update(with report: Report, now: Date = Date()) {
        for message in pending(report, now: now) {
            let content = UNMutableNotificationContent()
            content.title = message.title
            content.body = message.detail
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: message.id, content: content, trigger: nil))
        }
    }

    /// 同一次卡顿 10 分钟内只提醒一次；同一个应用阻止休眠只提醒一次，解除后再犯才重新提醒。
    func pending(_ report: Report, now: Date) -> [(id: String, title: String, detail: String)] {
        var messages: [(id: String, title: String, detail: String)] = []
        if enabled.contains(Kind.slow.rawValue), report.slow != nil,
           lastSlow.map({ now.timeIntervalSince($0) >= Self.slowInterval }) ?? true {
            lastSlow = now
            messages.append(("slow", report.title, report.detail))
        }
        let blocking = report.findings.filter { $0.target == .sleep }
        announced.formIntersection(blocking.map(\.id))
        if enabled.contains(Kind.sleep.rawValue) {
            for finding in blocking where announced.insert(finding.id).inserted {
                messages.append((finding.id, finding.title, finding.detail))
            }
        }
        return messages
    }

    func openSystemSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")!)
    }
}
