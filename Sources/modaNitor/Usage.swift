import Foundation

protocol UsageReading: Identifiable where ID == String {
    var memory: UInt64 { get }
    var cores: Double { get }
}

/// 应用里同名进程的合计。
struct ProcessUsage: UsageReading, Equatable, Sendable {
    var id: String { name }
    let name: String
    let count: Int
    let memory: UInt64
    let cores: Double
}

/// 归到同一个应用名下的全部进程。
struct AppUsage: UsageReading, Equatable, Sendable {
    /// 最外层 .app 的路径，没有 .app 时是可执行文件路径。
    let id: String
    let name: String
    let bundlePath: String?
    /// 负责进程，也就是真正打开这一组的进程。
    let leaders: [ProcessReading]
    /// 无读数的负责进程只参与身份核对，不能将其子进程当成退出目标。
    var unreadableLeaders: Set<ProcessIdentity> = []
    let count: Int
    let memory: UInt64
    /// 占用的处理器核心数。
    let cores: Double
    let vmMemory: UInt64
    let largest: ProcessReading
    let processes: [ProcessUsage]
    let isSystem: Bool
    let estimated: Bool
}

struct UsageSort: Equatable {
    let byCPU: Bool
    /// 空值表示按上次选择的指标从高到低显示，尚未显式点选表头。
    var ascending: Bool?

    func next(byCPU: Bool) -> Self {
        guard self.byCPU == byCPU, let ascending else { return Self(byCPU: byCPU, ascending: false) }
        return ascending ? Self(byCPU: false) : Self(byCPU: byCPU, ascending: true)
    }

    func precedes<Row: UsageReading>(_ a: Row, _ b: Row) -> Bool {
        if byCPU, a.cores != b.cores {
            return ascending == true ? a.cores < b.cores : a.cores > b.cores
        }
        if !byCPU, a.memory != b.memory {
            return ascending == true ? a.memory < b.memory : a.memory > b.memory
        }
        // 同值时优先显示另一项占用较高的行，刷新后相同读数保持稳定。
        if a.memory != b.memory { return a.memory > b.memory }
        if a.cores != b.cores { return a.cores > b.cores }
        return a.id < b.id
    }

    func share(of app: AppUsage, in sorted: [AppUsage]) -> Double {
        guard let peak = ascending == true ? sorted.last : sorted.first else { return 0 }
        if byCPU { return app.cores / max(peak.cores, 0.01) }
        return Double(app.memory) / Double(max(peak.memory, 1))
    }
}

enum ThermalLevel: Int, Equatable, Sendable {
    case nominal, fair, serious, critical

    init(_ state: ProcessInfo.ThermalState) {
        switch state {
        case .nominal: self = .nominal
        case .fair: self = .fair
        case .serious: self = .serious
        case .critical: self = .critical
        @unknown default: self = .nominal
        }
    }
}

struct Snapshot: Sendable {
    let apps: [AppUsage]
    let ownerByPID: [pid_t: String]
    /// 整机处理器忙碌比例，0 到 1。
    let busy: Double
    let pressure: MemoryPressure
    let swapUsed: UInt64
    let memoryUsed: UInt64
    let totalMemory: UInt64
    let coreCount: Int
    let blockers: [SleepBlocker]
    let power: PowerState
    let hot: Bool
    let thermal: ThermalLevel
    let processesByPID: [pid_t: ProcessReading]

    init(
        apps: [AppUsage],
        ownerByPID: [pid_t: String],
        busy: Double,
        pressure: MemoryPressure,
        swapUsed: UInt64,
        totalMemory: UInt64,
        coreCount: Int,
        blockers: [SleepBlocker],
        power: PowerState,
        hot: Bool,
        processesByPID: [pid_t: ProcessReading] = [:],
        memoryUsed: UInt64 = 0,
        thermal: ThermalLevel? = nil
    ) {
        self.apps = apps
        self.ownerByPID = ownerByPID
        self.busy = busy
        self.pressure = pressure
        self.swapUsed = swapUsed
        self.memoryUsed = memoryUsed
        self.totalMemory = totalMemory
        self.coreCount = coreCount
        self.blockers = blockers
        self.power = power
        self.hot = hot
        self.thermal = thermal ?? (hot ? .serious : .nominal)
        self.processesByPID = processesByPID
    }
}

