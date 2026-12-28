import AppKit
import XCTest
@testable import modaNitor

final class FileTraceTests: XCTestCase {
    private let app = "/Applications/Editor.app"
    private let path = "/tmp/测试 文件/Small Cache.db"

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
        return "\(time).123456  \(call)        \(detail)                     0.000012 W An.Editor 2.\(thread ?? tid)"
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
        var events = TraceEvents(members: [try reading(getpid())])
        events.consume(event("open", "F=4        (RW__________)     \(path)"))
        XCTAssertTrue(events.report.rows.isEmpty)
        events.consume(event("write", "F=4  [  5]"))
        events.consume(event("WrData", "D=0x00001 B=0x1000 /dev/disk1"))
        events.consume(event("pwrite", "F=4    B=0x1000     O=0x00000000"))
        events.consume(event("read", "F=4    B=0x0", time: "10:20:31"))
        events.consume(event("close", "F=4"))
        events.consume(event("write", "F=4    B=0xffff"))
        events.consume(event("openat", "F=4        (R___________)     [-2]//tmp/另一个.txt"))
        events.consume(event("readv", "F=4    B=0x21"))
        events.consume(event("writev", "F=4    B=?"))
        events.consume(event("pwrite", "F=4    B=0xff", thread: .max))
        let first = try XCTUnwrap(events.report.rows.values.first { $0.id.path == path })
        XCTAssertEqual(first.read.calls, 1)
        XCTAssertEqual(first.read.bytes, 0)
        XCTAssertEqual(first.write.calls, 1)
        XCTAssertEqual(first.write.bytes, 4096)
        XCTAssertEqual(first.last, "10:20:31")
        let second = try XCTUnwrap(events.report.rows.values.first { $0.id.path == "/tmp/另一个.txt" })
        XCTAssertEqual(second.read.bytes, 33)
        XCTAssertNil(second.write.bytes)
        XCTAssertEqual(events.report.unattributed, 2)
        for ascending in [false, true] {
            XCTAssertTrue(TraceColumn.writeBytes.before(first, second, ascending: ascending))
        }
        XCTAssertTrue(TraceColumn.readBytes.before(second, first, ascending: false))
        events.consume("fs_usage: buffer overrun, events generated too quickly")
        XCTAssertEqual(events.report.status, .limited)
    }

    func testRepeatedOverwriteOnExistingDescriptor() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("小 文件 \(UUID())")
        let fd = open(url.path, O_CREAT | O_EXCL | O_RDWR, 0o600)
        guard fd >= 0 else { return XCTFail("open") }
        defer { close(fd); unlink(url.path) }
        let data = [UInt8](repeating: 42, count: 4096)
        XCTAssertEqual(write(fd, data, data.count), data.count)
        var events = TraceEvents(members: [try reading(getpid())])
        events.snapshotDescriptors()
        for _ in 0..<8 {
            let count = pwrite(fd, data, data.count, 0)
            XCTAssertEqual(count, data.count)
            events.consume(event("pwrite", "F=\(fd)  B=0x\(String(count, radix: 16)) O=0x00000000"))
        }
        let row = try XCTUnwrap(events.report.rows.values.first { $0.id.path.hasSuffix(url.lastPathComponent) })
        XCTAssertEqual(lseek(fd, 0, SEEK_END), 4096)
        XCTAssertEqual(row.write.calls, 8)
        XCTAssertEqual(row.write.bytes, 32768)
        XCTAssertEqual(row.read.calls, 0)
    }

    private func sleeper() throws -> (Process, TraceSession) {
        let child = try Process.run(URL(fileURLWithPath: "/bin/sleep"), arguments: ["10"])
        return (child, TraceSession(members: [try reading(child.processIdentifier)]))
    }

    func testSameNamedProcessesUseTheirOwnThreadsAndFDs() throws {
        let children = try (0..<3).map { _ in try sleeper().0 }
        defer { for child in children { child.terminate() } }
        let members = try children.prefix(2).map { try reading($0.processIdentifier) }
        var events = TraceEvents(members: members)
        for (index, child) in children.enumerated() {
            var thread: UInt64 = 0
            // XNU 的 PROC_PIDLISTTHREADIDS 只用于取得测试子进程的真实线程 ID。
            XCTAssertEqual(proc_pidinfo(child.processIdentifier, 28, 0, &thread, 8), 8)
            events.consume(event("open", "F=5   (RW____)  /tmp/file \(index)", thread: thread))
            events.consume(event("write", "F=5   B=0x100", thread: thread))
        }
        XCTAssertEqual(events.report.rows.count, 2)
        for (index, member) in members.enumerated() {
            let key = TraceFile(path: "/tmp/file \(index)", process: "sleep", pid: member.pid)
            XCTAssertEqual(events.report.rows[key]?.write.bytes, 256)
        }
        XCTAssertEqual(events.report.unattributed, 1)
    }

    func testSplitRecordsAndEarlyDisconnectKeepObservedCounts() async throws {
        let (child, session) = try sleeper()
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
        let open = event("open", "F=8      (RW___________)    \(path)", thread: tid)
        let writeCall = event("pwrite", "F=8   B=0x1000     O=0x00000000", thread: tid)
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

    func testCancelDuringAuthorizationStopsLauncher() async throws {
        let (child, session) = try sleeper()
        defer { child.terminate() }
        let pending = expectation(description: "pending")
        let launcher = Process()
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
        launcher.waitUntilExit()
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
            if reason == .exited { child.terminate(); child.waitUntilExit() }
            let result = await worker.value
            XCTAssertEqual(result.status, reason)
            var byte: UInt8 = 0
            XCTAssertEqual(read(sockets[1], &byte, 1), 1)
            XCTAssertEqual(read(sockets[1], &byte, 1), 0)
        }
    }
}
