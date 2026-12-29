import Foundation
import SQLite3

/// 一条历史曲线：整个应用，或应用里的某一种进程。
struct SeriesKey: Hashable, Sendable {
    let app: String
    let name: String
    /// 空字符串表示整个应用。
    let process: String
}

struct MinuteUsage: Equatable, Sendable {
    var memory: Double
    var peakMemory: Double
    var cores: Double
    var peakCores: Double
}

/// 曲线上的一个点。中间断开过就换一段，画图时不连线。
protocol TimelinePoint {
    var date: Date { get }
    var segment: Int { get set }
}

struct HistoryPoint: TimelinePoint, Equatable, Identifiable, Sendable {
    let date: Date
    let memory: Double
    let peakMemory: Double
    let cores: Double
    let peakCores: Double
    /// 中间断开过（Mac 睡眠或应用没在运行）就换一段，画图时不连线。
    var segment = 0

    var id: Date { date }
}

struct PowerPoint: TimelinePoint, Equatable, Identifiable, Sendable {
    let date: Date
    let percent: Double
    let pluggedIn: Bool
    let inputWatts: Double?
    let loadWatts: Double?
    var segment = 0

    var id: Date { date }

    /// 插着电但输入功率低于整机用电（留 1W 测量误差）。
    var isChargerDraining: Bool {
        guard pluggedIn, let inputWatts, let loadWatts else { return false }
        return loadWatts - inputWatts > 1
    }

    /// 连续插着电的时段。每个点代表从它开始的 step 分钟。
    static func pluggedSpans(_ points: [PowerPoint], step: Int) -> [ClosedRange<Date>] {
        var spans: [(segment: Int, range: ClosedRange<Date>)] = []
        var previous: PowerPoint?
        for point in points {
            defer { previous = point }
            guard point.pluggedIn else { continue }
            let end = point.date + Double(step) * 60
            if let last = spans.last, previous?.pluggedIn == true, last.segment == point.segment {
                spans[spans.count - 1].range = last.range.lowerBound...end
            } else {
                spans.append((point.segment, point.date...end))
            }
        }
        return spans.map(\.range)
    }
}

struct HistoryApp: Equatable, Identifiable, Sendable {
    let id: String
    let name: String
    let memory: Double
    let peakMemory: Double
    let cores: Double
    let peakCores: Double
    let minutes: Int
    var processes: [HistoryProcess] = []
}

struct HistoryProcess: Equatable, Identifiable, Sendable {
    let id: String
    let memory: Double
    let peakMemory: Double
    let cores: Double
    let peakCores: Double
    let minutes: Int
}

/// 表头排序：点一下倒序，再点正序，第三下恢复默认（平均占用从高到低）。
struct HistorySort: Equatable {
    enum Column { case name, average, peak, time }

    let column: Column
    var ascending = false

    static func next(_ current: HistorySort?, clicking column: Column) -> HistorySort? {
        guard let current, current.column == column else { return HistorySort(column: column) }
        return current.ascending ? nil : HistorySort(column: column, ascending: true)
    }

    static func apply(_ sort: HistorySort?, to apps: [HistoryApp], byCPU: Bool) -> [HistoryApp] {
        func average(_ app: HistoryApp) -> Double { byCPU ? app.cores : app.memory }
        func peak(_ app: HistoryApp) -> Double { byCPU ? app.peakCores : app.peakMemory }
        // 数值相同时按默认顺序排，每分钟刷新时行不会乱跳。
        func standard(_ a: HistoryApp, _ b: HistoryApp) -> Bool { (average(a), b.id) > (average(b), a.id) }
        guard let sort else { return apps.sorted(by: standard) }
        func order<T: Comparable>(_ a: T, _ b: T) -> ComparisonResult { a < b ? .orderedAscending : a > b ? .orderedDescending : .orderedSame }
        return apps.sorted { a, b in
            let result = switch sort.column {
            case .name: a.name.localizedStandardCompare(b.name)
            case .average: order(average(a), average(b))
            case .peak: order(peak(a), peak(b))
            case .time: order(a.minutes, b.minutes)
            }
            return result == .orderedSame ? standard(a, b) : result == (sort.ascending ? .orderedAscending : .orderedDescending)
        }
    }
}

enum HistoryRange: String, CaseIterable, Sendable {
    case live, hour, day, week, month

