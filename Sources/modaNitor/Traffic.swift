import Foundation

/// 一次完整读数。连接的计数由系统累计，进程的计数只在同一次 nettop 运行内有效。
struct NetworkReading: Sendable {
    struct Counter: Equatable, Sendable {
        let name: String
        let received: UInt64
        let sent: UInt64
    }

    var connections: [NetworkConnection] = []
    /// 含已断开的连接，进程退出后也还在。
    var processes: [pid_t: Counter] = [:]
}

/// 把两次读数之间的字节数记到进程名下。
enum TrafficMeter {
    /// 网络流量按进程名合计，不区分 PID。
    static let identity = ProcessIdentity(pid: 0, started: 0)
    /// 整机总量取自网卡计数，不是各应用之和：经代理的流量会同时出现在应用和代理程序名下。
    static let machine = DiskProcess(app: "", name: "", identity: identity)

    static func machineBytes(from old: [NetworkLink], to new: [NetworkLink]) -> DiskBytes {
        let before = Dictionary(old.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        return new.filter { $0.kind == .wifi || $0.kind == .ethernet }.reduce(into: DiskBytes()) { total, link in
            guard let last = before[link.name] else { return }
            total = total + DiskCounters(read: link.received, written: link.sent).delta(from: DiskCounters(read: last.received, written: last.sent))
        }
    }

    /// 各应用到各站点的流量。代理程序转发的那一段不重复记。
    static func sites(from old: NetworkReading, to new: NetworkReading, finished: [NetworkConnection], topology: NetworkTopology,
                      known: [String: ProxySite], owners: [pid_t: String], located: [String: [String]]) -> [DiskProcess: DiskBytes] {
        let before = Dictionary(old.connections.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        let alive = Set(new.connections.map(\.key)), proxies = topology.proxyPIDs
        var result: [DiskProcess: DiskBytes] = [:]
        for item in new.connections + finished.filter({ !alive.contains($0.key) }) where !proxies.contains(item.pid) {
            let start = before[item.key]
            let bytes = DiskCounters(read: item.received, written: item.sent).delta(from: DiskCounters(read: start?.received ?? 0, written: start?.sent ?? 0))
            guard bytes != DiskBytes(), let zone = topology.zone(of: item), zone != .local else { continue }
            let viaProxy = zone == .proxy, site = viaProxy ? known[item.source] : nil
            let record = SiteRecord(proxied: viaProxy && site?.isDirect != true,
                                    site: site.map { NetworkSite.mainDomain($0.host) } ?? (viaProxy ? "" : item.remote.address?.text ?? ""),
                                    codes: viaProxy && site == nil ? [] : SiteLocator.codes(of: item, site: site, located: located))
            let key = DiskProcess(app: owners[item.pid] ?? item.process, name: record.text, identity: identity)
            result[key] = (result[key] ?? DiskBytes()) + bytes
        }
        return result
    }

    /// 只算离开这台 Mac 或交给代理的部分，本机程序之间的通信不算网络流量。
    static func bytes(from old: NetworkReading, to new: NetworkReading, finished: [NetworkConnection] = [], isLocal: (NetworkConnection) -> Bool) -> [pid_t: DiskBytes] {
        let before = Dictionary(old.connections.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        let alive = Set(new.connections.map(\.key))
        let current = Dictionary(grouping: new.connections, by: \.pid)
        let closed = Dictionary(grouping: old.connections.filter { !alive.contains($0.key) }, by: \.pid)
        let exact = Dictionary(grouping: finished, by: \.pid)
        // 系统进程（如代理）断开的连接看不到准确字节数，但本机另一端的应用看得到，收发对调就是它的本机部分。
        let listeners = Dictionary(new.connections.filter(\.isListening).compactMap { item in item.local.port.map { ($0, item.pid) } }, uniquingKeysWith: { first, _ in first })
        var mirrored: [pid_t: DiskBytes] = [:]
        for item in finished where item.remote.address?.isLoopback == true {
            guard let port = item.remote.port, let pid = listeners[port], exact[pid] == nil else { continue }
            let start = before[item.key]
            let bytes = DiskCounters(read: item.sent, written: item.received).delta(from: DiskCounters(read: start?.sent ?? 0, written: start?.received ?? 0))
            mirrored[pid] = (mirrored[pid] ?? DiskBytes()) + bytes
        }
        var result: [pid_t: DiskBytes] = [:]
        for (pid, counter) in new.processes {
            let last = old.processes[pid].flatMap { $0.name == counter.name ? $0 : nil }
            let total = DiskCounters(read: counter.received, written: counter.sent)
                .delta(from: DiskCounters(read: last?.received ?? 0, written: last?.sent ?? 0))
            guard total != DiskBytes() else { continue }
            var outside = DiskBytes(), known = DiskBytes()
            for item in current[pid] ?? [] {
                let start = before[item.key]
                let delta = DiskCounters(read: item.received, written: item.sent)
                    .delta(from: DiskCounters(read: start?.received ?? 0, written: start?.sent ?? 0))
                known = known + delta
                if !isLocal(item) { outside = outside + delta }
            }
            // 期间断开的连接有系统给的最终字节数；其他用户的进程拿不到，按断开连接的去向比例估算。
            var share = 0.0
            if let list = exact[pid] {
                for item in list where !isLocal(item) {
                    let start = before[item.key]
                    outside = outside + DiskCounters(read: item.received, written: item.sent)
                        .delta(from: DiskCounters(read: start?.received ?? 0, written: start?.sent ?? 0))
                }
            } else if let inside = mirrored[pid] {
                known = known + inside
                share = 1
            } else {
                let sample = closed[pid] ?? current[pid] ?? []
                share = sample.isEmpty ? 1 : Double(sample.filter { !isLocal($0) }.count) / Double(sample.count)
            }
            // 不会超过进程自己的合计。
            let charged = DiskBytes(read: min(total.read, outside.read + max(0, total.read - known.read) * share).rounded(),
                                    written: min(total.written, outside.written + max(0, total.written - known.written) * share).rounded())
            if charged != DiskBytes() { result[pid] = charged }
        }
        return result
    }
}

/// 记下每条连接断开时的最终字节数，短连接也不漏。只能看到当前用户的进程。
/// 用的是系统未公开的 NetworkStatistics，取不到时返回 nil，流量改为按比例估算。
final class ClosedConnections: @unchecked Sendable {
    private typealias Ref = UnsafeMutableRawPointer
    private typealias Describe = @convention(block) (CFDictionary?) -> Void
    private typealias Removed = @convention(block) () -> Void
    private typealias Added = @convention(block) (Ref?, Ref?) -> Void

    private let queue = DispatchQueue(label: "modaNitor.closed", qos: .utility)
    private var manager: Ref?
    private var destroy: (@convention(c) (Ref) -> Void)?
    // 以下只在 queue 上读写。
    private var live: [Ref: NetworkConnection] = [:]
    private var finished: [(item: NetworkConnection, at: UInt64)] = []

    init?() {
        guard let library = dlopen("/System/Library/PrivateFrameworks/NetworkStatistics.framework/NetworkStatistics", RTLD_LAZY) else { return nil }
        func symbol<T>(_ name: String, _ type: T.Type) -> T? { dlsym(library, name).map { unsafeBitCast($0, to: type) } }
        guard let create = symbol("NStatManagerCreate", (@convention(c) (CFAllocator?, DispatchQueue, @escaping Added) -> Ref?).self),
              let addTCP = symbol("NStatManagerAddAllTCPWithFilter", (@convention(c) (Ref, UInt64, UInt64) -> Int32).self),
              let addUDP = symbol("NStatManagerAddAllUDPWithFilter", (@convention(c) (Ref, UInt64, UInt64) -> Int32).self),
              let onDescribe = symbol("NStatSourceSetDescriptionBlock", (@convention(c) (Ref, @escaping Describe) -> Void).self),
              let onRemove = symbol("NStatSourceSetRemovedBlock", (@convention(c) (Ref, @escaping Removed) -> Void).self),
              let describe = symbol("NStatSourceQueryDescription", (@convention(c) (Ref) -> Void).self),
              let destroy = symbol("NStatManagerDestroy", (@convention(c) (Ref) -> Void).self) else { return nil }
        self.destroy = destroy
        manager = create(kCFAllocatorDefault, queue) { [weak self] source, _ in
            guard let source else { return }
            // 断开前系统会再给一次带最终计数的描述。
            onDescribe(source) { [weak self] in self?.live[source] = Self.connection($0 as? [String: Any] ?? [:]) }
            onRemove(source) { [weak self] in
                guard let self, let item = live.removeValue(forKey: source) else { return }
                // 长时间没人取走时丢掉旧的，不无限增长。
                if finished.count >= 20_000 { finished.removeAll() }
                if item.received + item.sent > 0 { finished.append((item, DispatchTime.now().uptimeNanoseconds)) }
            }
            describe(source)
        }
        guard let manager else { return nil }
        _ = addTCP(manager, 0, 0)
        _ = addUDP(manager, 0, 0)
    }

    deinit { if let manager { destroy?(manager) } }

    /// 只取这一时刻之前断开的，之后的还没算进这一轮读数，留到下一轮。
    func take(until limit: UInt64 = .max) -> [NetworkConnection] {
        queue.sync {
            defer { finished.removeAll { $0.at <= limit } }
            return finished.filter { $0.at <= limit }.map(\.item)
        }
    }

    private static func connection(_ info: [String: Any]) -> NetworkConnection? {
        guard let pid = info["processID"] as? Int, let provider = info["provider"] as? String,
              let local = info["localAddress"] as? Data, let remote = info["remoteAddress"] as? Data else { return nil }
        func count(_ key: String) -> UInt64 { (info[key] as? NSNumber)?.uint64Value ?? 0 }
        return NetworkConnection(pid: pid_t(pid), process: info["processName"] as? String ?? "", transport: provider.lowercased().hasPrefix("udp") ? "udp" : "tcp",
                                 local: NetworkReader.endpoint([UInt8](local)), remote: NetworkReader.endpoint([UInt8](remote)),
                                 link: "", state: "Closed", received: count("rxBytes"), sent: count("txBytes"))
    }
}

/// 常驻的 nettop。逐次启动只能看到还开着的连接，会漏掉两次之间结束的下载。
final class NettopStream: @unchecked Sendable {
    struct Block: Sendable {
        /// 空值表示 nettop 没能运行。
        let text: String?
        let session: Int
        let date = Date()
        let uptime = DispatchTime.now().uptimeNanoseconds
    }

    let blocks: AsyncStream<Block>
    private let continuation: AsyncStream<Block>.Continuation
    private let queue = DispatchQueue(label: "modaNitor.nettop", qos: .utility)
    // 以下只在 queue 上读写。
    private var input: Pipe?
    private var buffer = Data()
    private var settle: DispatchWorkItem?
    private var session = 0
    private var count = 0
    private var stopped = false

    static let interval = 5.0
    /// 输出安静这么久就当作一轮结束。
    static let settling = 0.3
    /// 应用退出或崩溃时输入管道关闭，由 sh 结束 nettop，否则它会空转并占满处理器。
    private static let guarded = """
        exec 3<&0
        /usr/bin/nettop "$@" <&3 &
        child=$!
        { read -r _ <&3; kill $child; } >/dev/null 2>&1 &
        wait $child
        """
    /// 已退出的进程会一直留在输出里，每小时重开一次清掉。
    private static let blocksPerSession = 720

    init() {
        (blocks, continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(4))
        queue.async { [weak self] in self?.launch() }
    }

    deinit { try? input?.fileHandleForWriting.close() }

    func stop() {
        queue.async { [self] in
            stopped = true
            settle?.cancel()
            endTask()
            continuation.finish()
        }
    }

    private func launch() {
        guard !stopped else { return }
        session += 1
        count = 0
        buffer = Data()
        var master: Int32 = -1, slave: Int32 = -1
        // 接管道时 nettop 攒满 4 KB 才写出，每轮的尾巴会拖到下一轮。接伪终端则逐行写出。
        guard openpty(&master, &slave, nil, nil, nil) == 0 else { return ended(session) }
        let task = Process(), input = Pipe(), session = session
        let output = FileHandle(fileDescriptor: master, closeOnDealloc: true), terminal = FileHandle(fileDescriptor: slave, closeOnDealloc: true)
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", Self.guarded, "nettop"] + NetworkReader.nettopArguments
        task.environment = ["LC_ALL": "C"]
        task.standardInput = input
        task.standardOutput = terminal
        task.standardError = FileHandle.nullDevice
        // 伪终端另一端关闭时读取会报错，不能用会抛异常的 availableData。
        let source = DispatchSource.makeReadSource(fileDescriptor: master, queue: queue)
        source.setEventHandler { [weak self] in
            var bytes = [UInt8](repeating: 0, count: 65_536)
            let count = read(master, &bytes, bytes.count)
            guard count > 0 else { return source.cancel() }
            self?.receive(Data(bytes.prefix(count)), session: session)
        }
        source.setCancelHandler { try? output.close() }
        source.resume()
        task.terminationHandler = { [weak self] _ in
            self?.queue.async { self?.ended(session) }
        }
        self.input = input
        if (try? task.run()) == nil { ended(session) }
        try? terminal.close()
    }

    private func endTask() {
        try? input?.fileHandleForWriting.close()
        input = nil
    }

    private func ended(_ ended: Int) {
        guard ended == session, !stopped else { return }
        settle?.cancel()
        endTask()
        if count < Self.blocksPerSession {
            continuation.yield(Block(text: nil, session: session))
            queue.asyncAfter(deadline: .now() + 30) { [weak self] in self?.launch() }
        } else {
            launch()
        }
    }

    private func receive(_ data: Data, session: Int) {
        guard session == self.session, !stopped else { return }
        buffer.append(data)
        settle?.cancel()
        // 每轮输出一次写完，没有结束标记，安静片刻就当作一轮。
        let work = DispatchWorkItem { [weak self] in self?.finishBlock() }
        settle = work
        queue.asyncAfter(deadline: .now() + Self.settling, execute: work)
    }

    private func finishBlock() {
        count += 1
        continuation.yield(Block(text: String(decoding: buffer, as: UTF8.self), session: session))
        buffer = Data()
        if count >= Self.blocksPerSession { endTask() }
    }
}
