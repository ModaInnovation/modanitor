import AppKit
import XCTest
@testable import modaNitor

final class FileTraceTests: XCTestCase {
    private let app = "/Applications/Editor.app"
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    private func file(_ name: String) throws -> (path: String, fd: Int32) {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(name)
        let fd = open(url.path, O_CREAT | O_EXCL | O_RDWR, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        addTeardownBlock {
            close(fd)
            unlink(url.path)
            rmdir(url.deletingLastPathComponent().path)
        }
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        XCTAssertEqual(fcntl(fd, F_GETPATH, &path), 0)
        return (String(cString: path), fd)
    }

    private func reading(_ pid: pid_t) throws -> ProcessReading {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        XCTAssertEqual(proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size), size)
        return process(pid, try XCTUnwrap(Sampler.executablePath(pid)), uid: getuid(),
                       started: info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec)
    }

    private func event(_ call: String, _ detail: String, time: String = "10:20:30", thread: UInt64? = nil) -> String {
        var tid: UInt64 = 0
        pthread_threadid_np(nil, &tid)
        let gap = String(repeating: " ", count: call == "chdir" ? 34 : 8)
        return "\(time).123456  \(call)\(gap)\(detail)                     0.000012 W An.Editor 2.\(thread ?? tid)"
    }

    func testOwnerAndPIDLifetime() {
        let raw = sample([process(21, app + "/Editor", uid: getuid()),
                          process(22, "/bin/Helper", owner: 21, uid: getuid()),
                          process(23, "/bin/Helper", uid: getuid()),
                          process(24, "/bin/Helper", owner: 21, uid: getuid() + 1)])
        let group = Usage.group(raw, since: nil)
        let now = Snapshot(apps: group.apps, ownerByPID: group.ownerByPID, busy: 0, pressure: .normal, swapUsed: 0,
                           totalMemory: 0, coreCount: 1, blockers: [], power: PowerState(), hot: false,
                           processesByPID: raw.processes)
        func members(_ started: UInt64?) -> [pid_t] {
            let row = started.map { DiskProcess(app: app, name: "Helper", identity: ProcessIdentity(pid: 22, started: $0)) }
            return TraceTarget(app: app, name: "Editor", process: row).members(in: now).map(\.pid).sorted()
        }
        XCTAssertEqual(members(nil), [21, 22])
        XCTAssertEqual(members(1), [22])
        XCTAssertEqual(members(2), [])
    }

    func testOpenIsNotIOAndFDReuseDoesNotMixPaths() throws {
        let (path, fd) = try file("测试 文件.db")
        let other = try file("测试 文件.db ")
        var events = TraceEvents(members: [try reading(getpid())])
        events.consume(event("open", "F=\(fd)        (RW__________)     \(path)"))
        XCTAssertTrue(events.report.rows.isEmpty)
        events.consume(event("write", "F=\(fd)  [  5]"))
        events.consume(event("WrData", "D=0x00001 B=0x1000 /dev/disk1"))
        events.consume(event("pwrite", "F=\(fd)    B=0x1000     O=0x00000000"))
        events.consume(event("read", "F=\(fd)    B=0x0", time: "10:20:31"))
        XCTAssertEqual(dup2(other.fd, fd), fd)
        events.consume(event("write", "F=\(fd)    B=0x1"))
        events.consume(event("close", "F=\(fd)"))
        events.consume(event("write", "F=\(fd)    B=0xffff"))
        events.consume(event("openat", "F=\(fd)        (R___________)     [-2]/\(other.path)"))
        events.consume(event("readv", "F=\(fd)    B=0x21"))
        events.consume(event("writev", "F=\(fd)    B=?"))
        events.consume(event("pwrite", "F=\(fd)    B=0xff", thread: .max))
        XCTAssertEqual(events.report.rows.count, 2)
        let first = try XCTUnwrap(events.report.rows.values.first { $0.id.path == path })
        XCTAssertEqual(first.read.calls, 1)
        XCTAssertEqual(first.read.bytes, 0)
        XCTAssertEqual(first.write.calls, 1)
        XCTAssertEqual(first.write.bytes, 4096)
        XCTAssertEqual(first.last, "10:20:31")
        let second = try XCTUnwrap(events.report.rows.values.first { $0.id.path == other.path })
        XCTAssertEqual(second.read.bytes, 33)
        XCTAssertNil(second.write.bytes)
        XCTAssertEqual(events.report.unattributed, 3)
        for ascending in [false, true] {
            XCTAssertTrue(TraceColumn.writeBytes.before(first, second, ascending: ascending))
        }
        XCTAssertTrue(TraceColumn.readBytes.before(second, first, ascending: false))
        events.consume("fs_usage: buffer overrun, events generated too quickly")
        XCTAssertEqual(events.report.status, .limited)
    }