    static let standard: [Self] = [.hour, .day, .week]
    var seconds: TimeInterval { [.live: 180, .hour: 3600, .day: 86400, .week: 7 * 86400, .month: 30 * 86400][self]! }
    /// 每个历史点合并的分钟数。实时曲线直接显示每次采样。
    var step: Int { [.live: 1, .hour: 1, .day: 5, .week: 30, .month: 120][self]! }
}

/// 把几秒一次的读数合并成每分钟一条。
struct MinuteAccumulator: Sendable {
    /// 太小的不记，否则几百个系统小进程会占满数据库。
    static let minimumMemory: Double = 50 * 1024 * 1024
    static let minimumCores = 0.02

    private(set) var minute: Int?
    private var totals: [SeriesKey: (sum: MinuteUsage, count: Int)] = [:]

    /// 进入新的一分钟时返回上一分钟的结果。
    mutating func add(_ apps: [AppUsage], at date: Date) -> (minute: Int, rows: [SeriesKey: MinuteUsage])? {
        let now = Int(date.timeIntervalSince1970 / 60)
        let finished = minute != nil && minute != now ? flush() : nil
        minute = now
        for app in apps {
            record(SeriesKey(app: app.id, name: app.name, process: ""), Double(app.memory), app.cores)
            // 只有一种进程且和应用同名时不重复记录；不同名的要记，否则历史里搜不到这个进程。
            guard app.processes.count > 1 || app.processes.first?.name != Usage.baseName(app.id) else { continue }
            for process in app.processes {
                record(SeriesKey(app: app.id, name: app.name, process: process.name), Double(process.memory), process.cores)
            }
        }
        return finished
    }

    mutating func flush() -> (minute: Int, rows: [SeriesKey: MinuteUsage])? {
        defer { minute = nil; totals = [:] }
        guard let minute else { return nil }
        let rows = totals.mapValues { entry -> MinuteUsage in
            var usage = entry.sum
            usage.memory /= Double(entry.count)
            usage.cores /= Double(entry.count)
            return usage
        }.filter { $0.value.peakMemory >= Self.minimumMemory || $0.value.cores >= Self.minimumCores }
        return rows.isEmpty ? nil : (minute, rows)
    }

    private mutating func record(_ key: SeriesKey, _ memory: Double, _ cores: Double) {
        var entry = totals[key] ?? (MinuteUsage(memory: 0, peakMemory: 0, cores: 0, peakCores: 0), 0)
        entry.sum.memory += memory
        entry.sum.cores += cores
        entry.sum.peakMemory = max(entry.sum.peakMemory, memory)
        entry.sum.peakCores = max(entry.sum.peakCores, cores)
        entry.count += 1
        totals[key] = entry
    }
}

struct HistoryBatch: Sendable {
    let minute: Int
    var rows: [SeriesKey: MinuteUsage] = [:]
    var powerMinute: Int?
    var power: PowerState?
    var disk: [DiskBucket] = []
    /// 下载记在 read，上传记在 written，与磁盘活动共用聚合和曲线。
    var network: [DiskBucket] = []
    /// 各应用到各站点的流量，按小时合计。
    var sites: [DiskBucket] = []
    var drives: [SSDPoint] = []
    var failures = 0

    var isEmpty: Bool { rows.isEmpty && disk.isEmpty && network.isEmpty && sites.isEmpty && drives.isEmpty }
}

/// 按分钟存增量的两组表，结构相同。
enum ActivityTable: String, CaseIterable, Sendable { case disk, net, site }

