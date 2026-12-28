import Foundation
import ModaAppCore
import os

@MainActor
final class FileTrace: ObservableObject {
    @Published var target: TraceTarget? {
        didSet {
            stop()
            report = TraceReport()
        }
    }
    @Published private(set) var report = TraceReport()
    private(set) var task: Task<Void, Never>?

    func start(in snapshot: Snapshot?) {
        guard let target, !report.status.active else { return }
        let members = target.members(in: snapshot)
        let previous = task
        report = TraceReport(status: .authorizing)
        task = Task.detached(priority: .userInitiated) { [weak self] in
            await previous?.value
            let result = await TraceSession(members: members).run { [weak self] report in
                if self?.target?.id == target.id { self?.report = report }
            }
            await self?.finish(result, for: target.id)
        }
    }

    private func finish(_ report: TraceReport, for id: UUID) {
        guard target == nil || target?.id == id else { return }
        task = nil
        if target != nil { self.report = report }
    }

    func stop() { task?.cancel() }
}

struct TraceSession {
    static let seconds = 30
    let members: [ProcessReading]

    // fs_usage 的过滤名单在启动后不可变，任一成员退出或更换可执行文件即结束整轮。
    var alive: Bool {
        !members.isEmpty && members.allSatisfy { $0.pid > 1 && $0.pid != getpid() && $0.matchesTraceIdentity }
    }

    // 只在本用户私有的系统临时目录创建一次性本地套接字。路径由系统和 UUID 生成。
    static func socketPath() -> String? {
        var directory = [CChar](repeating: 0, count: 104)
        let size = confstr(_CS_DARWIN_USER_TEMP_DIR, &directory, directory.count)
        var info = stat()
        guard size > 0, size <= directory.count, lstat(directory, &info) == 0,
              info.st_uid == getuid(), info.st_mode & 0o077 == 0 else { return nil }
        return String(cString: directory) + UUID().uuidString
    }

