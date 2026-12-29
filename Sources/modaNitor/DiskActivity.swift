import Foundation

struct DiskCounters: Equatable, Sendable {
    let read: UInt64
    let written: UInt64

    func delta(from old: Self) -> DiskBytes {
        DiskBytes(read: read >= old.read ? Double(read - old.read) : 0,
                  written: written >= old.written ? Double(written - old.written) : 0)
    }
}

struct DiskBytes: Equatable, Sendable {
    var read = 0.0
    var written = 0.0

    static func + (a: Self, b: Self) -> Self {
        Self(read: a.read + b.read, written: a.written + b.written)
    }

    func perSecond(_ elapsed: Double) -> Self {
        Self(read: read / elapsed, written: written / elapsed)
    }
}

struct DiskProcess: Hashable, Sendable {
    let app: String
    let name: String
    let identity: ProcessIdentity

    var label: String { "\(name) · PID \(identity.pid)" }
}

/// 各粒度都存增量和实际观测时长。先合计再算速率，避免前台、后台采样频率不同造成偏差。
struct DiskBucket: Sendable {
    let date: Date
    var seconds: Double = 0
    var bytes: [DiskProcess: DiskBytes] = [:]
    /// 仅实时点保留可比较的身份，区分进程空闲与缺测。
    var measured: Set<ProcessIdentity>?

    mutating func add(_ other: Self) {
        seconds += other.seconds
        bytes.merge(other.bytes, uniquingKeysWith: +)
    }

    func sum(app: String?, process: DiskProcess?) -> DiskBytes {
        if let process { return bytes[process] ?? DiskBytes() }
        return bytes.reduce(into: DiskBytes()) { total, row in
            if app == nil || row.key.app == app { total = total + row.value }
        }
    }

    func rate(app: DiskApp?, process: DiskProcess?) -> DiskBytes? {
        if let measured {
            if let process, !measured.contains(process.identity) { return nil }
            if let app, !app.processes.contains(where: { measured.contains($0.id.identity) }) { return nil }
        }
        return sum(app: app?.id, process: process).perSecond(seconds)
    }

    /// 按跨分钟的时间占比分摊，跨零点也只把属于今天的部分计入今日累计。
    mutating func split(at boundary: Date) -> Self {
        let remaining = date.timeIntervalSince(boundary)
        let fraction = (seconds - remaining) / seconds
        var earlier = Self(date: boundary - 60, seconds: seconds - remaining)
        for (key, amount) in bytes {
            let part = DiskBytes(read: (amount.read * fraction).rounded(), written: (amount.written * fraction).rounded())
            earlier.bytes[key] = part
            bytes[key] = DiskBytes(read: amount.read - part.read, written: amount.written - part.written)
        }
        seconds = remaining
        return earlier
    }
}

struct DiskInterval: Sendable {
    var bucket: DiskBucket
    var drives: [SSDPoint] = []
    let unreadable: Set<ProcessIdentity>
    var baselines: Set<String> = []
    var measured: Set<ProcessIdentity> = []
    var writeResets: Set<ProcessIdentity> = []

    init(_ raw: RawSample, since previous: RawSample?, owners: [pid_t: String], at date: Date, previousDate: Date? = nil) {
        bucket = DiskBucket(date: date)
        unreadable = raw.unreadable
        guard let previous, raw.uptimeNanos > previous.uptimeNanos else { return }
        let elapsed = Double(raw.uptimeNanos - previous.uptimeNanos) / 1e9
        guard elapsed <= 30 else { return }
        // 单调时钟在睡眠期间暂停。即使没收到唤醒通知，也不把整段增量除以几秒。
        if let previousDate, abs(date.timeIntervalSince(previousDate) - elapsed) > 2 { return }
        for device in raw.ssds ?? [] {
            guard let old = previous.ssds?.first(where: { $0.id == device.id && $0.connection == device.connection }),
                  let before = old.written, let after = device.written, after >= before else { continue }
            drives.append(SSDPoint(device: device.id, date: date - elapsed, seconds: elapsed, written: Double(after - before)))
        }
        for process in raw.processes.values {
            guard process.started != 0, let current = process.disk, let app = owners[process.pid] else { continue }
            guard let old = previous.processes[process.pid], old.started == process.started, let before = old.disk else {
                baselines.insert(app)
                continue
            }
            let id = ProcessIdentity(pid: process.pid, started: process.started)
            measured.insert(id)
            if current.written < before.written {
                writeResets.insert(id)
                baselines.insert(app)
            }
            let delta = current.delta(from: before)
            guard delta != DiskBytes() else { continue }
            bucket.bytes[DiskProcess(app: app, name: Usage.processName(process.path), identity: id)] = delta
        }
        if !measured.isEmpty { bucket.seconds = elapsed }
    }
}

