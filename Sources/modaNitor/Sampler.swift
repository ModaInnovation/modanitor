import Darwin
import Foundation
import os

struct ProcessIdentity: Hashable, Sendable {
    let pid: pid_t
    let started: UInt64
}

struct PathCacheKey: Hashable, Sendable {
    let pid: pid_t
    let started: UInt64
    let name: String
}

enum ReadingSource: Equatable, Sendable {
    case exact, taskInfo, ps
}

struct PSCachedReading: Equatable, Sendable {
    let cpuNanos: UInt64
    let memory: UInt64
    let cores: Double?
}

struct PSCache: Equatable, Sendable {
    let readings: [ProcessIdentity: PSCachedReading]
    let uptimeNanos: UInt64
    let refreshedAt: Date
}

struct ProcessTableEntry: Equatable, Sendable {
    let pid: pid_t
    let ppid: pid_t
    let uid: uid_t
    let started: UInt64
    let name: String
}

/// 单个进程在某一刻的原始读数。
struct ProcessReading: Equatable, Sendable {
    let pid: pid_t
    let ppid: pid_t
    let uid: uid_t
    /// 启动时间（微秒），和 pid 一起唯一标识进程，防止 pid 被复用后认错。
    let started: UInt64
    let path: String
    /// 真正打开它的进程；取不到时等于自己。
    let responsible: pid_t
    let cpuNanos: UInt64
    let memory: UInt64
    let source: ReadingSource
    let cachedCores: Double?
    let disk: DiskCounters?
    /// 其他用户的进程读不到精确占用，用系统回退或 ps 的常驻内存估计。
    var estimated: Bool { source != .exact }

    init(
        pid: pid_t,
        ppid: pid_t,
        uid: uid_t,
        started: UInt64,
        path: String,
        responsible: pid_t,
        cpuNanos: UInt64,
        memory: UInt64,
        estimated: Bool = false,
        source: ReadingSource? = nil,
        cachedCores: Double? = nil,
        disk: DiskCounters? = nil
    ) {
        self.pid = pid
        self.ppid = ppid
        self.uid = uid
        self.started = started
        self.path = path
        self.responsible = responsible
        self.cpuNanos = cpuNanos
        self.memory = memory
        self.source = source ?? (estimated ? .ps : .exact)
        self.cachedCores = cachedCores
        self.disk = disk
    }
}

struct RawSample: Sendable {
    /// 不含睡眠时间的单调时钟，和进程 CPU 时间口径一致。
    let uptimeNanos: UInt64
    let processes: [pid_t: ProcessReading]
    let hostTicks: (busy: UInt64, total: UInt64)
    let pressure: MemoryPressure
    let swapUsed: UInt64
    let memoryUsed: UInt64
    let estimatedUptimeNanos: UInt64?
    var ssds: [SSDDevice]?
    /// 仍在进程表中但本拍未读到数据，避免将漏采误判为退出。
    var unreadable: Set<ProcessIdentity> = []
    /// 按子进程 PID 保存本拍仍可核实的负责进程，不补造资源读数。
    var unreadableOwners: [pid_t: (identity: ProcessIdentity, path: String)] = [:]

    init(
        uptimeNanos: UInt64,
        processes: [pid_t: ProcessReading],
        hostTicks: (busy: UInt64, total: UInt64),
        pressure: MemoryPressure,
        swapUsed: UInt64,
        memoryUsed: UInt64 = 0,
        estimatedUptimeNanos: UInt64? = nil
    ) {
        self.uptimeNanos = uptimeNanos
        self.processes = processes
        self.hostTicks = hostTicks
        self.pressure = pressure
        self.swapUsed = swapUsed
        self.memoryUsed = memoryUsed
        self.estimatedUptimeNanos = estimatedUptimeNanos
    }
}

enum MemoryPressure: Int32, Sendable {
    case normal = 1, warning = 2, critical = 4
}

enum Sampler {
    typealias ExactUsage = (cpu: UInt64, memory: UInt64, disk: DiskCounters)

    final class PathCache: @unchecked Sendable {
        private let storage = OSAllocatedUnfairLock<[PathCacheKey: String?]>(initialState: [:])

        var count: Int {
            storage.withLock(\.count)
        }