/// 占用和供电保留 7 天，磁盘活动和网络流量保留 30 天。聚合走只读连接，避免堵住每分钟落盘。
actor HistoryStore {
    struct Failure: Error, CustomStringConvertible {
        let code: Int32
        let description: String
    }

    static let keepMinutes = 7 * 1440
    private let url: URL
    private let writer: SQLiteHandle
    private let reader: HistoryReader
    private var ids: [SeriesKey: Int64] = [:]
    private var lastPrune = 0

    init(url: URL) {
        self.url = url
        writer = SQLiteHandle(url: url, readOnly: false)
        reader = HistoryReader(url: url)
    }

    deinit { writer.close() }

    /// 测试用：写入连接上实际 prepare 的次数，复用后不应随保存次数线性增长。
    var writerPrepareCount: Int { writer.prepareCount }

    // MARK: 写入

    func save(_ minute: Int, _ rows: [SeriesKey: MinuteUsage]) throws {
        try save(minute, rows, powerMinute: nil, power: nil)
    }

    func save(_ minute: Int, _ rows: [SeriesKey: MinuteUsage], powerMinute: Int?, power: PowerState?,
              disk: [DiskBucket] = []) throws {
        let batch = HistoryBatch(minute: minute, rows: rows, powerMinute: powerMinute, power: power, disk: disk)
        if let error = try save([batch]).error { throw error }
    }

    /// 全部回滚时抛错。提交后只返回未写入的磁盘增量，避免重放已提交的读写量。
    func save(_ batches: [HistoryBatch]) throws -> (pending: [HistoryBatch], error: Error?) {
        try open()
        try writer.exec("BEGIN IMMEDIATE")
        var pending: [HistoryBatch] = []
        var diskError: Error?
        do {
            for batch in batches {
                try write(batch.rows, minute: batch.minute)
                if let minute = batch.powerMinute, let power = batch.power { try writePower(minute, power) }
                if !batch.disk.isEmpty {
                    try writer.exec("SAVEPOINT disk")
                    do {
                        for bucket in batch.disk { try write(bucket, to: .disk) }
                    } catch {
                        try writer.exec("ROLLBACK TO disk")
                        pending.append(HistoryBatch(minute: batch.minute, disk: batch.disk, failures: batch.failures))
                        diskError = error
                    }
                    try writer.exec("RELEASE disk")
                }
                if !batch.network.isEmpty || !batch.sites.isEmpty {
                    try writer.exec("SAVEPOINT net")
                    do {
                        for bucket in batch.network { try write(bucket, to: .net) }
                        for bucket in batch.sites { try write(bucket, to: .site) }
                    } catch {
                        try writer.exec("ROLLBACK TO net")
                        pending.append(HistoryBatch(minute: batch.minute, network: batch.network, sites: batch.sites, failures: batch.failures))
                        diskError = error
                    }
                    try writer.exec("RELEASE net")
                }
                if !batch.drives.isEmpty {
                    try writer.exec("SAVEPOINT drives")
                    do {
                        for point in batch.drives { try writeSSD(point) }
                    } catch {
                        try writer.exec("ROLLBACK TO drives")
                        pending.append(HistoryBatch(minute: batch.minute, drives: batch.drives, failures: batch.failures))
                        diskError = error
                    }
                    try writer.exec("RELEASE drives")
                }
                try pruneIfNeeded(batch.minute)
            }
            try writer.exec("COMMIT")
            return (pending, diskError)
        } catch {
            ids = [:]
            lastPrune = 0
            try? writer.exec("ROLLBACK")
            throw error
        }
    }

    func savePower(_ minute: Int, _ power: PowerState) throws {
        guard power.hasBattery, power.percent != nil else { return }
        try open()
        try writePower(minute, power)
    }

    /// 删除事务失败才抛错。提交后的空间回收失败单独报告，调用方仍须丢弃旧缓存。
    @discardableResult
    func clear() async throws -> Error? {
        try open()
        await reader.close()
        ids = [:]
        try writer.exec("BEGIN IMMEDIATE")
        do {
            try writer.exec("""
                DELETE FROM sample;
                DELETE FROM series;
                DELETE FROM power;
                DELETE FROM disk_sample;
                DELETE FROM disk_source;
                DELETE FROM disk_time;
                DELETE FROM net_sample;
                DELETE FROM net_source;
                DELETE FROM net_time;
                DELETE FROM site_sample;
                DELETE FROM site_source;
                DELETE FROM site_time;
                DELETE FROM ssd_sample;
                DELETE FROM ssd_conflict;
                COMMIT;
                """)
        } catch {
            try? writer.exec("ROLLBACK")
            throw error
        }
        do { try writer.run("VACUUM"); return nil } catch { return error }
    }

    // 首次采样或发现新冲突时同步，避免每拍读库。即使还没有写入增量也要记住冲突。
    func ssdConflicts(adding keys: Set<String>, at date: Date) throws -> Set<String> {
        try open()
        for key in keys {
            try writer.run("INSERT OR REPLACE INTO ssd_conflict (device, minute) VALUES (?, ?)",
                           [.text(key), .int(HistorySQL.minute(date))])
        }
        return Set(try writer.query("SELECT device FROM ssd_conflict") { HistorySQL.text($0, 0) })
    }

    // MARK: 查询（只读连接，不占用写入 actor）

    nonisolated func apps(since: Date) async throws -> [HistoryApp] {
        try await prepareForReading()
        return try await reader.apps(since: since)
    }

    nonisolated func processes(since: Date) async throws -> [String: [HistoryProcess]] {
        try await prepareForReading()
        return try await reader.processes(since: since)
    }

    nonisolated func points(app: String, process: String = "", since: Date, step: Int) async throws -> [HistoryPoint] {
        try await prepareForReading()
        return try await reader.points(app: app, process: process, since: since, step: step)
    }

    nonisolated func power(since: Date, step: Int) async throws -> [PowerPoint] {
        try await prepareForReading()
        return try await reader.power(since: since, step: step)
    }

    nonisolated func disk(since: Date, until: Date, step: Int, table: ActivityTable = .disk) async throws -> DiskReport {
        try await prepareForReading()
        return try await reader.disk(since: since, until: until, step: step, table: table)
    }

    nonisolated func ssd(_ device: String, since: Date, until: Date, step: Int) async throws -> [SSDPoint] {
        try await prepareForReading()
        return try await reader.ssd(device, since: since, until: until, step: step)
    }

    static func segmented<Point: TimelinePoint>(_ points: [Point], step: Int) -> [Point] {
        var result: [Point] = []
        for var point in points {
            if let last = result.last {
                // 允许漏一个点，避免偶尔一次读数延迟就断线。
                point.segment = last.segment + (point.date.timeIntervalSince(last.date) > Double(step) * 60 * 2.5 ? 1 : 0)
            }
            result.append(point)
        }
        return result
    }

    // MARK: 写入细节

    private func write(_ rows: [SeriesKey: MinuteUsage], minute: Int) throws {
        for (key, usage) in rows {
            let id = try seriesID(key)
            try writer.run("INSERT OR REPLACE INTO sample VALUES (?,?,?,?,?,?)",
                           [.int(id), .int(Int64(minute)), HistorySQL.kilobytes(usage.memory), HistorySQL.kilobytes(usage.peakMemory),
                            HistorySQL.millicores(usage.cores), HistorySQL.millicores(usage.peakCores)])
        }
    }

    private func writePower(_ minute: Int, _ power: PowerState) throws {
        guard power.hasBattery, let percent = power.percent else { return }
        try writer.run("INSERT OR REPLACE INTO power VALUES (?,?,?,?,?)",
                       [.int(Int64(minute)), .int(Int64(percent)), .int(power.pluggedIn ? 1 : 0),
                        HistorySQL.milliwatts(power.inputWatts), HistorySQL.milliwatts(power.loadWatts)])
    }

    private func write(_ bucket: DiskBucket, to table: ActivityTable) throws {
        let table = table.rawValue
        let stamp = HistorySQL.minute(bucket.date)
        let minute = HistorySQL.Value.int(stamp)
        // 正常退出后可能在同一分钟重新打开。每次只提交已从累加器移走的增量。
        try writer.run("""
            INSERT INTO \(table)_time VALUES (?,?) ON CONFLICT(minute) DO UPDATE SET millis = millis + excluded.millis
            """, [minute, .int(Int64((bucket.seconds * 1000).rounded()))])
        for (key, bytes) in bucket.bytes where bytes != DiskBytes() {
            // 清理每小时一次，存小时即可，避免每分钟改写进程名所在的数据页。
            let id = try writer.query("""
                INSERT INTO \(table)_source (app, process, pid, started, last_hour) VALUES (?,?,?,?,?)
                ON CONFLICT(pid, started, app, process) DO UPDATE SET last_hour = max(last_hour, excluded.last_hour) RETURNING id
                """, [.text(key.app), .text(key.name), .int(Int64(key.identity.pid)),
                      .int(Int64(bitPattern: key.identity.started)), .int(stamp / 60)]) { sqlite3_column_int64($0, 0) }[0]
            try writer.run("""
                INSERT INTO \(table)_sample VALUES (?,?,?,?) ON CONFLICT(minute, source) DO UPDATE SET
                reads = reads + excluded.reads, writes = writes + excluded.writes
                """, [minute, .int(id), .real(bytes.read), .real(bytes.written)])
        }
    }

    private func writeSSD(_ point: SSDPoint) throws {
        let millis = Int64((point.seconds * 1000).rounded())
        guard millis > 0 else { return }
        try writer.run("""
            INSERT INTO ssd_sample VALUES (?,?,?,?) ON CONFLICT(minute, device) DO UPDATE SET
            writes = writes + excluded.writes, millis = millis + excluded.millis
            """, [.int(HistorySQL.minute(point.date)), .text(point.device), .real(point.written), .int(millis)])
    }

    private func pruneIfNeeded(_ minute: Int) throws {
        guard minute - lastPrune >= 60 else { return }
        try writer.run("DELETE FROM sample WHERE series IN (SELECT id FROM series) AND minute < ?", [.int(Int64(minute - Self.keepMinutes))])
        try writer.run("DELETE FROM series WHERE id NOT IN (SELECT DISTINCT series FROM sample)")
        try writer.run("DELETE FROM power WHERE minute < ?", [.int(Int64(minute - Self.keepMinutes))])
        let cutoff = Int64(minute - 30 * 1440)
        for table in ActivityTable.allCases.map(\.rawValue) {
            try writer.run("DELETE FROM \(table)_sample WHERE minute < ?", [.int(cutoff)])
            try writer.run("DELETE FROM \(table)_time WHERE minute < ?", [.int(cutoff)])
            try writer.run("DELETE FROM \(table)_source WHERE last_hour < ?", [.int(cutoff / 60)])
        }
        try writer.run("DELETE FROM ssd_sample WHERE minute < ?", [.int(cutoff)])
        try writer.run("DELETE FROM ssd_conflict WHERE minute < ?", [.int(cutoff)])
        ids = [:]
        lastPrune = minute
    }

    private func seriesID(_ key: SeriesKey) throws -> Int64 {
        if let id = ids[key] { return id }
        let id = try writer.query("INSERT INTO series (app, process, name) VALUES (?,?,?) ON CONFLICT (app, process) DO UPDATE SET name = excluded.name RETURNING id",
                                  [.text(key.app), .text(key.process), .text(key.name)]) { sqlite3_column_int64($0, 0) }[0]
        ids[key] = id
        return id
    }

    private func open() throws {
        guard writer.database == nil else { return }
        do {
            try connect()
        } catch let failure as Failure where failure.code == SQLITE_CORRUPT || failure.code == SQLITE_NOTADB {
            // 文件损坏时留一份备份再重建，历史丢了也不能让应用一直报错。
            writer.close()
            let backup = url.appendingPathExtension("damaged")
            try? FileManager.default.removeItem(at: backup)
            try FileManager.default.moveItem(at: url, to: backup)
            for suffix in ["-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) }
            try connect()
        }
    }

    private func connect() throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try writer.open()
        do {
            // 每分钟只写一次，用 WAL 减少写盘。
            try writer.exec("PRAGMA journal_mode = WAL")
            try writer.exec("PRAGMA synchronous = NORMAL")
            // 退出最多等两秒，给在途事务和最后刷盘各留两次尝试的时间。
            try writer.exec("PRAGMA busy_timeout = 350")
            try writer.exec("CREATE TABLE IF NOT EXISTS series (id INTEGER PRIMARY KEY, app TEXT NOT NULL, process TEXT NOT NULL, name TEXT NOT NULL, UNIQUE (app, process))")
            try writer.exec("""
                CREATE TABLE IF NOT EXISTS sample (series INTEGER NOT NULL, minute INTEGER NOT NULL, memory INTEGER NOT NULL, peak_memory INTEGER NOT NULL,
                cores INTEGER NOT NULL, peak_cores INTEGER NOT NULL, PRIMARY KEY (series, minute)) WITHOUT ROWID
                """)
            // 功率存毫瓦，读不到时留空。
            try writer.exec("CREATE TABLE IF NOT EXISTS power (minute INTEGER PRIMARY KEY, percent INTEGER NOT NULL, plugged INTEGER NOT NULL, input INTEGER, load INTEGER)")
            // 仅记录有活动的进程。独立保存观测时间，区分空闲与未采样。
            for table in ActivityTable.allCases.map(\.rawValue) {
                try writer.exec("""
                    CREATE TABLE IF NOT EXISTS \(table)_time (minute INTEGER PRIMARY KEY, millis INTEGER NOT NULL);
                    CREATE TABLE IF NOT EXISTS \(table)_source (id INTEGER PRIMARY KEY, app TEXT NOT NULL, process TEXT NOT NULL,
                        pid INTEGER NOT NULL, started INTEGER NOT NULL, last_hour INTEGER NOT NULL, UNIQUE(pid, started, app, process));
                    CREATE TABLE IF NOT EXISTS \(table)_sample (minute INTEGER NOT NULL, source INTEGER NOT NULL,
                        reads INTEGER NOT NULL, writes INTEGER NOT NULL, PRIMARY KEY(minute, source)) WITHOUT ROWID;
                    """)
            }
            try writer.exec("""
                CREATE TABLE IF NOT EXISTS ssd_sample (minute INTEGER NOT NULL, device TEXT NOT NULL,
                    writes INTEGER NOT NULL, millis INTEGER NOT NULL, PRIMARY KEY(minute, device)) WITHOUT ROWID;
                CREATE TABLE IF NOT EXISTS ssd_conflict (device TEXT PRIMARY KEY, minute INTEGER NOT NULL) WITHOUT ROWID;
                """)
        } catch {
            writer.close()
            throw error
        }
    }

    private func prepareForReading() async throws {
        try open()
        try await reader.open()
    }
}

