import Foundation

struct Slowdown: Codable, Equatable, Identifiable, Sendable {
    let start: Date
    var end: Date
    let kind: SlowKind
    /// 期间累计占用最多的应用。
    var cause: String

    var id: Date { start }
}

/// 把一次次读数合并成「几点到几点卡过，是谁造成的」。
struct SlowdownLog: Sendable {
    /// 连续变慢 15 秒才算，避免打开应用时的瞬间尖峰；恢复 30 秒才算结束，避免一次卡顿被拆成几条。
    static let enterAfter: TimeInterval = 15
    static let leaveAfter: TimeInterval = 30
    static let keepFor: TimeInterval = 30 * 86400
    static let limit = 200

    private(set) var events: [Slowdown]
    /// 正在发生的卡顿。
    private(set) var current: Slowdown?
    private var pending: (kind: SlowKind, since: Date)?
    private var lastSlow: Date?
    private var totals: [String: Double] = [:]
    private var lastFeed: Date?

    init(events: [Slowdown] = []) { self.events = events }

    /// 返回 true 表示记录有变化，需要保存。
    mutating func feed(_ kind: SlowKind?, usage: [String: Double], at now: Date) -> Bool {
        // 两次读数隔得太久说明 Mac 睡过或应用停过，中间发生了什么并不知道，不能连成一段。
        var closed = false
        if let lastFeed, now.timeIntervalSince(lastFeed) > 60 || now < lastFeed { closed = finish(); pending = nil }
        lastFeed = now

        if let kind {
            lastSlow = now
            for (name, value) in usage { totals[name, default: 0] += value }
            if current != nil {
                let cause = leader
                current?.end = now
                current?.cause = cause
                return closed
            }
            if pending?.kind != kind { pending = (kind, now); totals = usage }
            if let pending, now.timeIntervalSince(pending.since) >= Self.enterAfter {
                current = Slowdown(start: pending.since, end: now, kind: kind, cause: leader)
            }
            return closed
        }
        if current == nil { pending = nil; totals = [:]; return closed }
        guard let lastSlow, now.timeIntervalSince(lastSlow) >= Self.leaveAfter else { return closed }
        return finish() || closed
    }

    /// 结束正在进行的一条。退出应用前也要调用，否则会丢。
    mutating func finish() -> Bool {
        defer { current = nil; pending = nil; totals = [:]; lastSlow = nil }
        guard let current else { return false }
        events.insert(current, at: 0)
        prune(now: current.end)
        return true
    }

    mutating func clear() { events = [] }

    private mutating func prune(now: Date) {
        events = Array(events.filter { now.timeIntervalSince($0.end) < Self.keepFor }.prefix(Self.limit))
    }

    private var leader: String { totals.max { ($0.value, $1.key) < ($1.value, $0.key) }?.key ?? "" }

    // MARK: - 存取

    static func load(from url: URL) -> SlowdownLog {
        guard let data = try? Data(contentsOf: url) else { return SlowdownLog() }
        return SlowdownLog(events: (try? JSONDecoder().decode([Slowdown].self, from: data)) ?? [])
    }

    func save(to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(events).write(to: url, options: .atomic)
    }
}

/// 卡顿记录的串行写盘。JSON 编码和原子写入都在这个 actor 上完成，主线程只提交快照。
actor SlowdownLogStore {
    let url: URL
    private(set) var completedWrites = 0
    private(set) var lastWriteWasOnMainThread = false
    private(set) var lastSavedEvents: [Slowdown] = []

    init(url: URL) {
        self.url = url
    }

    func save(_ events: [Slowdown]) throws {
        lastWriteWasOnMainThread = Thread.isMainThread
        try SlowdownLog(events: events).save(to: url)
        completedWrites += 1
        lastSavedEvents = events
    }

    func load() -> SlowdownLog {
        SlowdownLog.load(from: url)
    }
}
