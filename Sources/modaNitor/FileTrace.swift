import Foundation

extension ProcessReading {
    var matchesTraceIdentity: Bool {
        uid == getuid() && started != 0 && Sampler.executablePath(pid) == path && Sampler.isAlive(pid, started: started, uid: uid)
    }
}

struct TraceTarget: Identifiable {
    let id = UUID()
    let app: String
    let name: String
    let process: DiskProcess?

    func members(in snapshot: Snapshot?) -> [ProcessReading] {
        guard let snapshot, app.hasPrefix("/") else { return [] }
        func eligible(_ reading: ProcessReading) -> Bool {
            snapshot.ownerByPID[reading.pid] == app && reading.pid > 1 && reading.pid != getpid()
                && reading.uid == getuid() && reading.started != 0 && reading.path.hasPrefix("/")
        }
        guard let process else { return snapshot.processesByPID.values.filter(eligible) }
        guard let reading = snapshot.processesByPID[process.identity.pid], eligible(reading),
              reading.started == process.identity.started, process.name == Usage.processName(reading.path) else { return [] }
        return [reading]
    }
}

struct TraceFile: Hashable {
    let path: String
    let process: String
    let pid: pid_t
}

struct TraceCount {
    var calls = 0
    var bytes: UInt64? = 0

    mutating func add(_ amount: UInt64?) {
        calls += 1
        if let bytes, let amount { self.bytes = bytes + amount }
        else { bytes = nil }
    }
}

struct TraceRow: Identifiable {
    let id: TraceFile
    var read = TraceCount()
    var write = TraceCount()
    var last = ""
}

enum TraceColumn: CaseIterable {
    case reads, writes, readBytes, writeBytes

    func value(_ row: TraceRow) -> UInt64? {
        switch self {
        case .reads: UInt64(row.read.calls)
        case .writes: UInt64(row.write.calls)
        case .readBytes: row.read.bytes
        case .writeBytes: row.write.bytes
        }
    }

    func before(_ a: TraceRow, _ b: TraceRow, ascending: Bool) -> Bool {
        let left = value(a), right = value(b)
        if left == right { return (a.id.path, a.id.pid) < (b.id.path, b.id.pid) }
        guard let left, let right else { return left != nil }
        return ascending ? left < right : left > right
    }
}

enum TraceStatus: Equatable {
    case ready, authorizing, running(Int), completed, stopped, exited, denied, failed, limited, tooMany

    var active: Bool {
        switch self {
        case .authorizing, .running: true
        default: false
        }
    }
}

struct TraceReport {
    var status = TraceStatus.ready
    var rows: [TraceFile: TraceRow] = [:]
    var unattributed = 0
}

private struct TraceDescriptor: Hashable {
    let pid: pid_t
    let fd: Int32

    // 追踪开始前已经打开的普通文件只取路径。首次读写时再次核对，避免套用过期描述符。
    func path() -> String? {
        var info = vnode_fdinfowithpath()
        let size = Int32(MemoryLayout.size(ofValue: info))
        guard proc_pidfdinfo(pid, fd, PROC_PIDFDVNODEPATHINFO, &info, size) == size,
              info.pvip.vip_vi.vi_stat.vst_mode & S_IFMT == S_IFREG else { return nil }
        return withUnsafeBytes(of: info.pvip.vip_path) { bytes in
            guard bytes.first == UInt8(ascii: "/"), let end = bytes.firstIndex(of: 0) else { return nil }
            return String(bytes: bytes.prefix(end), encoding: .utf8)
        }
    }
}