    func testReopenKeepsOnlyWritesVerifiedBeforeClose() throws {
        let (path, fd) = try file("db")
        let opened = event("open", "F=\(fd) (RW_____________)  \(path)")
        var events = TraceEvents(members: [try reading(getpid())])
        func closed() -> String {
            var now = timeval(), local = tm()
            gettimeofday(&now, nil)
            localtime_r(&now.tv_sec, &local)
            let stamp = String(format: "%02d:%02d:%02d.%06d", local.tm_hour, local.tm_min, local.tm_sec, now.tv_usec)
            return event("close", "F=\(fd)").replacingOccurrences(of: "10:20:30.123456", with: stamp)
        }
        let queued = closed()
        events.consume(opened)
        for _ in 0..<160 { events.consume(event("pwrite", "F=\(fd) B=0x1000")) }
        XCTAssertEqual(events.report.rows.values.first?.write.bytes, 655360)
        let live = closed()
        let next = open(path, O_RDWR)
        XCTAssertGreaterThanOrEqual(next, 0)
        XCTAssertEqual(dup2(next, fd), fd)
        close(next)

        let overlapping = live.replacingOccurrences(of: "0.000012 W", with: "30.000000 W")
        for (end, retained) in [(live, 160), (queued, 0), (overlapping, 0)] {
            var trace = events
            trace.consume(end)
            trace.consume(opened)
            trace.consume(event("pwrite", "F=\(fd) B=0x8"))
            let row = try XCTUnwrap(trace.report.rows.values.first)
            XCTAssertEqual(row.write.calls, retained + 1)
            XCTAssertEqual(row.write.bytes, UInt64(retained * 4096 + 8))
            XCTAssertEqual(trace.report.unattributed, 160 - retained)
        }
    }

    private func directorySample(_ commands: String, startInB: Bool = false) throws -> (TraceEvents, UInt64, String) {
        let subdirectory = directory.appendingPathComponent("B")
        try FileManager.default.createDirectory(at: subdirectory, withIntermediateDirectories: true)
        let child = Process(), input = Pipe(), output = Pipe()
        child.executableURL = URL(fileURLWithPath: "/bin/bash")
        child.environment = [:]
        child.currentDirectoryURL = startInB ? subdirectory : directory
        child.arguments = ["-c", "exec 7<. 8<.. && echo init && read go && \(commands) && echo ready && read stop"]
        child.standardInput = input
        child.standardOutput = output
        let exited = DispatchSemaphore(value: 0)
        child.terminationHandler = { _ in exited.signal() }
        try child.run()
        addTeardownBlock { [directory] in
            try? input.fileHandleForWriting.close()
            XCTAssertEqual(exited.wait(timeout: .now() + 2), .success)
            try FileManager.default.removeItem(at: directory)
        }
        func receive() throws -> Data {
            let reader = output.fileHandleForReading
            var ready = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
            guard poll(&ready, 1, 2000) == 1 else { throw CocoaError(.fileReadUnknown) }
            return reader.availableData
        }
        XCTAssertEqual(try receive(), Data("init\n".utf8))
        let pid = child.processIdentifier
        var initial = TraceEvents(members: [try reading(pid)])
        initial.snapshotDescriptors()
        try input.fileHandleForWriting.write(contentsOf: Data("go\n".utf8))
        XCTAssertEqual(try receive(), Data("ready\n".utf8))
        var tid: UInt64 = 0
        XCTAssertEqual(proc_pidinfo(pid, 28, 0, &tid, 8), 8)
        return (initial, tid, try XCTUnwrap(DevAttribution.workingDirectory(for: pid)))
    }

    func testParentAndTrailingSlashRequireTheKernelDirectory() throws {
        let (initial, tid, base) = try directorySample("cd .. && exec 5>db", startInB: true)
        for path in ["..", "../", base + "/", "../B/", "link/../.."] {
            var events = initial
            events.consume(event("chdir", path, thread: tid))
            events.consume(event("open", "F=5 (RWC__E_____X___)  db", thread: tid))
            events.consume(event("pwrite", "F=5 B=0x4", thread: tid))
            if path == "../B/" || path == "link/../.." {
                XCTAssertEqual(events.report.unattributed, 1, path)
            } else {
                XCTAssertEqual(events.report.rows.values.first?.id.path, base + "/db", path)
                XCTAssertEqual(events.report.unattributed, 0, path)
            }
        }
    }

