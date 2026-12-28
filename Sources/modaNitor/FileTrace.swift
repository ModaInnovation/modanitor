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

    mutating func add(_ amount: UInt64?, count: Int = 1) {
        calls += count
        if let bytes, let amount { self.bytes = bytes + amount }
        else { bytes = nil }
    }
}

struct TraceRow: Identifiable {
    let id: TraceFile
    var read = TraceCount()
    var write = TraceCount()
    var last = ""
    var sequence = 0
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

    mutating func merge(_ row: TraceRow) {
        var total = rows[row.id] ?? TraceRow(id: row.id)
        total.read.add(row.read.bytes, count: row.read.calls)
        total.write.add(row.write.bytes, count: row.write.calls)
        if row.sequence > total.sequence {
            total.last = row.last
            total.sequence = row.sequence
        }
        rows[row.id] = total
    }
}

private struct TraceVnode: Equatable {
    let path: String
    let device: UInt32
    let inode: UInt64
    let directory: Bool

    init?(_ info: inout vnode_info_path) {
        let stat = info.vip_vi.vi_stat
        directory = stat.vst_mode & S_IFMT == S_IFDIR
        guard directory || stat.vst_mode & S_IFMT == S_IFREG else { return nil }
        let name = withUnsafeBytes(of: &info.vip_path) { bytes -> String? in
            guard bytes.first == UInt8(ascii: "/"), let start = bytes.baseAddress,
                  let end = memchr(start, 0, bytes.count) else { return nil }
            return String(bytes: bytes.prefix(start.distance(to: end)), encoding: .utf8)
        }
        guard let name else { return nil }
        path = name
        device = stat.vst_dev
        inode = stat.vst_ino
    }

    static func workingDirectory(_ pid: pid_t) -> Self? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        return TraceVnode(&info.pvi_cdir)
    }

    // 宽格式用空格补齐路径列，真实文件名也可以以空格结尾。只用内核给出的路径确定边界。
    func matches(_ printed: Substring, relativeTo base: TraceVnode?) -> Bool {
        var input = printed
        let name: String
        if input.first == "/" {
            name = input.hasPrefix("/var/") || input.hasPrefix("/tmp/") || input.hasPrefix("/etc/")
                ? "/private" + input : String(input)
        } else {
            guard let base, base.directory else { return false }
            var parent = base.path
            while input.hasPrefix("./") || input.hasPrefix("../") {
                if input.hasPrefix("../") {
                    parent = (parent as NSString).deletingLastPathComponent
                    input = input.dropFirst(3)
                } else {
                    input = input.dropFirst(2)
                }
            }
            // 只从内核给出的目录向上走，不能把可能经过符号链接的 sub/.. 折叠掉。
            if directory, input.hasPrefix(".."), input.dropFirst(2).allSatisfy({ $0 == " " }),
               path == (parent as NSString).deletingLastPathComponent { return true }
            if directory && input.first == "." && input.dropFirst().allSatisfy({ $0 == " " }) {
                return parent == base.path ? self == base : path == parent
            }
            name = (parent == "/" ? "/" : parent + "/") + input
        }
        guard name.hasPrefix(path) else { return false }
        var padding = name.dropFirst(path.count)
        if directory { padding = padding.drop(while: { $0 == "/" }) }
        return padding.allSatisfy { $0 == " " }
    }
}

private struct TraceDescriptor: Hashable {
    let pid: pid_t
    let fd: Int32

    func vnode() -> TraceVnode? {
        var info = vnode_fdinfowithpath()
        let size = Int32(MemoryLayout.size(ofValue: info))
        guard proc_pidfdinfo(pid, fd, PROC_PIDFDVNODEPATHINFO, &info, size) == size else { return nil }
        return TraceVnode(&info.pvip)
    }
}

struct TraceEvents {
    private struct Binding {
        let node: TraceVnode
        var fromSnapshot = false
        var row: TraceRow?
        private let checkedAt = Date()
        private let checkedInstant = ContinuousClock.now