struct TraceEvents {
    let members: [ProcessReading]
    var report = TraceReport()
    private var threads: [UInt64: ProcessReading] = [:]
    private var initial: [TraceDescriptor: String] = [:]
    private var paths: [TraceDescriptor: String] = [:]
    private static let reads: Set<String> = ["read", "readv", "pread", "preadv"]
    private static let writes: Set<String> = [
        "write", "writev", "pwrite", "pwritev", "guarded_write_np", "guarded_pwrite_np", "guarded_writev_np"
    ]
    // 宽格式最后一个数字是线程 ID。进程名可含空格和点，不能按名称或最后一列的数字当 PID。
    private static let record = try! NSRegularExpression(pattern:
        #"^(\d\d:\d\d:\d\d)\.\d{6} +(\w+) +F=(\d+) (.*) \d+\.\d{6} [ W] .*\.([0-9]+)$"#)
    private static let opened = try! NSRegularExpression(pattern: #"^\([^\)]*\) +(?:\[-?\d+\]/)?(/.+)$"#)

    init(members: [ProcessReading]) {
        self.members = members
    }

    mutating func snapshotDescriptors() {
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: 1024)
        let stride = MemoryLayout<proc_fdinfo>.stride
        var remaining = 4096
        for member in members {
            let bytes = proc_pidinfo(member.pid, PROC_PIDLISTFDS, 0, &fds, Int32(stride * fds.count))
            for entry in fds.prefix(max(0, Int(bytes) / stride)) where entry.proc_fdtype == PROX_FDTYPE_VNODE {
                guard remaining > 0, !Task.isCancelled else { return }
                remaining -= 1
                let key = TraceDescriptor(pid: member.pid, fd: entry.proc_fd)
                initial[key] = key.path()
            }
        }
    }

    private mutating func owner(_ thread: UInt64) -> ProcessReading? {
        if let known = threads[thread] { return known }
        var info = proc_threadinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        guard let found = members.first(where: {
            proc_pidinfo($0.pid, PROC_PIDTHREADID64INFO, thread, &info, size) == size
        }), found.matchesTraceIdentity else { return nil }
        if threads.count < 4096 { threads[thread] = found }
        return found
    }

    mutating func consume(_ line: String) {
        if line.hasPrefix("fs_usage: buffer overrun") { report.status = .limited; return }
        let source = line as NSString
        guard let match = Self.record.firstMatch(in: line, range: NSRange(location: 0, length: source.length)) else { return }
        func field(_ index: Int) -> String { source.substring(with: match.range(at: index)) }
        let call = field(2), detail = field(4).trimmingCharacters(in: .whitespaces)
        let reading = Self.reads.contains(call), writing = Self.writes.contains(call)
        let opening = call.hasPrefix("open") || call.hasPrefix("guarded_open")
        let closing = call == "close" || call == "guarded_close_np"
        let copying = call == "dup" || call == "dup2"
        guard reading || writing || opening || closing || copying, !detail.hasPrefix("["),
              let fd = Int32(field(3)), let tid = UInt64(field(5)) else { return }

        let destination = copying ? Int32(detail.dropFirst(2)) : fd
        guard let destination else { return }
        guard let member = owner(tid) else {
            if reading || writing { report.unattributed += 1 }
            else {
                // 短命线程退出后无法查到所属进程，保守作废所有候选进程的这个描述符。
                for member in members {
                    let key = TraceDescriptor(pid: member.pid, fd: destination)
                    initial[key] = nil
                    paths[key] = nil
                }
            }
            return
        }
        let key = TraceDescriptor(pid: member.pid, fd: fd)
        if opening || closing {
            initial[key] = nil
            paths[key] = nil
            if opening, let match = Self.opened.firstMatch(in: detail, range: NSRange(detail.startIndex..., in: detail)),
               let range = Range(match.range(at: 1), in: detail) {
                // 宽模式仍可能截断长路径。接近列宽时只接受与内核描述符完全一致的路径。
                let path = String(detail[range])
                if path.utf8.count < 135 || path == key.path() { paths[key] = path }
            }
            if paths.count > 4096 { report.status = .limited }
            return
        }

        if let old = initial.removeValue(forKey: key), key.path() == old { paths[key] = old }
        if copying {
            let other = TraceDescriptor(pid: member.pid, fd: destination)
            initial[other] = nil
            paths[other] = paths[key]
            if paths.count > 4096 { report.status = .limited }
            return
        }
        guard let path = paths[key] else { report.unattributed += 1; return }
        let file = TraceFile(path: path, process: Usage.processName(member.path), pid: member.pid)
        guard report.rows.count < 1000 || report.rows[file] != nil else { report.status = .limited; return }
        let bytes = detail.hasPrefix("B=0x") ? UInt32(detail.dropFirst(4).prefix { $0 != " " }, radix: 16) : nil
        var row = report.rows[file] ?? TraceRow(id: file)
        if reading { row.read.add(bytes.map(UInt64.init)) }
        else { row.write.add(bytes.map(UInt64.init)) }
        row.last = field(1)
        report.rows[file] = row
    }
}
