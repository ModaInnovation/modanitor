import AppKit
import Foundation
import ModaAppCore
import os

final class BundleNameCache: @unchecked Sendable {
    private struct State {
        var entries: [String: String?] = [:]
        var generation: UInt64 = 0
    }

    private let storage = OSAllocatedUnfairLock<State>(initialState: State())
    private let notificationCenter: NotificationCenter
    private let resolve: @Sendable (String) -> String?
    private var observer: NSObjectProtocol?

    init(
        notificationCenter: NotificationCenter = .default,
        resolve: @escaping @Sendable (String) -> String? = { BundleNameCache.defaultResolve($0) }
    ) {
        self.notificationCenter = notificationCenter
        self.resolve = resolve
        observer = notificationCenter.addObserver(
            forName: ModaLocale.changedNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.invalidate()
        }
    }

    deinit {
        if let observer {
            notificationCenter.removeObserver(observer)
        }
    }

    func name(for path: String) -> String? {
        let lookup = storage.withLock { (cached: $0.entries[path], generation: $0.generation) }
        if let cached = lookup.cached {
            return cached
        }
        let resolved = resolve(path)
        storage.withLock { state in
            guard state.generation == lookup.generation else { return }
            if state.entries.count >= 512 { state.entries.removeAll(keepingCapacity: true) }
            state.entries[path] = resolved
        }
        return resolved
    }

    func invalidate() {
        storage.withLock { state in
            state.generation &+= 1
            state.entries.removeAll()
        }
    }

    static func defaultResolve(_ path: String) -> String? {
        let name = FileManager.default.displayName(atPath: path)
        return name.hasSuffix(".app") ? String(name.dropLast(4)) : name
    }
}

/// 历史曲线按分钟刷新。单独发布，避免占用页跟着每分钟的写入重绘。
@MainActor
final class HistoryClock: ObservableObject {
    @Published private(set) var savedMinute = 0

    func mark(_ minute: Int) { savedMinute = minute }
}

/// 定时读数，并把结果发布给界面。
@MainActor
final class Monitor: ObservableObject {
    typealias SampleProvider = @Sendable (RawSample?, Bool, Bool, PSCache?, Date) -> (RawSample, Snapshot, Bool)

    nonisolated static let logURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("modaNitor/slowdowns.json")
    nonisolated static let historyURL = logURL.deletingLastPathComponent().appendingPathComponent("history.sqlite")
    nonisolated static let bundleNameCache = BundleNameCache()
    nonisolated static let psFallbackInterval: TimeInterval = 30
    private static let dismissedKey = "dismissedFindings"

    @Published private(set) var snapshot: Snapshot?
    /// 只在卡顿开始、原因变化或结束时发布，进行中的每秒读数不打扰占用页。
    @Published private(set) var log: SlowdownLog
    @Published private(set) var maximumCapacity: String?
    @Published private(set) var dismissed: Set<String>
    let historyClock = HistoryClock()
    /// 最近一次写入历史的分钟，界面据此刷新曲线。
    var savedMinute: Int { historyClock.savedMinute }
    /// 每个采样周期取一次，供退出按钮共用。
    private(set) var runningApplications: [NSRunningApplication] = []
    var onUpdate: (() -> Void)?
    var onDiskInterval: ((DiskInterval, Snapshot) -> Void)?
    var onSaveFailure: ((Error) -> Void)?