        // 宽格式给出本地时分秒和调用耗时。只有关闭开始晚于内核身份核验，才能排除
        // 核验时 FD 已被下一代复用。接收、分批或刷新时间都不能证明这一点。
        func precedesClose(_ line: String, duration: String) -> Bool {
            let time = line.prefix(15).split(separator: ":")
            guard time.count == 3, let hour = Double(time[0]), let minute = Double(time[1]),
                  let second = Double(time[2]), let elapsed = Double(duration),
                  hour < 24, minute < 60, second < 60 else { return false }
            let now = Date()
            let sinceCheck = now.timeIntervalSince(checkedAt)
            let drift = Duration.seconds(sinceCheck) - checkedInstant.duration(to: .now)
            guard drift > .milliseconds(-1), drift < .milliseconds(1) else { return false }
            let local = now.timeIntervalSince1970 + Double(TimeZone.current.secondsFromGMT(for: now))
            let end = hour * 3600 + minute * 60 + second
            // 跨午夜取最近一次同名时刻。未来时间、时钟跳变和微秒舍入边界保守略过。
            let age = (local - end).truncatingRemainder(dividingBy: 86400)
            return age + elapsed + 0.000002 < sinceCheck
        }
    }

    let members: [ProcessReading]
    var status = TraceStatus.ready
    private var settled = TraceReport()
    private var paths: Set<TraceFile> = []
    private var sequence = 0
    private var threads: [UInt64: ProcessReading] = [:]
    private var directories: [pid_t: TraceVnode] = [:]
    private var files: [TraceDescriptor: Binding] = [:]

    // 每个存活的 FD 仅保留本代汇总，刷新时合并副本，跨缓冲区也能单独撤销有歧义的一代。
    var report: TraceReport {
        var result = settled
        result.status = status
        for binding in files.values {
            if let row = binding.row { result.merge(row) }
        }
        return result
    }

