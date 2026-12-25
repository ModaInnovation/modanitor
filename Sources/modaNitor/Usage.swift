import Foundation

/// 应用里同名进程的合计。
struct ProcessUsage: Equatable, Sendable {
    let name: String
    let count: Int
    let memory: UInt64
    let cores: Double
}

/// 归到同一个应用名下的全部进程。
struct AppUsage: Identifiable, Equatable, Sendable {
    /// 最外层 .app 的路径，没有 .app 时是可执行文件路径。
    let id: String
    let name: String
    let bundlePath: String?
    /// 负责进程，也就是真正打开这一组的进程。
    let leaders: [ProcessReading]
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

        var members: [String: [ProcessReading]] = [:]
        var owners: [pid_t: String] = [:]
        for process in processes.values {
            let leader = processes[process.responsible] ?? process
            let key = outermostBundle(leader.path) ?? leader.path
            members[key, default: []].append(process)
            owners[process.pid] = key
        }

        let apps = members.map { key, list -> AppUsage in
            let leaders = list.filter { process in process.responsible == process.pid || processes[process.responsible] == nil }
                .sorted { $0.pid < $1.pid }
            let largest = list.max { ($0.memory, $1.pid) < ($1.memory, $0.pid) }!
            let bundle = outermostBundle(key + "/")
            let leader = leaders.first ?? largest
            return AppUsage(
                id: key,
                name: bundle.flatMap(bundleName) ?? (bundle == nil && leaders.count == 1
                    ? displayName(path: key, arguments: arguments(leader.pid)) : baseName(key)),
                bundlePath: bundle,
                leaders: leaders,
                count: list.count,
                memory: list.reduce(0) { $0 + $1.memory },
                cores: list.reduce(0) { $0 + cores($1) },
                vmMemory: list.filter { baseName($0.path) == vmExecutable }.reduce(0) { $0 + $1.memory },
                largest: largest,
                processes: Dictionary(grouping: list) { processName($0.path) }.map { name, same in
                    ProcessUsage(name: name, count: same.count, memory: same.reduce(0) { $0 + $1.memory }, cores: same.reduce(0) { $0 + cores($1) })
                },
                isSystem: isSystemPath(key),
                estimated: list.contains(where: \.estimated)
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
