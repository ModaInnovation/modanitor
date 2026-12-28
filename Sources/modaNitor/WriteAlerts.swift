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

final class WriteDetector {
    private struct Point {
        let seconds: Double
        let bytes: Double
        // 一次构建峰值最多贡献这一拍的时长，无法替后续空闲时间达标。
        func coverage(_ rule: WriteRule) -> Double { min(seconds, bytes / rule.bytesPerSecond) }
    }

    private final class Episode {
        var leaders: Set<ProcessIdentity> = []
        var writers: Set<ProcessIdentity> = []
        var window: ArraySlice<Point> = []
        var seconds = 0.0
        var bytes = 0.0
        var coverage = 0.0
        var quiet = 0.0
        var below = 0.0
        var announcement: UUID?
        var submitted = false

        func interrupt() {
            quiet = 0
            below = 0
        }

        // 恢复只适用于已提醒事件。接近阈值的抖动需持续一个完整窗口才重新布防。
        func recovered(_ point: Point, rule: WriteRule) -> Bool {
            let threshold = rule.bytesPerSecond * point.seconds
            quiet = point.bytes < threshold * 0.8 ? quiet + point.seconds : 0
            below = point.bytes < threshold ? below + point.seconds : 0
            return quiet >= 30 || below >= rule.seconds
        }

        func observe(_ point: Point, rule: WriteRule) -> Bool {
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
            if window.startIndex >= max(128, window.count) { window = ArraySlice(window) }
            guard point.bytes >= rule.bytesPerSecond * point.seconds, seconds >= rule.seconds,
                  bytes >= rule.bytesPerSecond * seconds, coverage >= seconds * 0.8 else { return false }
            window = []
            return true
        }
    }

    private var episodes: [String: Episode] = [:]
    private var skipInterval = false
    private var restored: Set<String> = []

    /// 规则变化后丢弃候选和尚未提交的通知，已提交的事件仍需实际观测到恢复。
    func restartObservation() {
        episodes = episodes.filter { $0.value.submitted }
        skipInterval = true
    }

    func beginDelivery(_ alert: WriteAlert) -> Bool {
        guard let episode = episodes.values.first(where: { $0.announcement == alert.id }) else { return false }
        episode.submitted = true
        return true
    }

    func deliveryFailed(_ alert: WriteAlert) {
        episodes = episodes.filter { $0.value.announcement != alert.id }
    }

    func setIgnored(_ target: WriteTarget, _ ignored: Bool) {
        episodes = episodes.filter { $0.value.submitted || !target.matches($0.key) }
        if !ignored { restored.insert(target.id) }
    }

    func observe(_ interval: DiskInterval, in snapshot: Snapshot, rule: WriteRule,
                 ignored: [String: String]) -> [WriteAlert] {
        defer {
            skipInterval = false
            restored.removeAll()
        }
        let seconds = interval.bucket.seconds
        guard !skipInterval, seconds > 0 else {
            episodes = episodes.filter { $0.value.announcement != nil }
            for episode in episodes.values { episode.interrupt() }
            return []
        }
        let measuredApps = Set(interval.measured.compactMap { snapshot.ownerByPID[$0.pid] })
        var totals: [String: Double] = [:]
        var writers: [String: Set<ProcessIdentity>] = [:]
        for (process, delta) in interval.bucket.bytes where delta.written > 0 {
            totals[process.app, default: 0] += delta.written
            writers[process.app, default: []].insert(process.identity)
        }
        var next: [String: Episode] = [:]
        var alerts: [WriteAlert] = []
        for app in snapshot.apps {
            guard measuredApps.contains(app.id) || episodes[app.id] != nil else { continue }
            let bytes = totals[app.id] ?? 0
            let high = bytes >= rule.bytesPerSecond * seconds
            var leaders = app.unreadableLeaders
            for leader in app.leaders { leaders.insert(ProcessIdentity(pid: leader.pid, started: leader.started)) }
            var episode = episodes.removeValue(forKey: app.id) ?? Episode()
            let surviving = episode.writers.filter {
                interval.unreadable.contains($0) ||
                (snapshot.processesByPID[$0.pid]?.started == $0.started && snapshot.ownerByPID[$0.pid] == app.id)
            }
            // 负责进程偶尔漏采时，仍在写入的子进程足以证明是同一事件。
            let newLeaders = episode.leaders.isDisjoint(with: leaders) && episode.leaders.isDisjoint(with: interval.unreadable)
            let lostWriters = !episode.writers.isEmpty && episode.announcement == nil
            if surviving.isEmpty, !episode.leaders.isEmpty, newLeaders || lostWriters {
                episode = Episode()
            }
            episode.leaders = leaders
            episode.writers = surviving
            // 数据不足时，其他进程的可比增量独自达标才可继续。空闲进程不能替缺测者证明恢复。
            let missing = surviving.contains { !interval.measured.contains($0) || interval.writeResets.contains($0) }
            let baseline = interval.baselines.contains(app.id) && surviving.isEmpty && bytes == 0
            if !high && (missing || !measuredApps.contains(app.id) || baseline) {
                episode.interrupt()
                if episode.announcement != nil { next[app.id] = episode }
                continue
            }
            let point = Point(seconds: seconds, bytes: bytes)
            if let active = writers[app.id] { episode.writers.formUnion(active) }
            if episode.announcement != nil {
                if !episode.recovered(point, rule: rule) { next[app.id] = episode }
                continue
            }
            if episode.window.isEmpty, !ignored.isEmpty || !restored.isEmpty {
                let key = WriteTarget.key(app.id)
                guard ignored[key] == nil, !restored.contains(key) else { continue }
            }
            if episode.observe(point, rule: rule) {
                let target = WriteTarget(id: WriteTarget.key(app.id), name: app.name)
                let alert = WriteAlert(target: target, bytes: episode.bytes, seconds: episode.seconds)
                episode.announcement = alert.id
                alerts.append(alert)
            }
            next[app.id] = episode
        }
        // 进程仍在表中但整组读数失败时暂停恢复计时。全部退出后释放身份和事件。
        for (id, episode) in episodes where episode.announcement != nil {
            if !episode.leaders.isDisjoint(with: interval.unreadable) || !episode.writers.isDisjoint(with: interval.unreadable) {
                episode.interrupt()
                next[id] = episode
            }
        }
        episodes = next
        return alerts
    }
}