    func testRelativeOpensAfterSnapshotRequireTheCorrectDirectory() throws {
        let (initial, tid, base) = try directorySample("exec 5>'中文 db' 6>'中文 db '")
        func trial(_ call: String, _ fd: Int, _ name: String) -> TraceReport {
            var events = initial
            events.consume(event(call, "F=\(fd)        (RWC__E_____X___)  \(name)", thread: tid))
            events.consume(event("pwrite", "F=\(fd)    B=0x4", thread: tid))
            return events.report
        }
        for (fd, name) in [(5, "中文 db"), (6, "中文 db ")] {
            for result in [trial("open", fd, "中文 db"), trial("openat", fd, "[-2]/./中文 db"),
                           trial("openat", fd, "[7]/中文 db ")] {
                XCTAssertEqual(result.rows.count, 1)
                XCTAssertEqual(result.rows.values.first?.id.path, base + "/" + name)
                XCTAssertEqual(result.rows.values.first?.write.bytes, 4)
                XCTAssertEqual(result.unattributed, 0)
            }
        }
        for result in [trial("open", 5, "other/中文 db"), trial("openat", 5, "[8]/中文 db"),
                       trial("openat", 6, "[5]/中文 db "), trial("openat", 6, "中文 db ")] {
            XCTAssertTrue(result.rows.isEmpty)
            XCTAssertEqual(result.unattributed, 1)
        }
    }

    func testQueuedRelativeOpensRequireDirectoryAndFileLifetimes() throws {
        let (snapshot, tid, base) = try directorySample("""
            exec 5>db && printf 1234 >&5 && exec 5>&- 7<&- &&
            cd B && exec 7<. 5>db 6>' db' && printf 12345678 >&5
            """)
        let change = event("chdir", base, thread: tid)
        let reopen = event("open", "F=7 (R______________)  \(base)", thread: tid)
        for call in ["open", "openat"] {
            var events = snapshot
            let detail = "F=5 (RWC__E_____X___)  " + (call == "openat" ? "[7]/db" : "db")
            events.consume(event(call, detail, thread: tid))
            events.consume(event("pwrite", "F=5 B=0x4", thread: tid))
            XCTAssertTrue(events.report.rows.isEmpty)
            events.consume(event("close", "F=5", thread: tid))
            if call == "openat" { events.consume(event("close", "F=7", thread: tid)) }
            events.consume(call == "open" ? change : reopen)
            events.consume(event(call, detail, thread: tid))
            events.consume(event("pwrite", "F=5 B=0x8", thread: tid))
            XCTAssertEqual(events.report.rows.values.first?.id.path, base + "/db")
            XCTAssertEqual(events.report.rows.values.first?.write.bytes, 8)
            XCTAssertEqual(events.report.unattributed, 1)
        }

        var events = snapshot
        events.consume(change)
        for name in ["db ", "db"] {
            events.consume(event("open", "F=5 (RWC__E_____X___)  \(name)", thread: tid))
            events.consume(event("pwrite", "F=5 B=0x8", thread: tid))
            if name == "db " { events.consume(event("close", "F=5", thread: tid)) }
        }
        events.consume(event("open", "F=6 (RWC__E_____X___)   db", thread: tid))
        events.consume(event("pwrite", "F=6 B=0x4", thread: tid))
        XCTAssertEqual(events.report.rows.count, 2)
        XCTAssertEqual(events.report.rows.values.first { $0.id.path == base + "/db" }?.write.bytes, 8)
        XCTAssertEqual(events.report.rows.values.first { $0.id.path == base + "/ db" }?.write.bytes, 4)
        XCTAssertEqual(events.report.unattributed, 1)
    }

    func testUnavailableReplacedAndSpecialFilesAreUnattributed() throws {
        let (path, fd) = try file("短时文件")
        let special = open("/dev/null", O_WRONLY)
        defer { close(special) }
        XCTAssertGreaterThanOrEqual(special, 0)
        var events = TraceEvents(members: [try reading(getpid())])
        events.snapshotDescriptors()
        events.consume(event("write", "F=\(special) B=0x1"))
        events.consume(event("open", "F=\(special) (W____) /dev/null"))
        events.consume(event("write", "F=\(special) B=0x1"))
        XCTAssertEqual(unlink(path), 0)
        let replacement = try file("短时文件")
        XCTAssertEqual(dup2(replacement.fd, fd), fd)
        events.consume(event("write", "F=\(fd) B=0x1"))
        let closed = dup(fd)
        XCTAssertEqual(close(closed), 0)
        events.consume(event("open", "F=\(closed) (W____) \(path)"))
        events.consume(event("write", "F=\(closed) B=0x1"))
        XCTAssertTrue(events.report.rows.isEmpty)
        XCTAssertEqual(events.report.unattributed, 4)
        events.consume(event("open", "F=\(replacement.fd) (W____) \(path)"))
        events.consume(event("dup2", "F=\(replacement.fd)   F=\(fd)"))
        events.consume(event("write", "F=\(fd) B=0x1"))
        XCTAssertEqual(events.report.rows.values.first?.write.calls, 1)
    }