    private static let reads: Set<String> = ["read", "readv", "pread", "preadv"]
    private static let writes: Set<String> = [
        "write", "writev", "pwrite", "pwritev", "guarded_write_np", "guarded_pwrite_np", "guarded_writev_np"
    ]
    // 宽格式最后一个数字是线程 ID。进程名可含空格和点，不能按名称或最后一列的数字当 PID。
    // chdir 不带 F 字段，调用名后 34 列空格再接路径。
    private static let record = try! NSRegularExpression(pattern:
        #"^(\d\d:\d\d:\d\d)\.\d{6} +(\w+)(?: +F=(\d+) +| {34})(.*) (\d+\.\d{6}) [ W] .*\.([0-9]+)$"#)

    // 标志位和分隔符共占 19 列。只跳过列内填充，保留路径的前导空格。
    private static func openedPath(_ detail: String) -> Substring? {
        guard detail.first == "(", let end = detail.firstIndex(of: ")") else { return nil }
        let tail = detail[detail.index(after: end)...]
        guard tail.first == " " else { return nil }
        if let column = detail.index(detail.startIndex, offsetBy: 19, limitedBy: detail.endIndex),
           column > tail.startIndex, tail[..<column].allSatisfy({ $0 == " " }) {
            return detail[column...]
        }
        return tail.dropFirst(tail.hasPrefix("  ") ? 2 : 1)
    }

    init(members: [ProcessReading]) {
        self.members = members
    }

    mutating func snapshotDescriptors() {
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: 1024)
        let stride = MemoryLayout<proc_fdinfo>.stride
        var remaining = 4096
        for member in members {
            guard !Task.isCancelled, remaining > 0 else { return }
            directories[member.pid] = TraceVnode.workingDirectory(member.pid)
            let bytes = proc_pidinfo(member.pid, PROC_PIDLISTFDS, 0, &fds, Int32(stride * fds.count))
            for entry in fds.prefix(max(0, Int(bytes) / stride)) where entry.proc_fdtype == PROX_FDTYPE_VNODE {
                guard remaining > 0, !Task.isCancelled else { return }
                remaining -= 1
                let key = TraceDescriptor(pid: member.pid, fd: entry.proc_fd)
                files[key] = key.vnode().map { Binding(node: $0, fromSnapshot: true) }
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

    private func openedNode(_ key: TraceDescriptor, detail: String, openAt: Bool) -> TraceVnode? {
        guard var input = Self.openedPath(detail), let node = key.vnode() else { return nil }
        var directory = AT_FDCWD
        if openAt, input.first != "/" {
            guard input.first == "[", let separator = input.range(of: "]/"),
                  let fd = Int32(input[..<separator.lowerBound].dropFirst()) else { return nil }
            directory = fd
            input = input[separator.upperBound...]
        }
        var base: TraceVnode?
        if input.first != "/" {
            // 必须同时有快照或之前的事件作为依据，不能用当前目录倒推旧 open 的路径。
            if directory == AT_FDCWD {
                guard let cwd = directories[key.pid], cwd == TraceVnode.workingDirectory(key.pid) else { return nil }
                base = cwd
            } else {
                let descriptor = TraceDescriptor(pid: key.pid, fd: directory)
                guard let prior = files[descriptor]?.node, prior == descriptor.vnode() else { return nil }
                base = prior
            }
        }
        return node.matches(input, relativeTo: base) ? node : nil
    }

    private mutating func changeDirectory(thread: UInt64, fd: Int32?, path: String?) {
        guard let pid = owner(thread)?.pid else { directories.removeAll(); return }
        let previous = directories.removeValue(forKey: pid)
        guard let current = TraceVnode.workingDirectory(pid) else { return }
        if let path {
            guard current.matches(path[...], relativeTo: previous) else { return }
        } else {
            guard let fd, files[TraceDescriptor(pid: pid, fd: fd)]?.node == current else { return }
        }
        directories[pid] = current
    }

    private mutating func retire(_ key: TraceDescriptor, observedEnd: Bool, confirmed: (Binding) -> Bool = { _ in false }) {
        guard let old = files.removeValue(forKey: key), let row = old.row else { return }
        // close 或替换已经发生，当前 FD 却仍指向同一对象，旧 open 可能看到的是新一代。
        // 两个文件名仅差尾空格时，宽格式甚至会完全相同。快照中的对象有独立的身份依据。
        if observedEnd && !old.fromSnapshot && old.node == key.vnode() && !confirmed(old) {
            settled.unattributed += row.read.calls + row.write.calls
        } else {
            settled.merge(row)
        }
    }

    mutating func consume(_ line: String) {
        if line.hasPrefix("fs_usage: buffer overrun") { status = .limited; return }
        let source = line as NSString
        guard let match = Self.record.firstMatch(in: line, range: NSRange(location: 0, length: source.length)) else { return }
        func field(_ index: Int) -> String { source.substring(with: match.range(at: index)) }
        let call = field(2), detail = field(4)
        guard !detail.hasPrefix("["), let tid = UInt64(field(6)) else { return }
        let fd = match.range(at: 3).location == NSNotFound ? nil : Int32(field(3))
        if call == "chdir" || call == "fchdir" {
            changeDirectory(thread: tid, fd: fd, path: call == "chdir" ? detail : nil)
            return
        }
        let reading = Self.reads.contains(call), writing = Self.writes.contains(call)
        let opening = call.hasPrefix("open") || call.hasPrefix("guarded_open")
        let closing = call == "close" || call == "guarded_close_np"
        let copying = call == "dup" || call == "dup2"
        guard reading || writing || opening || closing || copying, let fd else { return }

        let destination = copying ? Int32(detail.dropFirst(2).prefix { $0 != " " }) : fd
        guard let destination else { return }
        guard let member = owner(tid) else {
            if reading || writing { settled.unattributed += 1 }
            else {
                // 短命线程退出后无法查到所属进程，保守作废所有候选进程的这个描述符。
                for member in members { retire(TraceDescriptor(pid: member.pid, fd: destination), observedEnd: false) }
            }
            return
        }
        let key = TraceDescriptor(pid: member.pid, fd: fd)
        if opening || closing || copying {
            if copying && destination == fd { return }
            let target = TraceDescriptor(pid: member.pid, fd: destination)
            retire(target, observedEnd: true) { closing && $0.precedesClose(line, duration: field(5)) }
            if opening, let node = openedNode(key, detail: detail, openAt: call.contains("openat")) {
                files[key] = Binding(node: node)
            } else if copying, let node = files[key]?.node, node == target.vnode() {
                files[target] = Binding(node: node)
            }
            if files.count > 4096 { status = .limited }
            return
        }

        guard var binding = files[key], !binding.node.directory else { settled.unattributed += 1; return }
        guard binding.node == key.vnode() else {
            retire(key, observedEnd: false)
            settled.unattributed += 1
            return
        }
        var row: TraceRow
        if let previous = binding.row {
            row = previous
        } else {
            let file = TraceFile(path: binding.node.path, process: Usage.processName(member.path), pid: member.pid)
            guard paths.count < 1000 || paths.contains(file) else { status = .limited; return }
            paths.insert(file)
            row = TraceRow(id: file)
        }
        let bytes = detail.hasPrefix("B=0x") ? UInt32(detail.dropFirst(4).prefix { $0 != " " }, radix: 16) : nil
        if reading { row.read.add(bytes.map(UInt64.init)) }
        else { row.write.add(bytes.map(UInt64.init)) }
        sequence += 1
        row.sequence = sequence
        row.last = field(1)
        binding.row = row
        files[key] = binding
    }
}