enum Usage {
    static let vmExecutable = "com.apple.Virtualization.VirtualMachine"

    /// `/A.app/Contents/B.app/x` 归到最外层的 A.app。
    static func outermostBundle(_ path: String) -> String? {
        guard let range = path.range(of: ".app/") else { return nil }
        return String(path[..<range.lowerBound]) + ".app"
    }

    static func isSystemPath(_ path: String) -> Bool {
        // /System 下的「应用程序」目录（Safari、日历等）是普通应用，可以退出。
        if path.contains("/Applications/") { return false }
        return ["/System/", "/usr/libexec/", "/usr/sbin/", "/sbin/", "/Library/Apple/"].contains { path.hasPrefix($0) }
            || !path.hasPrefix("/")
    }

    static func baseName(_ path: String) -> String {
        let last = path.split(separator: "/").last.map(String.init) ?? path
        return last.hasSuffix(".app") ? String(last.dropLast(4)) : last
    }

    /// 按应用名或进程名搜索，返回名称命中的进程；整个应用都不符合时返回 nil。
    static func search<Process>(_ query: String, name: String, id: String, processes: [Process], processName: (Process) -> String) -> [Process]? {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return [] }
        // 应用名可能是翻译过的，「微信」也要能用 WeChat 搜到。
        let appMatches = name.localizedStandardContains(query) || baseName(id).localizedStandardContains(query)
        let hits = processes.filter { processName($0).localizedStandardContains(query) }
        if hits.isEmpty { return appMatches ? [] : nil }
        // 只有一种进程时和应用那一行数值相同，不重复列出。
        return appMatches && processes.count == 1 ? [] : hits
    }

    static func processName(_ path: String) -> String {
        let name = baseName(path)
        return name == vmExecutable ? "VirtualMachine" : name
    }

    static func isInterpreter(_ path: String) -> Bool {
        let name = baseName(path)
        let interpreters = ["bash", "zsh", "sh", "node", "bun", "ruby", "perl"]
        return interpreters.contains(name) || name.lowercased().hasPrefix("python")
    }

    /// 解释器执行的脚本显示脚本名。
    static func displayName(path: String, arguments: @autoclosure () -> [String]) -> String {
        let name = baseName(path)
        guard isInterpreter(path) else { return name }
        guard let script = arguments().dropFirst().first(where: { !$0.hasPrefix("-") }), script.contains("/") || script.contains(".") else { return name }
        return baseName(script)
    }

    static func group(
        _ current: RawSample,
        since previous: RawSample?,
        arguments: (pid_t) -> [String] = Sampler.arguments,
        bundleName: (String) -> String? = { _ in nil }
    ) -> (apps: [AppUsage], ownerByPID: [pid_t: String]) {
        let processes = current.processes
        let elapsed = previous.map { current.uptimeNanos > $0.uptimeNanos ? Double(current.uptimeNanos - $0.uptimeNanos) : 0 } ?? 0

        func cores(_ process: ProcessReading) -> Double {
            if process.source == .ps {
                if let steady = process.cachedCores { return steady }
                guard let before = previous?.processes[process.pid],
                      before.started == process.started,
                      before.source == .ps,
                      process.cpuNanos > before.cpuNanos else { return 0 }
                let currentEst = current.estimatedUptimeNanos ?? current.uptimeNanos
                let previousEst = previous?.estimatedUptimeNanos ?? previous?.uptimeNanos ?? 0
                let delta = currentEst > previousEst ? Double(currentEst - previousEst) : 0
                return delta > 0 ? Double(process.cpuNanos - before.cpuNanos) / delta : 0
            }
            guard elapsed > 0,
                  let before = previous?.processes[process.pid],
                  before.started == process.started,
                  before.source == process.source,
                  process.cpuNanos > before.cpuNanos else { return 0 }
            return Double(process.cpuNanos - before.cpuNanos) / elapsed
        }

        var coresByPID: [pid_t: Double] = [:]
        coresByPID.reserveCapacity(processes.count)
        var members: [String: [ProcessReading]] = [:]
        var owners: [pid_t: String] = [:]
        for process in processes.values {
            coresByPID[process.pid] = cores(process)
            let path = processes[process.responsible]?.path ?? current.unreadableOwners[process.pid]?.path ?? process.path
            let key = outermostBundle(path) ?? path
            members[key, default: []].append(process)
            owners[process.pid] = key
        }

        let apps = members.map { key, list -> AppUsage in
            var leaders: [ProcessReading] = []
            var unreadableLeaders: Set<ProcessIdentity> = []
            var largest = list[0]
            var memory: UInt64 = 0
            var coresTotal = 0.0
            var vmMemory: UInt64 = 0
            var estimated = false
            var buckets: [String: (count: Int, memory: UInt64, cores: Double)] = [:]
            for process in list {
                let processCores = coresByPID[process.pid] ?? 0
                memory += process.memory
                coresTotal += processCores
                if baseName(process.path) == vmExecutable { vmMemory += process.memory }
                if process.estimated { estimated = true }
                if (process.memory, process.pid) > (largest.memory, largest.pid) { largest = process }
                if let owner = current.unreadableOwners[process.pid] {
                    unreadableLeaders.insert(owner.identity)
                } else if process.responsible == process.pid || processes[process.responsible] == nil {
                    leaders.append(process)
                }
                let name = processName(process.path)
                var bucket = buckets[name] ?? (0, 0, 0)
                bucket.count += 1
                bucket.memory += process.memory
                bucket.cores += processCores
                buckets[name] = bucket
            }
            leaders.sort { $0.pid < $1.pid }
            let bundle = outermostBundle(key + "/")
            // 脚本名要读 KERN_PROCARGS2，留给展开详情时的 Usage.chain，避免每 tick 扫一遍命令行。
            return AppUsage(
                id: key,
                name: bundle.flatMap(bundleName) ?? baseName(key),
                bundlePath: bundle,
                leaders: leaders,
                unreadableLeaders: unreadableLeaders,
                count: list.count,
                memory: memory,
                cores: coresTotal,
                vmMemory: vmMemory,
                largest: largest,
                processes: buckets.map { name, bucket in
                    ProcessUsage(name: name, count: bucket.count, memory: bucket.memory, cores: bucket.cores)
                },
                isSystem: isSystemPath(key),
                estimated: estimated
            )
        }
        return (apps, owners)
    }

    static func chain(
        for app: AppUsage,
        in processes: [pid_t: ProcessReading],
        arguments: (pid_t) -> [String] = Sampler.arguments
    ) -> [String] {
        chain(from: processes[app.largest.responsible] ?? app.largest, to: app.largest, in: processes, arguments: arguments)
    }

    static func chain(
        from leader: ProcessReading, to largest: ProcessReading,
        in processes: [pid_t: ProcessReading], arguments: (pid_t) -> [String]
    ) -> [String] {
        var names: [String] = []
        var next: ProcessReading? = leader
        var seen: Set<pid_t> = []
        // pid 1 是 launchd，所有进程最终都归它，写出来没有意义。
        while let process = next, process.pid > 1, seen.insert(process.pid).inserted, names.count < 4 {
            names.insert(displayName(path: process.path, arguments: arguments(process.pid)), at: 0)
            next = processes[process.ppid]
        }
        if largest.pid != leader.pid {
            names.append(processName(largest.path))
        }
        return names.reduce(into: []) { if $0.last != $1 { $0.append($1) } }
    }

    static func busyFraction(_ current: RawSample, since previous: RawSample?) -> Double {
        guard let previous, current.hostTicks.total > previous.hostTicks.total,
              current.hostTicks.busy >= previous.hostTicks.busy else { return 0 }
        return Double(current.hostTicks.busy - previous.hostTicks.busy) / Double(current.hostTicks.total - previous.hostTicks.total)
    }
}