    func testRepeatedOverwriteOnExistingDescriptor() throws {
        let (path, fd) = try file("小 文件")
        let data = [UInt8](repeating: 42, count: 4096)
        XCTAssertEqual(write(fd, data, data.count), data.count)
        var events = TraceEvents(members: [try reading(getpid())])
        events.snapshotDescriptors()
        for _ in 0..<8 {
            let count = pwrite(fd, data, data.count, 0)
            XCTAssertEqual(count, data.count)
            events.consume(event("pwrite", "F=\(fd)  B=0x\(String(count, radix: 16)) O=0x00000000"))
        }
        let row = try XCTUnwrap(events.report.rows.values.first { $0.id.path == path })
        XCTAssertEqual(lseek(fd, 0, SEEK_END), 4096)
        XCTAssertEqual(row.write.calls, 8)
        XCTAssertEqual(row.write.bytes, 32768)
        XCTAssertEqual(row.read.calls, 0)
    }

    private func sleeper(output: Int32? = nil) throws -> (Process, TraceSession) {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["10"]
        if let output { child.standardOutput = FileHandle(fileDescriptor: output, closeOnDealloc: false) }
        try child.run()
        return (child, TraceSession(members: [try reading(child.processIdentifier)]))
    }

    func testSameNamedProcessesUseTheirOwnThreadsAndFDs() throws {
        let outputs = try (0..<3).map { try file("file \($0)") }
        let children = try outputs.map { try sleeper(output: $0.fd).0 }
        defer { for child in children { child.terminate() } }
        let members = try children.prefix(2).map { try reading($0.processIdentifier) }
        var events = TraceEvents(members: members)
        for (index, child) in children.enumerated() {
            var thread: UInt64 = 0
            // XNU 的 PROC_PIDLISTTHREADIDS 只用于取得测试子进程的真实线程 ID。
            XCTAssertEqual(proc_pidinfo(child.processIdentifier, 28, 0, &thread, 8), 8)
            events.consume(event("open", "F=1   (RW____)  \(outputs[index].path)", thread: thread))
            events.consume(event("write", "F=1   B=0x100", thread: thread))
        }
        XCTAssertEqual(events.report.rows.count, 2)
        for (index, member) in members.enumerated() {
            let key = TraceFile(path: outputs[index].path, process: "sleep", pid: member.pid)
            XCTAssertEqual(events.report.rows[key]?.write.bytes, 256)
        }
        XCTAssertEqual(events.report.unattributed, 1)
    }

