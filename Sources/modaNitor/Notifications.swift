import AppKit
import ModaAppCore
import ModaDiagnostics
import SwiftUI
import UserNotifications

@MainActor
protocol NotificationCenterClient: AnyObject {
    var delegate: UNUserNotificationCenterDelegate? { get set }
    func authorizationStatus() async -> UNAuthorizationStatus
    func requestAuthorization(options: UNAuthorizationOptions) async throws -> Bool
    func add(_ request: UNNotificationRequest) async throws
}

@MainActor
final class SystemNotificationClient: NotificationCenterClient {
    private var center: UNUserNotificationCenter? {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return nil }
        return UNUserNotificationCenter.current()
    }

    var delegate: UNUserNotificationCenterDelegate? {
        get { center?.delegate }
        set { center?.delegate = newValue }
    }

    func authorizationStatus() async -> UNAuthorizationStatus {
        guard let center else { return .notDetermined }
        return await withCheckedContinuation { continuation in
            center.getNotificationSettings { settings in
                continuation.resume(returning: settings.authorizationStatus)
            }
        }
    }

    func requestAuthorization(options: UNAuthorizationOptions) async throws -> Bool {
        guard let center else { return false }
        return try await center.requestAuthorization(options: options)
    }

    func add(_ request: UNNotificationRequest) async throws {
        guard let center else { return }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            center.add(request) { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }
}

/// 系统通知。默认全部关闭，用户打开开关时才申请权限。
@MainActor
final class Notifications: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
    enum Kind: String { case slow = "notifySlow", sleep = "notifySleep" }

    static let slowInterval: TimeInterval = 600
    nonisolated static let presentationOptions: UNNotificationPresentationOptions = [.banner, .sound]
    static let testIdentifier = "test"

    @Published private(set) var denied = false
    @Published private var enabled: Set<String>
    var onOpenPage: ((Page) -> Void)?

    private let defaults: UserDefaults
    private let client: NotificationCenterClient
    private let diagnostics: DiagnosticCenter
    private let notificationCenter: NotificationCenter
    private let activateApp: @MainActor () -> Void
    private nonisolated(unsafe) var activeObserver: NSObjectProtocol?
    private var toggleGeneration: [Kind: Int] = [:]
    private var lastSlow: Date?
    private var announced: Set<String> = []

    init(
        defaults: UserDefaults = .standard,
        client: NotificationCenterClient? = nil,
        diagnostics: DiagnosticCenter = .shared,
        notificationCenter: NotificationCenter = .default,
        activateApp: @escaping @MainActor () -> Void = { NSApp?.activate(ignoringOtherApps: true) }
    ) {
        self.defaults = defaults
        self.client = client ?? SystemNotificationClient()
        self.diagnostics = diagnostics
        self.notificationCenter = notificationCenter
        self.activateApp = activateApp
        enabled = Set([Kind.slow, .sleep].map(\.rawValue).filter { defaults.bool(forKey: $0) })
        super.init()
    }

    deinit {
        if let activeObserver {
            notificationCenter.removeObserver(activeObserver)
        }
    }

    func start() {
        client.delegate = self
        if activeObserver == nil {
            activeObserver = notificationCenter.addObserver(
                forName: NSApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    await self?.refreshAuthorizationStatus()
                }
            }
        }
        Task { @MainActor [weak self] in
            await self?.refreshAuthorizationStatus()
        }
    }

    func refreshAuthorizationStatus() async {
        let status = await client.authorizationStatus()
        denied = (status == .denied)
    }

    func binding(for kind: Kind) -> Binding<Bool> {
        Binding(get: { self.enabled.contains(kind.rawValue) }, set: { self.set(kind, $0) })
    }

    private func set(_ kind: Kind, _ on: Bool) {
        toggleGeneration[kind, default: 0] += 1
        guard on else {
            store(kind, false)
            return
        }
        let generation = toggleGeneration[kind]!
        Task { @MainActor in
            await self.finishEnabling(kind, generation: generation)
        }
    }

    func setEnabled(_ kind: Kind, _ on: Bool) async {
        toggleGeneration[kind, default: 0] += 1
        guard on else {
            store(kind, false)
            return
        }
        await finishEnabling(kind, generation: toggleGeneration[kind]!)
    }

    private func finishEnabling(_ kind: Kind, generation: Int) async {
        do {
            let granted = try await client.requestAuthorization(options: [.alert, .sound])
            guard toggleGeneration[kind] == generation else { return }
            denied = !granted
            store(kind, granted)
        } catch {
            diagnostics.recordError(error, category: "notifications", event: "authorization_failed")
            guard toggleGeneration[kind] == generation else { return }
            await refreshAuthorizationStatus()
            guard toggleGeneration[kind] == generation else { return }
            store(kind, false)
        }
    }

    private func store(_ kind: Kind, _ on: Bool) {
        if on { enabled.insert(kind.rawValue) } else { enabled.remove(kind.rawValue) }
        defaults.set(on, forKey: kind.rawValue)
    }

    func update(with report: Report, now: Date = Date()) {
        guard !denied else { return }
        for message in pending(report, now: now) {
            deliver(id: message.id, title: message.title, body: message.detail)
        }
    }

    @discardableResult
    func deliver(id: String, title: String, body: String) -> Task<Bool, Never> {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(identifier: id, content: content, trigger: nil)
        return Task { @MainActor in
            do {
                try await client.add(request)
                return true
            } catch {
                diagnostics.recordError(error, category: "notifications", event: "delivery_failed", fields: ["id": id])
                await refreshAuthorizationStatus()
                return false
            }
        }
    }

    @discardableResult
    func sendTestNotification() async -> Bool {
        let granted: Bool
        do {
            granted = try await client.requestAuthorization(options: [.alert, .sound])
        } catch {
            diagnostics.recordError(error, category: "notifications", event: "authorization_failed")
            await refreshAuthorizationStatus()
            return false
        }
        denied = !granted
        guard granted else { return false }
        return await deliver(
            id: Self.testIdentifier,
            title: tr("modaNitor 测试通知", "modaNitor Test Notification"),
            body: tr("系统通知已就绪，变慢或长时间阻止休眠时会提醒你。", "Notifications are working. You’ll be alerted on slowdowns or long sleep blockers.")
        ).value
    }

    static func route(for identifier: String) -> Page? {
        if identifier == "slow" { return .slowdowns }
        if identifier.hasPrefix("sleep:") { return .sleep }
        if identifier == testIdentifier { return .general }
        return nil
    }

    func handleNotificationResponse(identifier: String) {
        activateApp()
        if let page = Self.route(for: identifier) {
            onOpenPage?(page)
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler(Self.presentationOptions)
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let identifier = response.notification.request.identifier
        Task { @MainActor in
            self.handleNotificationResponse(identifier: identifier)
            completionHandler()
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