    let performanceCores: Int = Int(Sampler.sysctlValue("hw.perflevel0.physicalcpu") as Int32? ?? 0)
    private let defaults: UserDefaults
    private let logURL: URL
    let logStore: SlowdownLogStore
    private let history: HistoryStore
    private let workspaceNotificationCenter: NotificationCenter
    private let sampleProvider: SampleProvider
    private nonisolated(unsafe) var sleepObservers: [NSObjectProtocol] = []
    private var sampleGeneration: UInt64 = 0
    /// 含进行中卡顿的实时记录；`log` 只同步界面需要看到的变化。
    private var logStorage: SlowdownLog
    private var accumulator = MinuteAccumulator()
    private(set) var disk = DiskActivity()
    private(set) var traffic = DiskActivity()
    /// 还没写盘的站点流量，每小时一组。
    private var pendingSites: [DiskBucket] = []
    private(set) var ssd = SSDActivity()
    private var ssdConflicts: Set<String>?
    private var pendingSSDConflicts: Set<String> = []
    var drives: [SSDDevice]? { previous?.ssds }
    var sampleDate: Date? { previousDate }
    private var historyWrite: Task<Void, Never>?
    private var pendingHistory: [HistoryBatch] = []
    private var restoredDay: Date?
    private var restoredTrafficDay: Date?
    private var clearingHistory = false
    private var powerMinute = 0
    private var previous: RawSample?
    private var previousDate: Date?
    private var psCache: PSCache?
    private var loop: Task<Void, Never>?
    private var sleeper: Task<Void, Error>?
    private var logWrite: Task<Void, Never>?
    private var sampling = false
    private var stopped = false
    var hasPreviousSample: Bool { previous != nil }
    private var isSlowdownActive: Bool {
        logStorage.current != nil || snapshot.flatMap(Diagnosis.slowKind) != nil
    }
    /// 界面打开时读得勤一些，平时放慢以省电。
    var isWatched = false {
        didSet {
            if !isWatched && !isSlowdownActive { psCache = nil }
            if isWatched != oldValue { wake() }
        }
    }

    /// 后台 10 秒轮询给 2 秒容差，方便系统合并唤醒；界面打开时仍保持更勤的读数。
    nonisolated static func pollTiming(published: Bool, hasSnapshot: Bool, isWatched: Bool) -> (interval: Duration, tolerance: Duration) {
        if !published || !hasSnapshot { return (.seconds(1), .milliseconds(200)) }
        return isWatched ? (.seconds(3), .milliseconds(500)) : (.seconds(10), .seconds(2))
    }

    nonisolated static func shouldRefreshEstimated(
        isWatched: Bool,
        isSlowdownActive: Bool,
        lastRefresh: Date?,
        now: Date
    ) -> Bool {
        guard isWatched || isSlowdownActive else { return false }
        guard let lastRefresh else { return true }
        return now.timeIntervalSince(lastRefresh) >= psFallbackInterval
    }

    nonisolated static func makePSCache(from raw: RawSample, at now: Date) -> PSCache {
        var readings: [ProcessIdentity: PSCachedReading] = [:]
        for process in raw.processes.values where process.source == .ps {
            readings[ProcessIdentity(pid: process.pid, started: process.started)] = PSCachedReading(
                cpuNanos: process.cpuNanos,
                memory: process.memory,
                cores: process.cachedCores
            )
        }
        return PSCache(
            readings: readings,
            uptimeNanos: raw.estimatedUptimeNanos ?? raw.uptimeNanos,
            refreshedAt: now
        )
    }

