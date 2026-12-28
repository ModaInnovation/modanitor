import CryptoKit
import Foundation
import ModaAppCore

/// 应用归属键可能是用户目录里的完整路径。通知和忽略列表只保留摘要与显示名。
struct WriteTarget: Equatable, Identifiable {
    let id: String
    let name: String

    static func key(_ app: String) -> String {
        Data(SHA256.hash(data: Data(app.utf8))).base64EncodedString()
    }

    func matches(_ app: String) -> Bool { Self.key(app) == id }
}

struct WriteRule: Equatable {
    static let rates = 0.1...1000.0
    static let durations = 1...60
    let megabytes: Double
    let minutes: Int

    init(megabytes: Double = 1, minutes: Int = 5) {
        self.megabytes = Self.rates.contains(megabytes) ? (megabytes * 1000).rounded() / 1000 : 1
        self.minutes = Self.durations.contains(minutes) ? minutes : 5
    }

    var bytesPerSecond: Double { (megabytes * 1_000_000).rounded() }
    var seconds: Double { Double(minutes * 60) }
}

struct WriteAlert {
    let id = UUID()
    let target: WriteTarget
    let bytes: Double
    let seconds: Double

    var body: String {
        let amount = Format.disk(bytes)
        let rate = Format.disk(bytes / seconds, rate: true)
        let minutes = Int(seconds) / 60, rest = Int(seconds) % 60
        return tr("持续写入 · \(minutes) 分 \(rest) 秒内进程逻辑写入 \(amount)，平均 \(rate)。",
                  "Sustained logical writes: \(amount) in \(minutes) min \(rest) s, averaging \(rate).")
    }
}

struct WriteDetector {
    private struct Point {
        let seconds: Double
        let bytes: Double
        // 一次构建峰值最多贡献这一拍的时长，无法替后续空闲时间达标。
        func coverage(_ rule: WriteRule) -> Double { min(seconds, bytes / rule.bytesPerSecond) }
    }

    private struct Episode {
        var leaders: Set<ProcessIdentity>
        var writers: Set<ProcessIdentity> = []
        var window: [Point] = []
        var seconds = 0.0
        var bytes = 0.0
        var coverage = 0.0
        var quiet = 0.0
        var absent = 0.0
        var announcement: UUID?

        mutating func observe(_ point: Point, rule: WriteRule) -> Bool {
            let high = point.bytes >= rule.bytesPerSecond * point.seconds
            quiet = high ? 0 : quiet + point.seconds
            guard announcement == nil else { return false }
            window.append(point)
            seconds += point.seconds
            bytes += point.bytes
            coverage += point.coverage(rule)
            // 保留完整的观测区间，通知里的时间与写入量来自同一组实际样本。
            while let first = window.first, seconds - first.seconds >= rule.seconds {
                seconds -= first.seconds
                bytes -= first.bytes
                coverage -= first.coverage(rule)
                window.removeFirst()
            }
            guard high, seconds >= rule.seconds, bytes >= rule.bytesPerSecond * seconds,
                  coverage >= seconds * 0.8 else { return false }
            window = []
            return true
        }
    }

    private var episodes: [String: Episode] = [:]
    private var skipInterval = false
    private var restored: Set<String> = []

    /// 规则变化后先取得新基线，已提醒的应用仍需实际观测到恢复才重新提醒。
    mutating func restartObservation() {
        episodes = episodes.filter { $0.value.announcement != nil }
        skipInterval = true
    }

    mutating func deliveryFailed(_ alert: WriteAlert) {
        episodes = episodes.filter { $0.value.announcement != alert.id }
    }

    mutating func setIgnored(_ target: WriteTarget, _ ignored: Bool) {
        episodes = episodes.filter { !target.matches($0.key) }
        if !ignored { restored.insert(target.id) }
    }

    mutating func observe(_ interval: DiskInterval, in snapshot: Snapshot, rule: WriteRule,
                          ignored: [String: String]) -> [WriteAlert] {
        defer {
            skipInterval = false
            restored.removeAll()
        }
        let seconds = interval.bucket.seconds
        guard !skipInterval, seconds > 0 else {
            episodes = episodes.filter { $0.value.announcement != nil }
            for id in episodes.keys { episodes[id]?.quiet = 0 }
            return []
        }
        var totals: [String: Double] = [:]
        var writers: [String: Set<ProcessIdentity>] = [:]
        for (process, delta) in interval.bucket.bytes where delta.written > 0 {
            totals[process.app, default: 0] += delta.written
            writers[process.app, default: []].insert(process.identity)
        }
        var next: [String: Episode] = [:]
        var alerts: [WriteAlert] = []
        for app in snapshot.apps {
            let bytes = totals[app.id] ?? 0
            let high = bytes >= rule.bytesPerSecond * seconds
            guard high || episodes[app.id] != nil else { continue }
            let leaders = Set(app.leaders.map { ProcessIdentity(pid: $0.pid, started: $0.started) })
            var prior = episodes.removeValue(forKey: app.id)
            if let old = prior, !leaders.isEmpty, old.leaders.isDisjoint(with: leaders) { prior = nil }
            if prior == nil {
                guard high else { continue }
                let key = WriteTarget.key(app.id)
                guard ignored[key] == nil, !restored.contains(key) else { continue }
            }
            var episode = prior ?? Episode(leaders: leaders)
            episode.leaders = leaders
            episode.absent = 0
            // 同组空闲进程仍可读时，也不能把写入进程的缺测或计数回退当成已恢复。
            episode.writers = episode.writers.filter {
                snapshot.processesByPID[$0.pid]?.started == $0.started && snapshot.ownerByPID[$0.pid] == app.id
            }
            // 全部写入进程都消失了，空闲的负责进程不能把两段写入拼成一次异常。
            if !high, episode.writers.isEmpty, episode.announcement == nil { continue }
            let missing = episode.writers.contains { !interval.measured.contains($0) || interval.writeResets.contains($0) }
            let unobserved = !high && episode.writers.isEmpty && !interval.measured.contains { snapshot.ownerByPID[$0.pid] == app.id }
            if unobserved || (missing && !high) {
                episode.quiet = 0
                if episode.announcement != nil { next[app.id] = episode }
                continue
            }
            episode.writers.formUnion(writers[app.id] ?? [])
            if episode.observe(Point(seconds: seconds, bytes: bytes), rule: rule) {
                let target = WriteTarget(id: WriteTarget.key(app.id), name: app.name)
                let alert = WriteAlert(target: target, bytes: episode.bytes, seconds: episode.seconds)
                episode.announcement = alert.id
                alerts.append(alert)
            }
            if episode.quiet < 30 { next[app.id] = episode }
        }
        // 整个应用偶尔漏采时保留去重状态。重启由负责进程身份变化立即识别。
        for (id, var episode) in episodes where episode.announcement != nil {
            episode.absent += seconds
            episode.quiet = 0
            if episode.absent < 30 { next[id] = episode }
        }
        episodes = next
        return alerts
    }
}