/// 只读查询走自己的连接和 executor，7 天聚合不会堵住 HistoryStore 的写入。
private actor HistoryReader {
    private let handle: SQLiteHandle

    init(url: URL) { handle = SQLiteHandle(url: url, readOnly: true) }

    deinit { handle.close() }

    func open() throws {
        guard handle.database == nil else { return }
        try handle.open()
        try handle.exec("PRAGMA query_only = ON")
        try handle.exec("PRAGMA busy_timeout = 3000")
    }

    func close() {
        handle.close()
    }

    func apps(since: Date) throws -> [HistoryApp] {
        try open()
        // 列表只聚合整个应用；进程曲线留给搜索和展开时再查，避免 7 天扫描把进程行算进去再丢掉。
        return try handle.query("""
            SELECT series.app, series.name, AVG(sample.memory), MAX(sample.peak_memory), AVG(sample.cores), MAX(sample.peak_cores), COUNT(*)
            FROM series JOIN sample ON sample.series = series.id
            WHERE series.process = '' AND sample.minute >= ?
            GROUP BY series.id
            """, [.int(HistorySQL.minute(since))]) {
            HistoryApp(id: HistorySQL.text($0, 0), name: HistorySQL.text($0, 1), memory: HistorySQL.bytes($0, 2),
                       peakMemory: HistorySQL.bytes($0, 3), cores: HistorySQL.cores($0, 4), peakCores: HistorySQL.cores($0, 5),
                       minutes: Int(sqlite3_column_int64($0, 6)))
        }
    }

    func processes(since: Date) throws -> [String: [HistoryProcess]] {
        try open()
        let rows = try handle.query("""
            SELECT series.app, series.process, AVG(sample.memory), MAX(sample.peak_memory), AVG(sample.cores), MAX(sample.peak_cores), COUNT(*)
            FROM series JOIN sample ON sample.series = series.id
            WHERE series.process != '' AND sample.minute >= ?
            GROUP BY series.id
            """, [.int(HistorySQL.minute(since))]) {
            (app: HistorySQL.text($0, 0), process: HistoryProcess(
                id: HistorySQL.text($0, 1), memory: HistorySQL.bytes($0, 2), peakMemory: HistorySQL.bytes($0, 3),
                cores: HistorySQL.cores($0, 4), peakCores: HistorySQL.cores($0, 5), minutes: Int(sqlite3_column_int64($0, 6))))
        }
        return Dictionary(grouping: rows, by: \.app).mapValues { $0.map(\.process) }
    }

    func points(app: String, process: String = "", since: Date, step: Int) throws -> [HistoryPoint] {
        try open()
        let points = try handle.query("""
            SELECT minute / ?1 * ?1 AS bucket, AVG(memory), MAX(peak_memory), AVG(cores), MAX(peak_cores)
            FROM sample JOIN series ON series.id = sample.series
            WHERE series.app = ?2 AND series.process = ?3 AND minute >= ?4 GROUP BY bucket ORDER BY bucket
            """, [.int(Int64(step)), .text(app), .text(process), .int(HistorySQL.minute(since))]) {
            HistoryPoint(date: Date(timeIntervalSince1970: Double(sqlite3_column_int64($0, 0)) * 60), memory: HistorySQL.bytes($0, 1),
                         peakMemory: HistorySQL.bytes($0, 2), cores: HistorySQL.cores($0, 3), peakCores: HistorySQL.cores($0, 4))
        }
        return HistoryStore.segmented(points, step: step)
    }

    func ssd(_ device: String, since: Date, until: Date, step: Int) throws -> [SSDPoint] {
        try open()
        let start = HistorySQL.minute(since)
        return try handle.query("""
            SELECT (minute - ?1) / ?3 AS bucket, TOTAL(writes), SUM(millis) FROM ssd_sample
            WHERE minute >= ?1 AND minute < ?2 AND device = ?4 GROUP BY bucket ORDER BY bucket
            """, [.int(start), .int(HistorySQL.minute(until)), .int(Int64(step)), .text(device)]) {
                let minute = start + sqlite3_column_int64($0, 0) * Int64(step)
                return SSDPoint(device: device, date: Date(timeIntervalSince1970: Double(minute * 60)),
                                seconds: sqlite3_column_double($0, 2) / 1000, written: sqlite3_column_double($0, 1))
            }
    }

    func disk(since: Date, until: Date, step: Int, table: ActivityTable) throws -> DiskReport {
        try open()
        let table = table.rawValue
        let start = HistorySQL.minute(since), end = HistorySQL.minute(until)
        // 聚合共用一次 WAL 快照，防止中途写入或清空导致分母与分子错位。
        try handle.exec("BEGIN")
        defer { try? handle.exec("ROLLBACK") }
        let times = try handle.query("""
            SELECT (minute - ?1) / ?3 AS bucket, SUM(millis) FROM \(table)_time
            WHERE minute >= ?1 AND minute < ?2 GROUP BY bucket ORDER BY bucket
            """, [.int(start), .int(end), .int(Int64(step))]) { (sqlite3_column_int64($0, 0), sqlite3_column_double($0, 1) / 1000) }
        var report = DiskReport(total: DiskBucket(date: since), end: until)
        // 按时间段走主键，避免 30 天的 GROUP BY 排序溢出到磁盘。
        for (index, seconds) in times where seconds > 0 {
            try Task.checkCancellation()
            let minute = start + index * Int64(step)
            let rows = try handle.query("""
                SELECT app, process, pid, started, r, w FROM (
                    SELECT source, TOTAL(reads) AS r, TOTAL(writes) AS w
                    FROM \(table)_sample WHERE minute >= ? AND minute < ? GROUP BY source
                ) JOIN \(table)_source ON \(table)_source.id = source
                """, [.int(minute), .int(min(end, minute + Int64(step)))]) {
                let identity = ProcessIdentity(pid: sqlite3_column_int($0, 2), started: UInt64(bitPattern: sqlite3_column_int64($0, 3)))
                let key = DiskProcess(app: HistorySQL.text($0, 0), name: HistorySQL.text($0, 1), identity: identity)
                return (key, DiskBytes(read: sqlite3_column_double($0, 4), written: sqlite3_column_double($0, 5)))
            }
            let bucket = DiskBucket(date: Date(timeIntervalSince1970: Double(minute * 60)),
                                    seconds: seconds, bytes: Dictionary(rows, uniquingKeysWith: +))
            report.buckets.append(bucket)
            report.total.add(bucket)
        }
        return report
    }

    func power(since: Date, step: Int) throws -> [PowerPoint] {
        try open()
        // 混合了插电与未插电的时段分别求平均，避免未插电的 0W 拉低充电器供电而误报掉电。
        let points = try handle.query("""
            SELECT minute / ?1 * ?1 AS bucket, AVG(percent), SUM(plugged), COUNT(*),
                   AVG(CASE WHEN plugged = 1 THEN input END), AVG(CASE WHEN plugged = 1 THEN load END),
                   AVG(CASE WHEN plugged = 0 THEN input END), AVG(CASE WHEN plugged = 0 THEN load END)
            FROM power WHERE minute >= ?2 GROUP BY bucket ORDER BY bucket
            """, [.int(Int64(step)), .int(HistorySQL.minute(since))]) {
            let pluggedIn = sqlite3_column_int64($0, 2) * 2 >= sqlite3_column_int64($0, 3)
            let inputWatts = pluggedIn ? HistorySQL.watts($0, 4) : HistorySQL.watts($0, 6)
            let loadWatts = pluggedIn ? HistorySQL.watts($0, 5) : HistorySQL.watts($0, 7)
            return PowerPoint(
                date: Date(timeIntervalSince1970: Double(sqlite3_column_int64($0, 0)) * 60),
                percent: sqlite3_column_double($0, 1),
                pluggedIn: pluggedIn,
                inputWatts: inputWatts,
                loadWatts: loadWatts
            )
        }
        return HistoryStore.segmented(points, step: step)
    }
}