    init(defaults: UserDefaults, logURL: URL, historyURL: URL,
         workspaceNotificationCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
         sampleProvider: SampleProvider? = nil) {
        history = HistoryStore(url: historyURL)
        self.defaults = defaults
        self.logURL = logURL
        logStore = SlowdownLogStore(url: logURL)
        self.workspaceNotificationCenter = workspaceNotificationCenter
        self.sampleProvider = sampleProvider ?? { before, watched, slowActive, cache, now in
            let thermal = ThermalLevel(ProcessInfo.processInfo.thermalState)
            return Self.sample(since: before, hot: thermal.rawValue >= ThermalLevel.serious.rawValue, thermal: thermal,
                               isWatched: watched, isSlowdownActive: slowActive, psCache: cache, now: now)
        }
        dismissed = Set(defaults.stringArray(forKey: Self.dismissedKey) ?? [])
        logStorage = SlowdownLog.load(from: logURL)
        log = logStorage
        runningApplications = NSWorkspace.shared.runningApplications
        sleepObservers = [
            workspaceNotificationCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.resetOnPowerTransition(finishLog: true, restartLoop: false) }
            },
            workspaceNotificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.resetOnPowerTransition(finishLog: false, restartLoop: true) }
            },
        ]
    }

    deinit { sleepObservers.forEach(workspaceNotificationCenter.removeObserver) }

    private func resetOnPowerTransition(finishLog: Bool, restartLoop: Bool) {
        sampleGeneration &+= 1; previous = nil; psCache = nil
        disk.pause()
        traffic.pause()
        ssd.pause()
        if finishLog, finishLogStorage() { saveLog() }
        if restartLoop, !stopped, loop != nil { start() }
    }

    var slow: SlowKind? { logStorage.current?.kind }

    var appNames: [String: String] {
        Dictionary((snapshot?.apps ?? []).map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
    }

    var report: Report? {
        snapshot.map { Diagnosis.report($0, slow: slow, dismissed: dismissed, performanceCores: performanceCores) }
    }

    func start() {
        guard !stopped else { return }
        if loop != nil {
            wake()
            return
        }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, !self.stopped else { return }
                let published = await self.tick()
                guard !Task.isCancelled, !self.stopped else { return }
                // 第一次读数或唤醒重置后还算不出处理器占用，很快再读一次。
                let timing = Self.pollTiming(published: published, hasSnapshot: self.snapshot != nil, isWatched: self.isWatched)
                let sleep = Task {
                    try await Task.sleep(for: timing.interval, tolerance: timing.tolerance)
                }
                self.sleeper = sleep
                _ = await sleep.result
                self.sleeper = nil
            }
        }
    }

    /// 打断当前等待，让循环马上再读一次，而不拆掉整个轮询任务。
    private func wake() {
        sleeper?.cancel()
    }

    @discardableResult
    func stop() -> Task<Void, Never>? {
        let firstStop = !stopped
        stopped = true
        sampleGeneration &+= 1
        previous = nil
        psCache = nil
        sleeper?.cancel()
        sleeper = nil
        loop?.cancel()
        loop = nil
        if finishLogStorage() { saveLog() }
        // 不阻塞主线程，把尚未满一分钟的数据和卡顿记录交给后台刷盘并由调用方按需等待。
        guard firstStop else { return nil }
        let prior = historyWrite
        guard accumulator.minute != nil || disk.pending != nil || traffic.pending != nil || !pendingSites.isEmpty || ssd.hasPending || logWrite != nil || prior != nil else { return nil }
        historyWrite = Task {
            // 正在清空时，等删除事务确定提交或回滚后再接手剩余数据。
            await prior?.value
            let pending = accumulator.flush()
            let pendingDisk = disk.flush(), pendingTraffic = traffic.flush(), sites = pendingSites
            pendingSites = []
            let drives = ssd.flush()
            let date = pendingDisk?.date ?? pendingTraffic?.date ?? sites.first?.date ?? drives.first?.date
            if let minute = pending?.minute ?? date.map({ Int($0.timeIntervalSince1970 / 60) }) {
                pendingHistory.append(HistoryBatch(minute: minute, rows: pending?.rows ?? [:],
                                                   disk: pendingDisk.map { [$0] } ?? [],
                                                   network: pendingTraffic.map { [$0] } ?? [], sites: sites, drives: drives))
            }
            await persistHistory()
            await logWrite?.value
        }
        return historyWrite
    }

    private func identifySSDs(_ devices: [SSDDevice], at date: Date, generation: UInt64) async -> [SSDDevice] {
        guard generation == sampleGeneration, !devices.isEmpty else { return [] }
        var seen = Set<String>()
        for device in devices where !device.temporary && !device.id.isEmpty {
            if !seen.insert(device.id).inserted, ssdConflicts?.contains(device.id) != true {
                pendingSSDConflicts.insert(device.id)
            }
        }
        if (ssdConflicts == nil && !seen.isEmpty) || !pendingSSDConflicts.isEmpty {
            do {
                let keys = try await history.ssdConflicts(adding: pendingSSDConflicts, at: date)
                guard generation == sampleGeneration else { return [] }
                ssdConflicts = keys
                pendingSSDConflicts.removeAll()
            } catch {
                onSaveFailure?(error)
            }
        }
        // 读库失败时不能假定历史键可信。写冲突记录失败时，本次运行也要隔离并重试。
        let blocked = (ssdConflicts ?? seen).union(pendingSSDConflicts)
        return devices.map { device in
            device.id.isEmpty || blocked.contains(device.id) ? device.isolated : device
        }
    }

    @discardableResult
    func tick(now: Date = Date()) async -> Bool {
        guard !sampling, !stopped, !clearingHistory, !Task.isCancelled else { return false }
        sampling = true
        defer { sampling = false }
        let generation = sampleGeneration
        let before = previous
        let beforeDate = previousDate
        let watched = isWatched
        let slowActive = isSlowdownActive
        let currentCache = psCache
        let provider = sampleProvider
        let (raw, next, refreshedPS, interval) = await Task.detached(priority: .utility) {
            var (raw, next, refreshed) = provider(before, watched, slowActive, currentCache, now)
            if let devices = raw.ssds {
                raw.ssds = await self.identifySSDs(devices, at: now, generation: generation)
            }
            let interval = DiskInterval(raw, since: before, owners: next.ownerByPID, at: now, previousDate: beforeDate)
            return (raw, next, refreshed, interval)
        }.value
        guard !Task.isCancelled, !stopped, generation == sampleGeneration else { return false }
        let keepCache = isWatched || logStorage.current != nil || Diagnosis.slowKind(next) != nil
        if keepCache {
            if refreshedPS { psCache = Self.makePSCache(from: raw, at: now) }
        } else {
            psCache = nil
        }
        guard before != nil else {
            previous = raw
            previousDate = now
            onDiskInterval?(interval, next)
            return false
        }
        runningApplications = NSWorkspace.shared.runningApplications
        let iconPaths = next.apps.map(\.id)
        await Task.detached(priority: .utility) {
            AppIconCache.shared.prewarm(iconPaths)
        }.value
        let day = Calendar.current.startOfDay(for: now)
        var restored = restoredDay == day ? nil : await restore(since: day, now: now, table: .disk)
        guard !Task.isCancelled, !stopped, generation == sampleGeneration else { return false }
        previous = raw
        previousDate = now
        if restored != nil { restoredDay = day }
        if disk.today.date != day, restored == nil { restored = DiskBucket(date: day) }
        let finishedDisk = disk.record(interval, restored: restored)
        let finishedDrives = ssd.record(interval)
        snapshot = next
        onDiskInterval?(interval, next)
        feedLog(next, at: now)
        record(next, at: now, disk: finishedDisk, drives: finishedDrives)
        guard !Task.isCancelled, !stopped, generation == sampleGeneration else { return false }
        onUpdate?()
        return true
    }

    nonisolated static func sample(
        since previous: RawSample?,
        hot: Bool,
        thermal: ThermalLevel? = nil,
        isWatched: Bool,
        isSlowdownActive: Bool,
        psCache: PSCache?,
        now: Date,
        take: (Bool, PSCache?) -> RawSample = { Sampler.take(includeEstimated: $0, psCache: $1) },
        blockers: () -> [SleepBlocker] = Power.blockers,
        power: () -> PowerState = Power.state
    ) -> (RawSample, Snapshot, Bool) {
        var refreshedPS = shouldRefreshEstimated(
            isWatched: isWatched,
            isSlowdownActive: isSlowdownActive,
            lastRefresh: psCache?.refreshedAt,
            now: now
        )
        let activeCache = (isWatched || isSlowdownActive) ? psCache : nil
        var raw = take(refreshedPS, activeCache)
        var busy = Usage.busyFraction(raw, since: previous)
        if !refreshedPS,
           Diagnosis.slowKind(pressure: raw.pressure, hot: hot, busy: busy) != nil,
           shouldRefreshEstimated(isWatched: false, isSlowdownActive: true, lastRefresh: psCache?.refreshedAt, now: now) {
            refreshedPS = true
            raw = take(true, psCache)
            busy = Usage.busyFraction(raw, since: previous)
        }
        let grouped = Usage.group(raw, since: previous, bundleName: bundleName)
        let snapshot = Snapshot(
            apps: grouped.apps, ownerByPID: grouped.ownerByPID,
            busy: busy,
            pressure: raw.pressure, swapUsed: raw.swapUsed,
            totalMemory: ProcessInfo.processInfo.physicalMemory,
            coreCount: ProcessInfo.processInfo.processorCount,
            blockers: blockers(), power: power(), hot: hot,
            processesByPID: raw.processes,
            memoryUsed: raw.memoryUsed,
            thermal: thermal ?? (hot ? .serious : .nominal)
        )
        return (raw, snapshot, refreshedPS)
    }

    nonisolated static func bundleName(_ path: String) -> String? {
        bundleNameCache.name(for: path)
    }

    private func feedLog(_ snapshot: Snapshot, at now: Date) {
        let kind = Diagnosis.slowKind(snapshot)
        var usage: [String: Double] = [:]
        if let kind {
            for app in snapshot.apps { usage[app.name, default: 0] += kind == .memory ? Double(app.memory) : app.cores }
        }
        let before = logStorage
        if logStorage.feed(kind, usage: usage, at: now) { saveLog() }
        if Self.shouldPublishSlowdown(from: before, to: logStorage) { log = logStorage }
    }

    /// 进行中的卡顿每拍都会改结束时间，界面只需在开始、原因变化或结束时刷新。
    nonisolated static func shouldPublishSlowdown(from old: SlowdownLog, to new: SlowdownLog) -> Bool {
        if old.events != new.events { return true }
        switch (old.current, new.current) {
        case (nil, nil):
            return false
        case (nil, .some), (.some, nil):
            return true
        case let (previous?, next?):
            return previous.start != next.start || previous.kind != next.kind || previous.cause != next.cause
        }
    }

    @discardableResult
    private func finishLogStorage() -> Bool {
        let finished = logStorage.finish()
        if finished || log.current != nil { log = logStorage }
        return finished
    }

    private func saveLog() {
        let events = logStorage.events
        let store = logStore
        let previous = logWrite
        logWrite = Task { [weak self] in
            await previous?.value
            do { try await store.save(events) } catch { self?.onSaveFailure?(error) }
        }
    }

    /// 等到已提交的卡顿记录都写完，测试和退出时用来对齐磁盘状态。
    func flushLog() async {
        await logWrite?.value
    }

    func clearLog() {
        logStorage.clear()
        log = logStorage
        saveLog()
    }

    // MARK: - 历史

    var slowdowns: [Slowdown] { (logStorage.current.map { [$0] } ?? []) + logStorage.events }

    private func record(_ snapshot: Snapshot, at now: Date, disk: [DiskBucket], drives: [SSDPoint]) {
        let minute = Int(now.timeIntervalSince1970 / 60)
        let finished = accumulator.add(snapshot.apps, at: now)
        // 系统的功耗读数本身就更新得慢，每分钟记一次就够。
        let writePower = minute != powerMinute && snapshot.power.hasBattery && snapshot.power.percent != nil
        powerMinute = minute
        guard finished != nil || writePower || !disk.isEmpty || !drives.isEmpty else { return }
        let batch = HistoryBatch(minute: finished?.minute ?? (disk.isEmpty && drives.isEmpty ? minute : minute - 1),
                                 rows: finished?.rows ?? [:], powerMinute: writePower ? minute : nil,
                                 power: writePower ? snapshot.power : nil, disk: disk, drives: drives)
        enqueue(batch)
    }

    /// 写盘放到后台，避免这一分钟落盘拖住下一轮采样。
    private func enqueue(_ batch: HistoryBatch) {
        let prior = historyWrite
        historyWrite = Task {
            await prior?.value
            pendingHistory.append(batch)
            await persistHistory()
        }
    }

    /// 网络流量有自己的采样节奏，与进程采样分开累计。
    func recordTraffic(_ bucket: DiskBucket, sites: [DiskProcess: DiskBytes] = [:]) async {
        guard !stopped, !clearingHistory else { return }
        if !sites.isEmpty {
            let hour = Date(timeIntervalSince1970: floor(bucket.date.timeIntervalSince1970 / 3600) * 3600)
            if pendingSites.last?.date != hour { pendingSites.append(DiskBucket(date: hour)) }
            pendingSites[pendingSites.count - 1].add(DiskBucket(date: hour, seconds: bucket.seconds, bytes: sites))
        }
        let generation = sampleGeneration
        let day = Calendar.current.startOfDay(for: bucket.date)
        var restored = restoredTrafficDay == day ? nil : await restore(since: day, now: bucket.date, table: .net)
        guard !stopped, !clearingHistory, generation == sampleGeneration else { return }
        if restored != nil { restoredTrafficDay = day }
        if traffic.today.date != day, restored == nil { restored = DiskBucket(date: day) }
        let finished = traffic.record(bucket, measured: [TrafficMeter.identity], restored: restored)
        if let minute = finished.first.map({ Int($0.date.timeIntervalSince1970 / 60) }) {
            enqueue(HistoryBatch(minute: minute, network: finished, sites: pendingSites))
            pendingSites = []
        }
    }

    private func persistHistory() async {
        // 每次最多重试一次，后续随下一批或退出再试。连续失败六次的批次报告后淘汰。
        for _ in 0..<2 where !pendingHistory.isEmpty {
            let saved = pendingHistory.last { !$0.isEmpty }?.minute
            do {
                let result = try await history.save(pendingHistory)
                pendingHistory = result.pending
                if let saved { historyClock.mark(saved) }
                if let error = result.error { onSaveFailure?(error) }
            } catch { onSaveFailure?(error) }
            for index in pendingHistory.indices { pendingHistory[index].failures += 1 }
            pendingHistory.removeAll { $0.failures >= 6 }
        }
    }

    private func restore(since day: Date, now: Date, table: ActivityTable) async -> DiskBucket? {
        // 先确定在途批次的提交结果，再用同一天未提交的增量补齐快照，包括本分钟。
        await historyWrite?.value
        do {
            var result = try await history.disk(since: day, until: now + 60, step: HistoryRange.month.step, table: table).total
            for batch in pendingHistory {
                for bucket in table == .disk ? batch.disk : batch.network where bucket.date >= day && bucket.date <= now { result.add(bucket) }
            }
            if let bucket = table == .disk ? disk.pending : traffic.pending, bucket.date >= day && bucket.date <= now { result.add(bucket) }
            return result
        } catch {
            if !Task.isCancelled { onSaveFailure?(error) }
            return nil
        }
    }

    func historyApps(_ range: HistoryRange) async -> [HistoryApp] {
        await read { try await $0.apps(since: Date() - range.seconds) }
    }

    func historyProcesses(_ range: HistoryRange) async -> [String: [HistoryProcess]] {
        do { return try await history.processes(since: Date() - range.seconds) } catch {
            onSaveFailure?(error)
            return [:]
        }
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
        guard !clearingHistory else { return }
        clearingHistory = true
        sampleGeneration &+= 1
        let prior = historyWrite
        let clear = Task {
            await prior?.value
            defer { clearingHistory = false }
            do {
                let vacuumError = try await history.clear()
                previous = nil
                disk = DiskActivity()
                traffic = DiskActivity()
                pendingSites = []
                restoredTrafficDay = nil
                ssd = SSDActivity()
                ssdConflicts = nil
                pendingSSDConflicts.removeAll()
                restoredDay = nil
                accumulator = MinuteAccumulator()
                powerMinute = 0
                pendingHistory = []
                historyClock.mark(0)
                if let vacuumError { onSaveFailure?(vacuumError) }
            } catch { onSaveFailure?(error) }
        }
        historyWrite = clear
        await clear.value
    }

    func ssdPoints(_ device: String, range: HistoryRange, end: Date) async throws -> [SSDPoint] {
        try await history.ssd(device, since: end - range.seconds, until: end, step: range.step)
    }

    /// 某个应用在这段时间里访问的站点。按小时存，起点取整点。
    func siteUsage(app: String, since: Date, until: Date) async -> [SiteUsage] {
        let start = Date(timeIntervalSince1970: floor(since.timeIntervalSince1970 / 3600) * 3600)
        let report = await diskReport(since: start, until: until, step: max(1, Int(until.timeIntervalSince(start) / 60) + 1), table: .site)
        // 本分钟还没写盘的也算上。
        let rows = pendingSites.filter { $0.date >= start && $0.date <= until }.reduce(report.total.bytes) { $0.merging($1.bytes, uniquingKeysWith: +) }
        return SiteUsage.ranked(rows, app: app)
    }

    func diskReport(since: Date, until: Date, step: Int, table: ActivityTable = .disk) async -> DiskReport {
        do { return try await history.disk(since: since, until: until, step: step, table: table) } catch {
            if !Task.isCancelled { onSaveFailure?(error) }
            return DiskReport(total: DiskBucket(date: since), end: until)
        }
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

    // MARK: - 关闭和恢复提醒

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
