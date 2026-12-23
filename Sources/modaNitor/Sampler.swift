import Darwin
import Foundation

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
    /// 其他用户的进程读不到精确占用，用 ps 的常驻内存估计。
    let estimated: Bool
}

struct RawSample: Sendable {
    /// 不含睡眠时间的单调时钟，和进程 CPU 时间口径一致。
    let uptimeNanos: UInt64
    let processes: [pid_t: ProcessReading]
    let hostTicks: (busy: UInt64, total: UInt64)
    let pressure: MemoryPressure
    let swapUsed: UInt64
}

enum MemoryPressure: Int32, Sendable {
    case normal = 1, warning = 2, critical = 4
}

enum Sampler {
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

    static func take() -> RawSample {
        let table = processTable()
        var usage: [pid_t: (cpu: UInt64, memory: UInt64)] = [:]
        var denied = false
        for entry in table {
            if let reading = exactUsage(entry.pid) { usage[entry.pid] = reading } else { denied = true }
        }
        let fallback = denied ? estimatedUsage() : [:]
        var processes: [pid_t: ProcessReading] = [:]
        for entry in table {
            let exact = usage[entry.pid]
            guard let used = exact ?? fallback[entry.pid] else { continue }
            let owner = responsiblePID?(entry.pid) ?? entry.pid
            processes[entry.pid] = ProcessReading(
                pid: entry.pid, ppid: entry.ppid, uid: entry.uid, started: entry.started,
                path: executablePath(entry.pid) ?? entry.name,
                responsible: owner > 0 ? owner : entry.pid,
                cpuNanos: used.cpu, memory: used.memory, estimated: exact == nil
            )
        }
        return RawSample(
            uptimeNanos: DispatchTime.now().uptimeNanoseconds,
            processes: processes,
            hostTicks: hostTicks(),
            pressure: MemoryPressure(rawValue: sysctlValue("kern.memorystatus_vm_pressure_level") ?? 1) ?? .normal,
            swapUsed: (sysctlValue("vm.swapusage") as xsw_usage?)?.xsu_used ?? 0
        )
    }

    /// 当前仍是同一个进程才返回 true。退出进程前必须复查。
    static func isAlive(_ pid: pid_t, started: UInt64) -> Bool {
        var mib = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return false }
        return startTime(info) == started
    }

    // MARK: - 系统读数

    private static func startTime(_ info: kinfo_proc) -> UInt64 {
        let time = info.kp_proc.p_un.__p_starttime
        return UInt64(time.tv_sec) * 1_000_000 + UInt64(time.tv_usec)
    }

    private static func processTable() -> [(pid: pid_t, ppid: pid_t, uid: uid_t, started: UInt64, name: String)] {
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
            return (info.kp_proc.p_pid, info.kp_eproc.e_ppid, info.kp_eproc.e_ucred.cr_uid, startTime(info), name)
        }
    }

    private static func exactUsage(_ pid: pid_t) -> (cpu: UInt64, memory: UInt64)? {
        var info = rusage_info_v4()
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        guard status == 0 else { return nil }
        return (UInt64(Double(info.ri_user_time + info.ri_system_time) * timebase), info.ri_phys_footprint)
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

    static func sysctlValue<T>(_ name: String) -> T? {
        var size = MemoryLayout<T>.size
        let pointer = UnsafeMutablePointer<T>.allocate(capacity: 1)
        defer { pointer.deallocate() }
        guard sysctlbyname(name, pointer, &size, nil, 0) == 0, size == MemoryLayout<T>.size else { return nil }
        return pointer.move()
    }
}