    // 特权端只接受启动和断开信号，命令及工具路径固定。绝不拼接应用名、文件名或用户输入。
    func authorization(path: String) -> String? {
        guard path.hasPrefix("/"), path.range(of: #"[^a-zA-Z0-9/_-]"#, options: .regularExpression) == nil,
              !members.isEmpty, members.allSatisfy({ $0.pid > 1 }) else { return nil }
        let pids = members.map { String($0.pid) }.joined(separator: " ")
        let prompt = tr("modaNitor 需要管理员授权，以追踪所选进程 30 秒内的文件读写。",
                        "modaNitor needs administrator approval to trace file I/O for the selected processes for 30 seconds.")
        // zsh -f 禁用用户启动脚本。断开时只终止本 shell 的子任务，工具本身也有硬时限。
        // fs_usage 的 filesys 过滤会省略 dup2，无法识别描述符被替换。保留指定 PID 的宽格式流。
        let command = """
        exec /usr/bin/env -i /bin/zsh -fc 'zmodload zsh/net/socket && zmodload zsh/zselect &&
        zsocket -d 9 \(path) || exit 1; read -t 3 -k 1 -u 9 || exit 1; trap exit CHLD;
        /usr/bin/fs_usage -w -t \(Self.seconds) \(pids) >&9 2>&1 &
        repeat \((Self.seconds + 1) * 4); do zselect -t 25 9 && break; done; kill -TERM %1; wait'
        """.replacingOccurrences(of: "\n", with: " ")
        return "do shell script \"\(command)\" with prompt \"\(prompt)\" with administrator privileges"
    }

    private func readable(_ fd: Int32) throws -> Bool {
        var request = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let result = poll(&request, 1, 100)
        if result < 0, errno != EINTR { throw CocoaError(.fileReadUnknown) }
        return result > 0
    }

    private static func authorize(_ script: String) throws -> Process {
        let auth = Process()
        auth.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        auth.arguments = ["-e", script]
        auth.standardOutput = FileHandle.nullDevice
        auth.standardError = FileHandle.nullDevice
        try auth.run()
        return auth
    }

    func run(authorize: (String) throws -> Process = Self.authorize,
             update: @MainActor (TraceReport) -> Void) async -> TraceReport {
        guard members.count <= 128 else { return TraceReport(status: .tooMany) }
        guard alive else { return TraceReport(status: .exited) }
        let failed = TraceReport(status: .failed)
        var address = sockaddr_un()
        guard let path = Self.socketPath(), path.utf8.count < MemoryLayout.size(ofValue: address.sun_path),
              let script = authorization(path: path) else { return failed }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout.size(ofValue: address))
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        let server = socket(AF_UNIX, SOCK_STREAM, 0)
        guard server >= 0 else { return failed }
        defer { close(server) }
        guard fcntl(server, F_SETFD, FD_CLOEXEC) == 0, fcntl(server, F_SETFL, O_NONBLOCK) == 0 else { return failed }
        let length = socklen_t(address.sun_len)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(server, $0, length) }
        }
        guard result == 0 else { return failed }
        defer { unlink(path) }
        guard listen(server, 1) == 0 else { return failed }

        do {
            if Task.isCancelled { return TraceReport(status: .stopped) }
            let auth = try authorize(script)
            var connected = false
            defer { if !connected && auth.isRunning { auth.terminate() } }
            let expires = ContinuousClock.now + .seconds(60)
            while !Task.isCancelled {
                guard alive else { return TraceReport(status: .exited) }
                guard auth.isRunning, ContinuousClock.now < expires else { return TraceReport(status: .denied) }
                guard try readable(server) else { continue }
                let peer = accept(server, nil, nil)
                guard peer >= 0 else { continue }
                defer {
                    shutdown(peer, SHUT_RDWR)
                    close(peer)
                }
                guard fcntl(peer, F_SETFD, FD_CLOEXEC) == 0 else { return failed }
                var uid = uid_t.max, gid = gid_t.max
                guard getpeereid(peer, &uid, &gid) == 0, uid == 0 else { continue }
                connected = true
                return await collect(peer, update: update)
            }
            return TraceReport(status: .stopped)
        } catch { return failed }
    }

    private static func queuedBytes(_ peer: Int32) -> Int? {
        var bytes: Int32 = 0
        var length = socklen_t(MemoryLayout.size(ofValue: bytes))
        guard getsockopt(peer, SOL_SOCKET, SO_NREAD, &bytes, &length) == 0, bytes >= 0 else { return nil }
        return Int(bytes)
    }

    func collect(_ peer: Int32, duration: Duration = .seconds(Self.seconds),
                 update: @MainActor (TraceReport) -> Void) async -> TraceReport {
        var events = TraceEvents(members: members)
        events.snapshotDescriptors()
        guard !Task.isCancelled else { return TraceReport(status: .stopped) }
        guard alive else { return TraceReport(status: .exited) }
        var signal: Int32 = 1
        guard setsockopt(peer, SOL_SOCKET, SO_NOSIGPIPE, &signal, 4) == 0, write(peer, &signal, 1) == 1 else {
            return TraceReport(status: .failed)
        }
        let start = ContinuousClock.now
        let deadline = start + duration
        // 截止信号独立于界面刷新和解析。与非阻塞读取互斥，只记录一次当时已排队的字节数。
        let cutoff = OSAllocatedUnfairLock<Int?>(initialState: nil)
        @Sendable func stopInput() -> Int {
            cutoff.withLock { frozen in
                if let frozen { return frozen }
                let bytes = Self.queuedBytes(peer) ?? -1
                let count = shutdown(peer, SHUT_WR) == 0 ? bytes : -1
                frozen = count
                return count
            }
        }
        let timeout = Task.detached(priority: .userInitiated) {
            try await Task.sleep(until: deadline, clock: .continuous)
            _ = stopInput()
        }
        defer {
            timeout.cancel()
            _ = stopInput()
        }
        let finishBy = deadline + .milliseconds(250)
        var remaining: Int?
        var publish = start, verify = start
        var buffer = [UInt8](repeating: 0, count: 32768)
        var pending = Data()
        while !Task.isCancelled {
            let now = ContinuousClock.now
            if remaining == nil, now >= deadline {
                remaining = min(stopInput(), 128 * 1024)
                verify = now
            }
            if now >= verify {
                guard alive else { events.report.status = .exited; return events.report }
                verify = now + .milliseconds(100)
            }
            let count: Int
            if let bytes = remaining {
                guard bytes > 0, now < finishBy else {
                    let complete = bytes == 0 && pending.isEmpty && Self.queuedBytes(peer) == 0
                    events.report.status = complete ? .completed : .limited
                    return events.report
                }
                count = recv(peer, &buffer, min(bytes, buffer.count), MSG_DONTWAIT)
                guard count > 0 else { events.report.status = .limited; return events.report }
                remaining = bytes - count
            } else if now >= publish {
                events.report.status = .running(Self.seconds - Int((now - start).components.seconds))
                await update(events.report)
                publish = now + .milliseconds(500)
                continue
            } else {
                guard let ready = try? readable(peer) else { events.report.status = .failed; return events.report }
                if !ready { continue }
                guard let received = cutoff.withLockUnchecked({ frozen -> Int? in
                    guard frozen == nil, ContinuousClock.now < deadline else { return nil }
                    return recv(peer, &buffer, buffer.count, MSG_DONTWAIT)
                }) else { continue }
                guard received > 0 else {
                    events.report.status = pending.isEmpty && now < deadline - .milliseconds(250) ? .failed : .limited
                    return events.report
                }
                count = received
            }
            autoreleasepool {
                pending.append(contentsOf: buffer.prefix(count))
                while let end = pending.firstIndex(of: 10) {
                    if Task.isCancelled { break }
                    guard ContinuousClock.now < finishBy, end - pending.startIndex <= 4096,
                          let line = String(data: pending[..<end], encoding: .utf8) else {
                        events.report.status = .limited
                        break
                    }
                    events.consume(line)
                    pending.removeSubrange(...end)
                    if events.report.status == .limited { break }
                }
            }
            if events.report.status == .limited { return events.report }
            if pending.count > 4096 && !Task.isCancelled { events.report.status = .limited; return events.report }
        }
        events.report.status = .stopped
        return events.report
    }
}