struct DiskReport: Sendable {
    var total: DiskBucket
    var buckets: [DiskBucket] = []
    var end: Date
}

struct DiskActivity {
    private(set) var today = DiskBucket(date: .distantPast)
    private(set) var recent: [DiskBucket] = []
    var measured: Set<ProcessIdentity> { recent.last?.measured ?? [] }
    private(set) var pending: DiskBucket?

    mutating func pause() {
        recent = []
    }

    mutating func flush() -> DiskBucket? {
        defer { pending = nil }
        return pending
    }

    mutating func record(_ interval: DiskInterval, restored: DiskBucket?) -> [DiskBucket] {
        record(interval.bucket, measured: interval.measured, restored: restored)
    }

    mutating func record(_ bucket: DiskBucket, measured: Set<ProcessIdentity>, restored: DiskBucket?) -> [DiskBucket] {
        if let restored { today = restored }
        var current = bucket
        let now = current.date
        let minute = Date(timeIntervalSince1970: floor(now.timeIntervalSince1970 / 60) * 60)
        var finished: [DiskBucket] = []
        if pending?.date != minute, let old = flush() { finished.append(old) }
        if current.seconds > 0 {
            recent.removeAll { $0.date < now - HistoryRange.live.seconds }
            var point = current
            point.measured = measured
            recent.append(point)
            if now - current.seconds < minute {
                let earlier = current.split(at: minute)
                if finished.first?.date == earlier.date { finished[0].add(earlier) }
                else { finished.append(earlier) }
                if earlier.date >= today.date { today.add(earlier) }
            }
        } else {
            pause()
        }
        if current.seconds > 0 {
            if pending == nil { pending = DiskBucket(date: minute) }
            pending?.add(current)
            today.add(current)
        }
        return finished
    }
}

enum DiskColumn: CaseIterable {
    case readRate, writeRate, read, written

    func value(_ amounts: DiskAmounts) -> Double? {
        switch self {
        case .readRate: amounts.rate?.read
        case .writeRate: amounts.rate?.written
        case .read: amounts.total.read
        case .written: amounts.total.written
        }
    }
}

struct DiskAmounts {
    var total = DiskBytes()
    var rate: DiskBytes?
}

struct DiskRow: Identifiable {
    let id: DiskProcess
    let amounts: DiskAmounts
}

struct DiskApp: Identifiable {
    let id: String
    let name: String
    let amounts: DiskAmounts
    let processes: [DiskRow]
    let matches: [DiskRow]

    static func ranked(_ report: DiskReport, measured: Set<ProcessIdentity>?, names: [String: String],
                       query: String, column: DiskColumn, ascending: Bool, focus: WriteTarget? = nil) -> [Self] {
        func first(_ a: DiskAmounts, _ b: DiskAmounts) -> Bool? {
            let left = column.value(a), right = column.value(b)
            if left == right { return nil }
            guard let left, let right else { return left != nil }
            return ascending ? left < right : left > right
        }
        let groups = Dictionary(grouping: report.total.bytes, by: \.key.app)
        return groups.compactMap { id, processes -> Self? in
            if let focus, !focus.matches(id) { return nil }
            let name = names[id] ?? Usage.baseName(id)
            guard let matches = Usage.search(query, name: name, id: id, processes: processes, processName: \.key.label) else { return nil }
            var app = DiskAmounts()
            var rows: [DiskRow] = []
            for (key, bytes) in processes {
                let rate: DiskBytes?
                if let measured {
                    if measured.contains(key.identity), let last = report.buckets.last {
                        rate = (last.bytes[key] ?? DiskBytes()).perSecond(last.seconds)
                    } else {
                        rate = nil
                    }
                } else {
                    rate = bytes.perSecond(report.total.seconds)
                }
                rows.append(DiskRow(id: key, amounts: DiskAmounts(total: bytes, rate: rate)))
                app.total = app.total + bytes
                if let rate { app.rate = (app.rate ?? DiskBytes()) + rate }
            }
            rows.sort { a, b in
                first(a.amounts, b.amounts) ?? ((a.id.identity.pid, a.id.identity.started, a.id.name)
                    < (b.id.identity.pid, b.id.identity.started, b.id.name))
            }
            let hits = Set(matches.map(\.key))
            return Self(id: id, name: name, amounts: app, processes: rows,
                        matches: hits.isEmpty ? [] : rows.filter { hits.contains($0.id) })
        }.sorted { first($0.amounts, $1.amounts) ?? ($0.id < $1.id) }
    }
}