        func path(for pid: pid_t, started: UInt64, name: String, resolve: (pid_t) -> String?) -> String? {
            let key = PathCacheKey(pid: pid, started: started, name: name)
            if let cached = storage.withLock({ $0[key] }) {
                return cached
            }
            let resolved = resolve(pid)
            storage.withLock { $0[key] = resolved }
            return resolved
        }

        func prune(keeping alive: Set<PathCacheKey>) {
            storage.withLock { cache in
                // 同一拍内共享解析失败的结果，下一拍重试。
                cache = cache.filter { $0.value != nil && alive.contains($0.key) }
            }
        }

        func clear() {
            storage.withLock { $0.removeAll() }
        }
    }

    static let pathCache = PathCache()

    // 苹果未公开的接口，活动监视器也用它判断进程归属。系统移除后自动退回到「进程归自己」。
    private static let responsiblePID: (@convention(c) (pid_t) -> pid_t)? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid") else { return nil }
        return unsafeBitCast(symbol, to: (@convention(c) (pid_t) -> pid_t).self)
    }()

    private static let timebase: Double = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return Double(info.numer) / Double(info.denom)
    }()

    private static let pageSize: UInt64 = UInt64(sysctlValue("hw.pagesize") as UInt32? ?? 16384)

    static func take(
        includeEstimated: Bool = false,
        psCache: PSCache? = nil
    ) -> RawSample {
        let table = processTable()
        var sample = take(
            includeEstimated: includeEstimated,
            psCache: psCache,
            myUID: getuid(),
            table: table,
            exactUsage: exactUsage,
            taskInfoUsage: taskInfoUsage,
            estimatedUsage: estimatedUsage,
            executablePath: { executablePath($0, started: $1, name: $2) },
            responsible: responsible,
            uptimeNanos: { DispatchTime.now().uptimeNanoseconds },
            hostTicks: hostTicks,
            pressure: MemoryPressure(rawValue: sysctlValue("kern.memorystatus_vm_pressure_level") ?? 1) ?? .normal,
            swapUsed: (sysctlValue("vm.swapusage") as xsw_usage?)?.xsu_used ?? 0,
            memoryUsed: memoryUsed()
        )
        sample.ssds = SSDDevice.sample()
        pathCache.prune(keeping: Set(table.map { PathCacheKey(pid: $0.pid, started: $0.started, name: $0.name) }))
        return sample
    }

    static func take(
        includeEstimated: Bool = false,
        psCache: PSCache? = nil,
        myUID: uid_t,
        table: [ProcessTableEntry],
        exactUsage: (pid_t) -> ExactUsage?,
        taskInfoUsage: (pid_t) -> (cpu: UInt64, memory: UInt64)?,
        estimatedUsage: () -> [pid_t: (cpu: UInt64, memory: UInt64)],
        executablePath: (pid_t, UInt64, String) -> String?,
        responsible: (pid_t) -> pid_t,
        uptimeNanos: () -> UInt64,
        hostTicks: () -> (busy: UInt64, total: UInt64),
        pressure: MemoryPressure,
        swapUsed: UInt64,
        memoryUsed: UInt64 = 0
    ) -> RawSample {
        var exact: [pid_t: ExactUsage] = [:]
        var taskFallback: [pid_t: (cpu: UInt64, memory: UInt64)] = [:]
        var needsEstimate = false
        for entry in table {
            if entry.uid == myUID || myUID == 0 {
                if let reading = exactUsage(entry.pid) {
                    exact[entry.pid] = reading
                } else if let reading = taskInfoUsage(entry.pid) {
                    taskFallback[entry.pid] = reading
                } else {
                    needsEstimate = true
                }
            } else {
                needsEstimate = true
            }
        }
        let ranPS = includeEstimated && needsEstimate
        let psFallback = ranPS ? estimatedUsage() : [:]
        let sampledUptime = uptimeNanos()
        let sampledHostTicks = hostTicks()
        var processes: [pid_t: ProcessReading] = [:]
        var unreadable: [pid_t: ProcessTableEntry] = [:]
        for entry in table {
            let identity = ProcessIdentity(pid: entry.pid, started: entry.started)
            let reading: (cpu: UInt64, memory: UInt64)
            let source: ReadingSource
            let cachedCores: Double?
            if let value = exact[entry.pid] {
                reading = (value.cpu, value.memory)
                source = .exact
                cachedCores = nil
            } else if let value = taskFallback[entry.pid] {
                reading = value
                source = .taskInfo
                cachedCores = nil
            } else if let value = psFallback[entry.pid] {
                reading = value
                source = .ps
                if let prev = psCache?.readings[identity],
                   let prevUptime = psCache?.uptimeNanos,
                   sampledUptime > prevUptime {
                    cachedCores = value.cpu > prev.cpuNanos
                        ? Double(value.cpu - prev.cpuNanos) / Double(sampledUptime - prevUptime)
                        : 0
                } else {
                    cachedCores = nil
                }
            } else if !ranPS, let cached = psCache?.readings[identity] {
                reading = (cached.cpuNanos, cached.memory)
                source = .ps
                cachedCores = cached.cores
            } else {
                if entry.uid == myUID || myUID == 0 { unreadable[entry.pid] = entry }
                continue
            }
            let owner = responsible(entry.pid)
            processes[entry.pid] = ProcessReading(
                pid: entry.pid, ppid: entry.ppid, uid: entry.uid, started: entry.started,
                path: executablePath(entry.pid, entry.started, entry.name) ?? entry.name,
                responsible: owner > 0 ? owner : entry.pid,
                cpuNanos: reading.cpu, memory: reading.memory,
                source: source, cachedCores: cachedCores, disk: exact[entry.pid]?.disk
            )
        }
        let sampleEstimatedUptime = ranPS ? sampledUptime : psCache?.uptimeNanos
        var sample = RawSample(
            uptimeNanos: sampledUptime,
            processes: processes,
            hostTicks: sampledHostTicks,
            pressure: pressure,
            swapUsed: swapUsed,
            memoryUsed: memoryUsed,
            estimatedUptimeNanos: sampleEstimatedUptime
        )
        if !unreadable.isEmpty {
            sample.unreadable = Set(unreadable.values.map { ProcessIdentity(pid: $0.pid, started: $0.started) })
            for child in processes.values {
                guard let owner = unreadable[child.responsible], owner.uid == child.uid,
                      owner.started > 0, owner.started <= child.started else { continue }
                // 沿用按 PID、启动时间和名称查找的路径缓存，负责关系以本拍为准。
                let identity = ProcessIdentity(pid: owner.pid, started: owner.started)
                let path = executablePath(owner.pid, owner.started, owner.name) ?? owner.name
                sample.unreadableOwners[child.pid] = (identity, path)
            }
        }
        return sample
    }

    /// 当前仍是同一个进程才返回 true。退出进程前必须复查。
    static func isAlive(_ pid: pid_t, started: UInt64) -> Bool {
        isAlive(pid, started: started, uid: nil)
    }

    static func isAlive(_ pid: pid_t, started: UInt64, uid: uid_t?) -> Bool {
        var mib = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return false }
        if let uid, info.kp_eproc.e_ucred.cr_uid != uid || info.kp_proc.p_stat == SZOMB { return false }
        return startTime(info) == started
    }

    // MARK: - 系统读数

    private static func startTime(_ info: kinfo_proc) -> UInt64 {
        let time = info.kp_proc.p_un.__p_starttime
        return UInt64(time.tv_sec) * 1_000_000 + UInt64(time.tv_usec)
    }

    private static func processTable() -> [ProcessTableEntry] {
        var mib = [CTL_KERN, KERN_PROC, KERN_PROC_ALL]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0 else { return [] }
        // 两次调用之间可能有新进程，多留一点空间。
        size += 64 * MemoryLayout<kinfo_proc>.stride
        var list = [kinfo_proc](repeating: kinfo_proc(), count: size / MemoryLayout<kinfo_proc>.stride)
        guard sysctl(&mib, 3, &list, &size, nil, 0) == 0 else { return [] }
        return list.prefix(size / MemoryLayout<kinfo_proc>.stride).compactMap { info in
            guard info.kp_proc.p_pid > 0 else { return nil }
            let name = withUnsafeBytes(of: info.kp_proc.p_comm) { bytes in
                String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
            }
            return ProcessTableEntry(
                pid: info.kp_proc.p_pid,
                ppid: info.kp_eproc.e_ppid,
                uid: info.kp_eproc.e_ucred.cr_uid,
                started: startTime(info),
                name: name
            )
        }
    }

    private static func exactUsage(_ pid: pid_t) -> ExactUsage? {
        var info = rusage_info_v4()
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        guard status == 0 else { return nil }
        // 逻辑写入包含被缓存合并的重复覆盖。磁盘读取不含直接命中缓存的数据。
        let disk = DiskCounters(read: info.ri_diskio_bytesread, written: info.ri_logical_writes)
        return (UInt64(Double(info.ri_user_time + info.ri_system_time) * timebase), info.ri_phys_footprint, disk)
    }

    private static func taskInfoUsage(_ pid: pid_t) -> (cpu: UInt64, memory: UInt64)? {
        var info = proc_taskinfo()
        let expected = Int32(MemoryLayout<proc_taskinfo>.stride)
        let size = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, expected)
        guard size == expected else { return nil }
        return (UInt64(Double(info.pti_total_user + info.pti_total_system) * timebase), info.pti_resident_size)
    }

    private static func estimatedUsage() -> [pid_t: (cpu: UInt64, memory: UInt64)] {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/ps")
        task.arguments = ["-axo", "pid=,rss=,time="]
        task.environment = ["LC_ALL": "C"]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        guard (try? task.run()) != nil else { return [:] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        return parsePS(String(decoding: data, as: UTF8.self))
    }

    static func parsePS(_ text: String) -> [pid_t: (cpu: UInt64, memory: UInt64)] {
        var result: [pid_t: (cpu: UInt64, memory: UInt64)] = [:]
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: " ", omittingEmptySubsequences: true)
            guard parts.count == 3, let pid = pid_t(parts[0]), let rss = UInt64(parts[1]) else { continue }
            let seconds = parts[2].split(separator: ":").reduce(0.0) { $0 * 60 + (Double($1) ?? 0) }
            result[pid] = (UInt64(seconds * 1e9), rss * 1024)
        }
        return result
    }

    static func executablePath(_ pid: pid_t, started: UInt64, name: String) -> String? {
        pathCache.path(for: pid, started: started, name: name, resolve: executablePath)
    }

    /// 真正打开它的进程，查不到时是它自己。
    static func responsible(_ pid: pid_t) -> pid_t {
        guard let owner = responsiblePID?(pid), owner > 0 else { return pid }
        return owner
    }

    static func executablePath(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4096)
        return proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 ? String(cString: buffer) : nil
    }

    /// 脚本由解释器执行，进程名只会显示 bash；读参数才能知道是哪个脚本。只能读自己用户的进程。
    static func arguments(_ pid: pid_t) -> [String] {
        var mib = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return [] }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > 4 else { return [] }
        let count = buffer.withUnsafeBytes { Int($0.loadUnaligned(as: Int32.self)) }
        let body = buffer[4..<size]
        guard let pathEnd = body.firstIndex(of: 0), let start = body[pathEnd...].firstIndex(where: { $0 != 0 }) else { return [] }
        return body[start...].split(separator: 0, maxSplits: max(count, 0), omittingEmptySubsequences: false)
            .prefix(max(count, 0)).map { String(decoding: $0, as: UTF8.self) }
    }

    private static func hostTicks() -> (busy: UInt64, total: UInt64) {
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.stride / MemoryLayout<integer_t>.stride)
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard status == KERN_SUCCESS else { return (0, 0) }
        let (user, system, idle, nice) = info.cpu_ticks
        let busy = UInt64(user) + UInt64(system) + UInt64(nice)
        return (busy, busy + UInt64(idle))
    }

    private static func memoryUsed() -> UInt64 {
        var info = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.stride / MemoryLayout<integer_t>.stride)
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        guard status == KERN_SUCCESS else { return 0 }
        let anonymous = info.internal_page_count >= info.purgeable_count
            ? UInt64(info.internal_page_count - info.purgeable_count) : 0
        return (anonymous + UInt64(info.wire_count) + UInt64(info.compressor_page_count)) * pageSize
    }

    static func sysctlValue<T>(_ name: String) -> T? {
        var size = MemoryLayout<T>.size
        let pointer = UnsafeMutablePointer<T>.allocate(capacity: 1)
        defer { pointer.deallocate() }
        guard sysctlbyname(name, pointer, &size, nil, 0) == 0, size == MemoryLayout<T>.size else { return nil }
        return pointer.move()
    }
}
