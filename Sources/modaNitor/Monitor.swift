import AppKit
import Foundation
import ModaAppCore

/// 定时读数，并把结果发布给界面。
@MainActor
final class Monitor: ObservableObject {
    nonisolated static let logURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("modaNitor/slowdowns.json")
    nonisolated static let historyURL = logURL.deletingLastPathComponent().appendingPathComponent("history.sqlite")
    private static let dismissedKey = "dismissedFindings"

    @Published private(set) var snapshot: Snapshot?
    @Published private(set) var log: SlowdownLog
    @Published private(set) var maximumCapacity: String?
    @Published private(set) var dismissed: Set<String>
    /// 最近一次写入历史的分钟，界面据此刷新曲线。
    @Published private(set) var savedMinute = 0
    var onUpdate: (() -> Void)?
    var onSaveFailure: ((Error) -> Void)?

    let performanceCores: Int = Int(Sampler.sysctlValue("hw.perflevel0.physicalcpu") as Int32? ?? 0)
    private let defaults: UserDefaults
    private let logURL: URL
    private let history: HistoryStore
    private var accumulator = MinuteAccumulator()
    private var powerMinute = 0
    private var previous: RawSample?
    private var loop: Task<Void, Never>?
    private var sampling = false
    /// 界面打开时读得勤一些，平时放慢以省电。
    var isWatched = false {
        didSet { if isWatched != oldValue, loop != nil { start() } }
    }

    init(defaults: UserDefaults, logURL: URL, historyURL: URL) {
        history = HistoryStore(url: historyURL)
        self.defaults = defaults
        self.logURL = logURL
        dismissed = Set(defaults.stringArray(forKey: Self.dismissedKey) ?? [])
        log = SlowdownLog.load(from: logURL)
    }

    var slow: SlowKind? { log.current?.kind }

    var report: Report? {
        snapshot.map { Diagnosis.report($0, slow: slow, dismissed: dismissed, performanceCores: performanceCores) }
    }