    func testSplitRecordsAndEarlyDisconnectKeepObservedCounts() async throws {
        let (path, fd) = try file("测试 文件")
        let (child, session) = try sleeper(output: fd)
        defer { child.terminate() }
        var tid: UInt64 = 0
        XCTAssertEqual(proc_pidinfo(child.processIdentifier, 28, 0, &tid, 8), 8)
        var sockets = [Int32](repeating: -1, count: 2)
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets), 0)
        let peer = sockets[0], writer = sockets[1]
        defer { close(peer); close(writer) }
        let started = expectation(description: "started")
        let worker = Task.detached {
            await session.collect(peer) { _ in started.fulfill() }
        }
        await fulfillment(of: [started], timeout: 2)
        let open = event("open", "F=1      (RW___________)    \(path)", thread: tid)
        let writeCall = event("pwrite", "F=1   B=0x1000     O=0x00000000", thread: tid)
        let bytes = Array((open + "\n" + String(repeating: writeCall + "\n", count: 128)).utf8)
        let split = try XCTUnwrap(bytes.firstIndex { $0 > 127 }) + 1
        for chunk in [bytes[..<split], bytes[split...]] {
            XCTAssertEqual(write(writer, Array(chunk), chunk.count), chunk.count)
        }
        shutdown(writer, SHUT_WR)
        let report = await worker.value
        XCTAssertEqual(report.status, .failed)
        XCTAssertEqual(report.rows.values.first?.id.path, path)
        XCTAssertEqual(report.rows.values.first?.write.calls, 128)
        XCTAssertEqual(report.rows.values.first?.write.bytes, 128 * 4096)
    }

    func testDeadlineCountsOnlyCompleteQueuedRecordsOnce() async throws {
        let (_, fd) = try file("末段")
        let (child, session) = try sleeper(output: fd)
        defer { child.terminate() }
        var tid: UInt64 = 0
        XCTAssertEqual(proc_pidinfo(child.processIdentifier, 28, 0, &tid, 8), 8)
        let line = event("pwrite", "F=1 B=0x10", thread: tid) + "\n"
        for suffix in ["", String(line.prefix(12))] {
            var pair = [Int32](repeating: -1, count: 2)
            XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair), 0)
            defer { close(pair[0]); close(pair[1]) }
            let bytes = Array((String(repeating: line, count: 32) + suffix).utf8)
            XCTAssertEqual(send(pair[1], bytes, bytes.count, MSG_DONTWAIT), bytes.count)
            let report = await session.collect(pair[0], duration: .zero) { _ in XCTFail() }
            XCTAssertEqual(report.status, suffix.isEmpty ? .completed : .limited)
            XCTAssertEqual(report.rows.values.first?.write.calls, 32)
            XCTAssertEqual(report.rows.values.first?.write.bytes, 512)
            var byte: UInt8 = 0
            XCTAssertEqual(read(pair[1], &byte, 1), 1)
            XCTAssertEqual(recv(pair[1], &byte, 1, MSG_DONTWAIT), 0)
        }
    }

    func testCancelDuringAuthorizationStopsLauncher() async throws {
        let (child, session) = try sleeper()
        defer { child.terminate() }
        let pending = expectation(description: "pending")
        let launcher = Process()
        let exited = expectation(description: "launcher exited")
        launcher.terminationHandler = { _ in exited.fulfill() }
        launcher.executableURL = URL(fileURLWithPath: "/bin/sleep")
        launcher.arguments = ["10"]
        let worker = Task.detached {
            await session.run(authorize: { _ in
                try launcher.run()
                pending.fulfill()
                return launcher
            }) { _ in XCTFail() }
        }
        await fulfillment(of: [pending], timeout: 2)
        worker.cancel()
        let report = await worker.value
        XCTAssertEqual(report.status, .stopped)
        await fulfillment(of: [exited], timeout: 2)
        guard !launcher.isRunning else { return XCTFail("授权替身仍在运行") }
        XCTAssertEqual(launcher.terminationReason, .uncaughtSignal)
        XCTAssertTrue(child.isRunning)
    }

    @MainActor func testAuthorizationIsRestrictedAndDenialCleansUp() async throws {
        let (child, session) = try sleeper()
        defer { child.terminate() }
        XCTAssertTrue(session.alive)
        XCTAssertNil(session.authorization(path: "/tmp/invalid'; exit"))
        XCTAssertNil(TraceSession(members: []).authorization(path: "/tmp/ok"))
        let script = try XCTUnwrap(session.authorization(path: "/tmp/test"))
        XCTAssertTrue(script.contains("/usr/bin/fs_usage -w -t 30 \(child.processIdentifier) "))
        XCTAssertTrue(NSAppleScript(source: script)?.compileAndReturnError(nil) == true)
        var path: String?
        let report = await session.run(authorize: { script in
            path = script.components(separatedBy: "zsocket -d 9 ").last?.components(separatedBy: " ").first
            return try Process.run(URL(fileURLWithPath: "/usr/bin/false"), arguments: [])
        }) { _ in XCTFail() }
        XCTAssertEqual(report.status, .denied)
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(path)))
    }

    func testStopTimeoutAndExitWithRealChildAndSocket() async throws {
        let (child, session) = try sleeper()
        defer { if child.isRunning { child.terminate() } }
        for reason in [TraceStatus.stopped, .completed, .exited] {
            var sockets = [Int32](repeating: -1, count: 2)
            XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets), 0)
            let peer = sockets[0]
            defer { close(sockets[1]) }
            let ready = expectation(description: "connected")
            let worker = Task.detached {
                defer { close(peer) }
                return await session.collect(peer, duration: reason == .completed ? .milliseconds(150) : .seconds(3)) { report in
                    if report.status == .running(30) { ready.fulfill() }
                }
            }
            await fulfillment(of: [ready], timeout: 2)
            if reason == .stopped { worker.cancel() }
            if reason == .exited { child.terminate() }
            let result = await worker.value
            XCTAssertEqual(result.status, reason)
            var byte: UInt8 = 0
            XCTAssertEqual(read(sockets[1], &byte, 1), 1)
            XCTAssertEqual(read(sockets[1], &byte, 1), 0)
        }
    }
}
