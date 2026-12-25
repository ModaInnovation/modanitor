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
    case hour, day, week

    var seconds: TimeInterval { [.hour: 3600, .day: 86400, .week: 7 * 86400][self]! }
    /// 每个点合并多少分钟，让三种范围都在 60 到 340 个点之间。
    var step: Int { [.hour: 1, .day: 5, .week: 30][self]! }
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

/// 历史数据只存在本机，保留 7 天。
actor HistoryStore {
    struct Failure: Error, CustomStringConvertible {
        let code: Int32
        let description: String
    }

    static let keepMinutes = 7 * 1440
    private let url: URL
    private var database: OpaquePointer?
    private var ids: [SeriesKey: Int64] = [:]
    private var lastPrune = 0

    init(url: URL) { self.url = url }

    deinit { sqlite3_close_v2(database) }

    // MARK: 写入

    func save(_ minute: Int, _ rows: [SeriesKey: MinuteUsage]) throws {
        try open()
        try run("BEGIN IMMEDIATE")
        do {
            for (key, usage) in rows {
                let id = try seriesID(key)
                try run("INSERT OR REPLACE INTO sample VALUES (?,?,?,?,?,?)",
                        [.int(id), .int(Int64(minute)), Self.kilobytes(usage.memory), Self.kilobytes(usage.peakMemory),
                         Self.millicores(usage.cores), Self.millicores(usage.peakCores)])
            }
            if minute - lastPrune >= 60 {
                try run("DELETE FROM sample WHERE series IN (SELECT id FROM series) AND minute < ?", [.int(Int64(minute - Self.keepMinutes))])
                try run("DELETE FROM series WHERE id NOT IN (SELECT DISTINCT series FROM sample)")
                try run("DELETE FROM power WHERE minute < ?", [.int(Int64(minute - Self.keepMinutes))])
                ids = [:]
                lastPrune = minute
            }
            try run("COMMIT")
        } catch {
            ids = [:]
            try? run("ROLLBACK")
            throw error
        }
    }

    func savePower(_ minute: Int, _ power: PowerState) throws {
        guard power.hasBattery, let percent = power.percent else { return }
        try open()
        try run("INSERT OR REPLACE INTO power VALUES (?,?,?,?,?)",
                [.int(Int64(minute)), .int(Int64(percent)), .int(power.pluggedIn ? 1 : 0), Self.milliwatts(power.inputWatts), Self.milliwatts(power.loadWatts)])
    }

    func clear() throws {
        try open()
        ids = [:]
        try run("DELETE FROM sample")
        try run("DELETE FROM series")
        try run("DELETE FROM power")
        try run("VACUUM")
    }

    // MARK: 查询

    func apps(since: Date) throws -> [HistoryApp] {
        try open()
        let rows = try query("""
            SELECT series.app, series.name, series.process, AVG(memory), MAX(peak_memory), AVG(cores), MAX(peak_cores), COUNT(*)
            FROM sample JOIN series ON series.id = sample.series
            WHERE minute >= ? GROUP BY series.id
            """, [.int(Self.minute(since))]) {
            (app: Self.text($0, 0), name: Self.text($0, 1), usage: HistoryProcess(
                id: Self.text($0, 2), memory: Self.bytes($0, 3), peakMemory: Self.bytes($0, 4),
                cores: Self.cores($0, 5), peakCores: Self.cores($0, 6), minutes: Int(sqlite3_column_int64($0, 7))))
        }
        let processes = Dictionary(grouping: rows.filter { !$0.usage.id.isEmpty }, by: \.app)
        return rows.filter(\.usage.id.isEmpty).map { app, name, total in
            HistoryApp(id: app, name: name, memory: total.memory, peakMemory: total.peakMemory, cores: total.cores, peakCores: total.peakCores,
                       minutes: total.minutes, processes: processes[app]?.map(\.usage) ?? [])
        }
    }

    func points(app: String, process: String = "", since: Date, step: Int) throws -> [HistoryPoint] {
        try open()
        let points = try query("""
            SELECT minute / ?1 * ?1 AS bucket, AVG(memory), MAX(peak_memory), AVG(cores), MAX(peak_cores)
            FROM sample JOIN series ON series.id = sample.series
            WHERE series.app = ?2 AND series.process = ?3 AND minute >= ?4 GROUP BY bucket ORDER BY bucket
            """, [.int(Int64(step)), .text(app), .text(process), .int(Self.minute(since))]) {
            HistoryPoint(date: Date(timeIntervalSince1970: Double(sqlite3_column_int64($0, 0)) * 60), memory: Self.bytes($0, 1),
                         peakMemory: Self.bytes($0, 2), cores: Self.cores($0, 3), peakCores: Self.cores($0, 4))
        }
        return Self.segmented(points, step: step)
    }

    func power(since: Date, step: Int) throws -> [PowerPoint] {
        try open()
        // 混合了插电与未插电的时段分别求平均，避免未插电的 0W 拉低充电器供电而误报掉电。
        let points = try query("""
            SELECT minute / ?1 * ?1 AS bucket, AVG(percent), SUM(plugged), COUNT(*),
                   AVG(CASE WHEN plugged = 1 THEN input END), AVG(CASE WHEN plugged = 1 THEN load END),
                   AVG(CASE WHEN plugged = 0 THEN input END), AVG(CASE WHEN plugged = 0 THEN load END)
            FROM power WHERE minute >= ?2 GROUP BY bucket ORDER BY bucket
            """, [.int(Int64(step)), .int(Self.minute(since))]) {
            let pluggedIn = sqlite3_column_int64($0, 2) * 2 >= sqlite3_column_int64($0, 3)
            let inputWatts = pluggedIn ? Self.watts($0, 4) : Self.watts($0, 6)
            let loadWatts = pluggedIn ? Self.watts($0, 5) : Self.watts($0, 7)
            return PowerPoint(
                date: Date(timeIntervalSince1970: Double(sqlite3_column_int64($0, 0)) * 60),
                percent: sqlite3_column_double($0, 1),
                pluggedIn: pluggedIn,
                inputWatts: inputWatts,
                loadWatts: loadWatts
            )
        }
        return Self.segmented(points, step: step)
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

    // MARK: SQLite

    // 内存存 KB，处理器存千分之一核。整数比小数省一半以上空间，满 7 天约 40 MB。
    private static func kilobytes(_ bytes: Double) -> Value { .int(Int64((bytes / 1024).rounded())) }
    private static func millicores(_ cores: Double) -> Value { .int(Int64((cores * 1000).rounded())) }
    private static func bytes(_ statement: OpaquePointer, _ column: Int32) -> Double { sqlite3_column_double(statement, column) * 1024 }
    private static func cores(_ statement: OpaquePointer, _ column: Int32) -> Double { sqlite3_column_double(statement, column) / 1000 }

    private static func milliwatts(_ watts: Double?) -> Value { watts.map { .int(Int64(($0 * 1000).rounded())) } ?? .null }
    private static func watts(_ statement: OpaquePointer, _ column: Int32) -> Double? {
        sqlite3_column_type(statement, column) == SQLITE_NULL ? nil : sqlite3_column_double(statement, column) / 1000
    }

    private enum Value { case int(Int64), text(String), null }

    private static func minute(_ date: Date) -> Int64 { Int64(date.timeIntervalSince1970 / 60) }

    private static func text(_ statement: OpaquePointer, _ column: Int32) -> String {
        sqlite3_column_text(statement, column).map { String(cString: $0) } ?? ""
    }

    private func open() throws {
        guard database == nil else { return }
        do {
            try connect()
        } catch let failure as Failure where failure.code == SQLITE_CORRUPT || failure.code == SQLITE_NOTADB {
            // 文件损坏时留一份备份再重建，历史丢了也不能让应用一直报错。
            let backup = url.appendingPathExtension("damaged")
            try? FileManager.default.removeItem(at: backup)
            try FileManager.default.moveItem(at: url, to: backup)
            for suffix in ["-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) }
            try connect()
        }
    }

    private func connect() throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard sqlite3_open(url.path, &database) == SQLITE_OK else { throw closing() }
        do {
            // 每分钟只写一次，用 WAL 减少写盘。
            try run("PRAGMA journal_mode = WAL")
            try run("PRAGMA synchronous = NORMAL")
            try run("CREATE TABLE IF NOT EXISTS series (id INTEGER PRIMARY KEY, app TEXT NOT NULL, process TEXT NOT NULL, name TEXT NOT NULL, UNIQUE (app, process))")
            try run("""
                CREATE TABLE IF NOT EXISTS sample (series INTEGER NOT NULL, minute INTEGER NOT NULL, memory INTEGER NOT NULL, peak_memory INTEGER NOT NULL,
                cores INTEGER NOT NULL, peak_cores INTEGER NOT NULL, PRIMARY KEY (series, minute)) WITHOUT ROWID
                """)
            // 功率存毫瓦，读不到时留空。
            try run("CREATE TABLE IF NOT EXISTS power (minute INTEGER PRIMARY KEY, percent INTEGER NOT NULL, plugged INTEGER NOT NULL, input INTEGER, load INTEGER)")
        } catch {
            sqlite3_close_v2(database)
            database = nil
            throw error
        }
    }

    private func closing() -> Failure {
        let failure = lastFailure()
        sqlite3_close_v2(database)
        database = nil
        return failure
    }

    private func lastFailure() -> Failure {
        Failure(code: sqlite3_errcode(database), description: sqlite3_errmsg(database).map { String(cString: $0) } ?? "unknown")
    }

    private func seriesID(_ key: SeriesKey) throws -> Int64 {
        if let id = ids[key] { return id }
        let id = try query("INSERT INTO series (app, process, name) VALUES (?,?,?) ON CONFLICT (app, process) DO UPDATE SET name = excluded.name RETURNING id",
                           [.text(key.app), .text(key.process), .text(key.name)]) { sqlite3_column_int64($0, 0) }[0]
        ids[key] = id
        return id
    }

    private func run(_ sql: String, _ values: [Value] = []) throws { _ = try query(sql, values) { _ in () } }

    private func query<T>(_ sql: String, _ values: [Value] = [], _ read: (OpaquePointer) -> T) throws -> [T] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw lastFailure() }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, value) in values.enumerated() {
            let position = Int32(index + 1)
            switch value {
            case .int(let number): sqlite3_bind_int64(statement, position, number)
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
}