    func start() {
        loop?.cancel()
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.tick()
                // 第一次读数还算不出处理器占用，很快再读一次。
                let seconds: Double = self.snapshot == nil ? 1 : self.isWatched ? 3 : 10
                try? await Task.sleep(for: .seconds(seconds))
            }
        }
    }

    func stop() {
        loop?.cancel()
        loop = nil
        if log.finish() { saveLog() }
        // 退出前把不满一分钟的部分也写进去。应用随后就结束，必须等它写完。
        guard let pending = accumulator.flush() else { return }
        let done = DispatchSemaphore(value: 0)
        Task.detached { [history] in
            try? await history.save(pending.minute, pending.rows)
            done.signal()
        }
        _ = done.wait(timeout: .now() + 2)
    }

    func tick() async {
        guard !sampling else { return }
        sampling = true
        defer { sampling = false }
        let before = previous
        let hot = ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
        let (raw, next) = await Task.detached(priority: .utility) { Self.sample(since: before, hot: hot) }.value
        previous = raw
        guard before != nil else { return }
        snapshot = next
        feedLog(next)
        await record(next)
        onUpdate?()
    }

    private nonisolated static func sample(since previous: RawSample?, hot: Bool) -> (RawSample, Snapshot) {
        let raw = Sampler.take()
        let grouped = Usage.group(raw, since: previous, bundleName: bundleName)
        return (raw, Snapshot(
            apps: grouped.apps, ownerByPID: grouped.ownerByPID,
            busy: Usage.busyFraction(raw, since: previous),
            pressure: raw.pressure, swapUsed: raw.swapUsed,
            totalMemory: ProcessInfo.processInfo.physicalMemory,
            coreCount: ProcessInfo.processInfo.processorCount,
            blockers: Power.blockers(), power: Power.state(), hot: hot
        ))
    }

    nonisolated static func bundleName(_ path: String) -> String? {
        let name = FileManager.default.displayName(atPath: path)
        return name.hasSuffix(".app") ? String(name.dropLast(4)) : name
    }

    private func feedLog(_ snapshot: Snapshot) {
        let kind = Diagnosis.slowKind(snapshot)
        var usage: [String: Double] = [:]
        if let kind {
            for app in snapshot.apps { usage[app.name, default: 0] += kind == .memory ? Double(app.memory) : app.cores }
        }
        if log.feed(kind, usage: usage, at: Date()) { saveLog() }
    }

    private func saveLog() {
        do { try log.save(to: logURL) } catch { onSaveFailure?(error) }
    }

    func clearLog() {
        log.clear()
        saveLog()
    }

    // MARK: - 历史

    var slowdowns: [Slowdown] { (log.current.map { [$0] } ?? []) + log.events }

    private func record(_ snapshot: Snapshot) async {
        let now = Date(), minute = Int(now.timeIntervalSince1970 / 60)
        let finished = accumulator.add(snapshot.apps, at: now)
        do {
            // 系统的功耗读数本身就更新得慢，每分钟记一次就够。
            if minute != powerMinute {
                powerMinute = minute
                try await history.savePower(minute, snapshot.power)
            }
            guard let finished else { return }
            try await history.save(finished.minute, finished.rows)
            savedMinute = finished.minute
        } catch { onSaveFailure?(error) }
    }

    func historyApps(_ range: HistoryRange) async -> [HistoryApp] {
        await read { try await $0.apps(since: Date() - range.seconds) }
    }

    func historyProcesses(app: String, _ range: HistoryRange) async -> [HistoryProcess] {
        await read { try await $0.processes(app: app, since: Date() - range.seconds) }
    }

    func historyPoints(app: String, process: String, _ range: HistoryRange) async -> [HistoryPoint] {
        let since = Date() - range.seconds
        // 第一段可能从范围之前开始，画出来会超出左边界。
        return await read { try await $0.points(app: app, process: process, since: since, step: range.step).filter { $0.date >= since } }
    }

    func powerPoints(_ range: HistoryRange) async -> [PowerPoint] {
        let since = Date() - range.seconds
        return await read { try await $0.power(since: since, step: range.step).filter { $0.date >= since } }
    }

    func clearHistory() async {
        do { try await history.clear() } catch { onSaveFailure?(error) }
    }

    private func read<T>(_ query: (HistoryStore) async throws -> [T]) async -> [T] {
        do { return try await query(history) } catch {
            onSaveFailure?(error)
            return []
        }
    }

    func loadMaximumCapacity() async {
        guard maximumCapacity == nil else { return }
        maximumCapacity = await Task.detached(priority: .utility) { Power.maximumCapacity() }.value
    }

    // MARK: - 「这是我要的」

    func dismiss(_ id: String) { setDismissed(dismissed.union([id])) }
    func restoreDismissed() { setDismissed([]) }

    private func setDismissed(_ next: Set<String>) {
        dismissed = next
        defaults.set(next.sorted(), forKey: Self.dismissedKey)
        onUpdate?()
    }
}

/// 退出一组进程。只请求正常退出，不强制结束，让应用有机会保存内容。
@MainActor
enum Quitter {
    enum Target {
        case applications([NSRunningApplication])
        case process(ProcessReading)
    }

    static func target(for app: AppUsage, running: [NSRunningApplication] = NSWorkspace.shared.runningApplications) -> Target? {
        guard !app.isSystem, !app.leaders.contains(where: { $0.pid == getpid() }) else { return nil }
        if let bundle = app.bundlePath {
            let exact = running.filter { $0.bundleURL?.path == bundle }
            let matches = exact.isEmpty ? running.filter { $0.bundleURL?.path.hasPrefix(bundle + "/") == true } : exact
            if !matches.isEmpty { return .applications(matches) }
        }
        // 命令行程序只在归属唯一时才能退出，避免一次误停好几个同名程序。
        guard app.leaders.count == 1, let leader = app.leaders.first, leader.uid == getuid(), leader.pid > 1 else { return nil }
        return .process(leader)
    }

    static func quit(_ target: Target) -> Bool {
        switch target {
        case .applications(let list):
            return list.map { $0.terminate() }.contains(true)
        case .process(let process):
            // 确认期间原进程可能已经结束，pid 被别的进程拿去用。
            guard Sampler.isAlive(process.pid, started: process.started) else { return true }
            return kill(process.pid, SIGTERM) == 0
        }
    }

    /// 只看被要求退出的程序。应用自带的更新程序可能继续在后台运行，不算没退出。
    static func isRunning(_ target: Target) -> Bool {
        switch target {
        case .applications(let list): list.contains { !$0.isTerminated }
        case .process(let process): Sampler.isAlive(process.pid, started: process.started)
        }
    }
}