/// 一条 SQLite 连接，语句 prepare 一次后反复 reset / clear_bindings。
private final class SQLiteHandle {
    let url: URL
    let readOnly: Bool
    var database: OpaquePointer?
    private var statements: [String: OpaquePointer] = [:]
    private(set) var prepareCount = 0

    init(url: URL, readOnly: Bool) {
        self.url = url
        self.readOnly = readOnly
    }

    deinit { close() }

    func open() throws {
        guard database == nil else { return }
        var handle: OpaquePointer?
        let flags = readOnly ? (SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX) : (SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX)
        let code = sqlite3_open_v2(url.path, &handle, flags, nil)
        database = handle
        guard code == SQLITE_OK else { throw closing() }
    }

    func close() {
        for statement in statements.values { sqlite3_finalize(statement) }
        statements.removeAll()
        if database != nil {
            sqlite3_close_v2(database)
            database = nil
        }
    }

    func exec(_ sql: String) throws {
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else { throw lastFailure() }
    }

    func run(_ sql: String, _ values: [HistorySQL.Value] = []) throws { _ = try query(sql, values) { _ in () } }

    func query<T>(_ sql: String, _ values: [HistorySQL.Value] = [], _ read: (OpaquePointer) -> T) throws -> [T] {
        let statement = try prepared(sql)
        defer {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
        }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, value) in values.enumerated() {
            let position = Int32(index + 1)
            switch value {
            case .int(let number): sqlite3_bind_int64(statement, position, number)
            case .real(let number): sqlite3_bind_double(statement, position, number)
            case .text(let text): sqlite3_bind_text(statement, position, text, -1, transient)
            case .null: sqlite3_bind_null(statement, position)
            }
        }
        var rows: [T] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: rows.append(read(statement))
            case SQLITE_DONE: return rows
            default: throw lastFailure()
            }
        }
    }

    private func prepared(_ sql: String) throws -> OpaquePointer {
        if let cached = statements[sql] {
            sqlite3_reset(cached)
            sqlite3_clear_bindings(cached)
            return cached
        }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw lastFailure() }
        statements[sql] = statement
        prepareCount += 1
        return statement
    }

    private func closing() -> HistoryStore.Failure {
        let failure = lastFailure()
        close()
        return failure
    }

    private func lastFailure() -> HistoryStore.Failure {
        HistoryStore.Failure(code: sqlite3_errcode(database), description: sqlite3_errmsg(database).map { String(cString: $0) } ?? "unknown")
    }
}

/// 内存存 KB，处理器存千分之一核。整数比小数省一半以上空间，满 7 天约 40 MB。
private enum HistorySQL {
    enum Value { case int(Int64), real(Double), text(String), null }

    static func kilobytes(_ bytes: Double) -> Value { .int(Int64((bytes / 1024).rounded())) }
    static func millicores(_ cores: Double) -> Value { .int(Int64((cores * 1000).rounded())) }
    static func bytes(_ statement: OpaquePointer, _ column: Int32) -> Double { sqlite3_column_double(statement, column) * 1024 }
    static func cores(_ statement: OpaquePointer, _ column: Int32) -> Double { sqlite3_column_double(statement, column) / 1000 }

    static func milliwatts(_ watts: Double?) -> Value { watts.map { .int(Int64(($0 * 1000).rounded())) } ?? .null }
    static func watts(_ statement: OpaquePointer, _ column: Int32) -> Double? {
        sqlite3_column_type(statement, column) == SQLITE_NULL ? nil : sqlite3_column_double(statement, column) / 1000
    }

    static func minute(_ date: Date) -> Int64 { Int64(date.timeIntervalSince1970 / 60) }

    static func text(_ statement: OpaquePointer, _ column: Int32) -> String {
        sqlite3_column_text(statement, column).map { String(cString: $0) } ?? ""
    }
}
