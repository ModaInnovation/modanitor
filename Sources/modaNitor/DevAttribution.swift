import Darwin
import Foundation

enum DevToolKind: String, CaseIterable, Equatable, Sendable {
    case claude, codex, opencode, next, vite, uv, python, node, qemu, tart, swift, cargo, go

    var displayName: String {
        switch self {
        case .claude: "Claude"; case .codex: "Codex"; case .opencode: "OpenCode"
        case .next: "Next.js"; case .vite: "Vite"; case .uv: "uv"
        case .python: "Python"; case .node: "Node.js"; case .qemu: "QEMU"
        case .tart: "Tart"; case .swift: "Swift"; case .cargo: "Cargo"; case .go: "Go"
        }
    }
}

struct DevToolMatch: Equatable, Sendable { let kind: DevToolKind; let label: String }

struct ListeningPort: Hashable, Comparable, Sendable {
    let port: UInt16
    let isLocalhost: Bool
    var displayText: String { isLocalhost ? "localhost:\(port)" : ":\(port)" }
    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.port != rhs.port ? lhs.port < rhs.port : (lhs.isLocalhost && !rhs.isLocalhost)
    }
}

struct AttributedProcess: Identifiable, Equatable, Sendable {
    let process: ProcessReading
    let kind: DevToolKind
    let label: String
    var ports: [ListeningPort]
    let cwd: String?
    let shortCWD: String?
    let canStop: Bool

    var id: ProcessIdentity { ProcessIdentity(pid: process.pid, started: process.started) }
    var pid: pid_t { process.pid }
    var started: UInt64 { process.started }
    var memory: UInt64 { process.memory }
}

/// 仅在用户展开应用详情时按需通过 libproc 读取同用户子进程信息，不启动子进程。
enum DevAttribution {
    private static let wrapperNames: Set<String> = [
        "node", "nodejs", "bun", "deno", "npm", "npx", "pnpm", "yarn", "uv", "uvx", "env", "bash", "zsh", "sh",
    ]
    private static let swiftNames: Set<String> = ["swift", "swiftc", "swift-frontend", "swift-build", "swift-test", "swift-package"]
    private static let subcommands: Set<String> = ["run", "exec", "dlx", "x", "task", "tool"]
    private static let inlineFlags: Set<String> = ["-e", "--eval", "-p", "--print", "-c", "--check", "-lc"]
    private static let valueFlags: [String: Set<String>] = [
        "node": ["-r", "--require", "--import", "--loader", "--experimental-loader", "--env-file", "--conditions", "-C", "--input-type", "--title", "--config"],
        "uv": ["--project", "--directory", "--python", "-p", "--with", "--from", "--index", "--index-url", "--extra-index-url", "--group", "--extra", "--env-file", "--package"],
        "npm": ["--prefix", "--workspace", "-w", "--package", "-p", "-C", "--config"],
        "env": ["-u", "-C", "-S"],
        "python": ["-W", "-X", "--check-hash-based-pycs"],
    ]

    static func isCandidateExecutable(_ path: String) -> Bool {
        let exe = Usage.baseName(path).lowercased()
        return wrapperNames.contains(exe) || matchSpecificTool(path) != nil || directKind(for: exe) != nil
    }

    static func classify(path: String, arguments: [String] = []) -> DevToolMatch? {
        if let specific = matchSpecificTool(path) { return DevToolMatch(kind: specific, label: specific.displayName) }
        if let arg0 = arguments.first?.lowercased(), arg0.hasPrefix("next-server") {
            return DevToolMatch(kind: .next, label: DevToolKind.next.displayName)
        }
        let exe = Usage.baseName(path).lowercased()
        if isWrapperOrRuntime(exe),
           let target = targetToken(for: exe, arguments: Array(arguments.dropFirst())),
           let nested = matchSpecificTool(target) {
            return DevToolMatch(kind: nested, label: nested.displayName)
        }
        guard let kind = directKind(for: exe) else { return nil }
        return DevToolMatch(kind: kind, label: enrichedLabel(kind: kind, arguments: arguments) ?? kind.displayName)
    }

    static func workingDirectory(for pid: pid_t) -> String? {
        guard pid > 0 else { return nil }
        var vnode = proc_vnodepathinfo()
        let actual = proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &vnode, Int32(MemoryLayout<proc_vnodepathinfo>.stride))
        return parseWorkingDirectory(from: vnode, returnSize: actual)
    }

    static func parseWorkingDirectory(from vnode: proc_vnodepathinfo, returnSize: Int32) -> String? {
        guard returnSize == Int32(MemoryLayout<proc_vnodepathinfo>.stride) else { return nil }
        let raw = withUnsafeBytes(of: vnode.pvi_cdir.vip_path) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return raw.isEmpty ? nil : raw
    }

    static func listeningPorts(for pid: pid_t) -> [ListeningPort] {
        guard pid > 0 else { return [] }
        let needed = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0), stride = MemoryLayout<proc_fdinfo>.stride
        guard needed > 0 else { return [] }
        let maxFDs = 16384
        var count = min(max(Int(needed) / stride + 32, 32), maxFDs)
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: count)
        var actual = fds.withUnsafeMutableBytes { proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count)) }
        if actual > 0 && Int(actual) >= fds.count * stride && count < maxFDs {
            count = min(count * 2, maxFDs)
            fds = [proc_fdinfo](repeating: proc_fdinfo(), count: count)
            actual = fds.withUnsafeMutableBytes { proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count)) }
        }
        guard actual > 0 else { return [] }
        let expected = Int32(MemoryLayout<socket_fdinfo>.stride)
        var byPort: [UInt16: Bool] = [:]
        for fd in fds.prefix(min(Int(actual) / stride, fds.count)) where fd.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
            var info = socket_fdinfo()
            let size = proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &info, expected)
            if let found = parseListeningTCPPort(from: info, returnSize: size) {
                byPort[found.port] = (byPort[found.port] ?? false) || found.isLocalhost
            }
        }
        return byPort.map { ListeningPort(port: $0.key, isLocalhost: $0.value) }.sorted()
    }

    static func parseListeningTCPPort(from info: socket_fdinfo, returnSize: Int32) -> ListeningPort? {
        guard returnSize == Int32(MemoryLayout<socket_fdinfo>.stride), info.psi.soi_kind == Int32(SOCKINFO_TCP),
              info.psi.soi_family == AF_INET || info.psi.soi_family == AF_INET6 else { return nil }
        let tcp = info.psi.soi_proto.pri_tcp
        guard tcp.tcpsi_state == TSI_S_LISTEN else { return nil }
        let port = UInt16(bigEndian: UInt16(truncatingIfNeeded: tcp.tcpsi_ini.insi_lport))
        guard port > 0 else { return nil }
        let isLocalhost: Bool
        if info.psi.soi_family == AF_INET || tcp.tcpsi_ini.insi_vflag == UInt8(INI_IPV4) {
            let ip = UInt32(bigEndian: tcp.tcpsi_ini.insi_laddr.ina_46.i46a_addr4.s_addr)
            isLocalhost = ip == 0 || (ip >> 24) == 127
        } else {
            isLocalhost = withUnsafeBytes(of: tcp.tcpsi_ini.insi_laddr.ina_6) { raw -> Bool in
                guard raw.count == 16 else { return false }
                if raw.allSatisfy({ $0 == 0 }) || (raw[..<15].allSatisfy({ $0 == 0 }) && raw[15] == 1) { return true }
                let v4Mapped = raw[..<10].allSatisfy({ $0 == 0 }) && raw[10] == 0xFF && raw[11] == 0xFF
                return v4Mapped && ((raw[12] == 0 && raw[13] == 0 && raw[14] == 0 && raw[15] == 0) || raw[12] == 127)
            }
        }
        return ListeningPort(port: port, isLocalhost: isLocalhost)
    }

    static func shortPath(_ path: String, home: String = NSHomeDirectory()) -> String? {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let base = home.count > 1 && home.hasSuffix("/") ? String(home.dropLast()) : home
        if !base.isEmpty && trimmed == base { return "~" }
        if !base.isEmpty && base != "/" && trimmed.hasPrefix(base + "/") {
            let rest = String(trimmed.dropFirst(base.count + 1)), parts = rest.split(separator: "/")
            return parts.count > 3 ? "~/…/" + parts.suffix(2).joined(separator: "/") : "~/" + rest
        }
        let parts = trimmed.split(separator: "/")
        return parts.count > 3 ? "/…/" + parts.suffix(2).joined(separator: "/") : trimmed
    }

    /// 严格限定为同用户、非系统、归属该应用且非主负责进程的子进程。
    static func canTerminate(_ process: ProcessReading, in app: AppUsage, ownerByPID: [pid_t: String], myUID: uid_t = getuid(), myPID: pid_t = getpid()) -> Bool {
        process.pid > 1 && process.pid != myPID && process.uid == myUID && !app.isSystem
            && !Usage.isSystemPath(process.path) && ownerByPID[process.pid] == app.id
            && !app.leaders.contains { $0.pid == process.pid }
    }

    static func terminate(
        _ process: ProcessReading, in app: AppUsage, ownerByPID: [pid_t: String], myUID: uid_t = getuid(), myPID: pid_t = getpid(),
        isAlive: (pid_t, UInt64) -> Bool = Sampler.isAlive, sendSignal: (pid_t, Int32) -> Int32 = Darwin.kill,
        lastError: () -> Int32 = { errno }
    ) -> Bool {
        guard canTerminate(process, in: app, ownerByPID: ownerByPID, myUID: myUID, myPID: myPID) else { return false }
        guard isAlive(process.pid, process.started) else { return true }
        return sendSignal(process.pid, SIGTERM) == 0 || lastError() == ESRCH
    }

    static func inspect(
        app: AppUsage, processes: [pid_t: ProcessReading], ownerByPID: [pid_t: String], myUID: uid_t = getuid(), myPID: pid_t = getpid(),
        home: String = NSHomeDirectory(), arguments: (pid_t) -> [String] = Sampler.arguments,
        workingDirectory: (pid_t) -> String? = workingDirectory, listeningPorts: (pid_t) -> [ListeningPort] = listeningPorts
    ) -> [AttributedProcess] {
        processes.values.compactMap { process -> AttributedProcess? in
            guard ownerByPID[process.pid] == app.id, process.uid == myUID, process.pid > 1, process.pid != myPID,
                  !Usage.isSystemPath(process.path), !process.path.contains(".app/Contents/MacOS/"),
                  isCandidateExecutable(process.path) else { return nil }
            let exe = Usage.baseName(process.path).lowercased()
            let args = (isWrapperOrRuntime(exe) || isPython(exe)) ? arguments(process.pid) : []
            guard let match = classify(path: process.path, arguments: args) else { return nil }
            let cwd = workingDirectory(process.pid)
            return AttributedProcess(
                process: process, kind: match.kind, label: match.label, ports: listeningPorts(process.pid),
                cwd: cwd, shortCWD: cwd.flatMap { shortPath($0, home: home) },
                canStop: canTerminate(process, in: app, ownerByPID: ownerByPID, myUID: myUID, myPID: myPID)
            )
        }.sorted { (!$0.ports.isEmpty != !$1.ports.isEmpty) ? !$0.ports.isEmpty : ($0.memory, $1.pid) > ($1.memory, $0.pid) }
    }

    private static func isWrapperOrRuntime(_ exe: String) -> Bool { wrapperNames.contains(exe) }
    private static func isPython(_ exe: String) -> Bool { exe == "python" || exe == "python3" || isVersioned(exe, prefix: "python") }
    private static func isVersioned(_ exe: String, prefix: String) -> Bool {
        guard exe.hasPrefix(prefix), let first = exe.dropFirst(prefix.count).first, first.isASCII && first.isNumber else { return false }
        return exe.dropFirst(prefix.count).allSatisfy { $0.isASCII && ($0.isNumber || $0 == ".") }
    }

    private static func flagsFor(_ exe: String) -> Set<String> {
        if exe == "nodejs" { return valueFlags["node"] ?? [] }
        if ["npx", "pnpm", "yarn", "bun", "deno"].contains(exe) { return valueFlags["npm"] ?? [] }
        if exe == "uvx" { return valueFlags["uv"] ?? [] }
        return valueFlags[isPython(exe) ? "python" : exe] ?? []
    }

    private static func targetToken(for exe: String, arguments args: [String], depth: Int = 0) -> String? {
        guard depth < 2 else { return nil }
        let skipsValue = flagsFor(exe)
        let allowsSubcommand = ["npm", "npx", "pnpm", "yarn", "bun", "deno", "uv", "uvx"].contains(exe)
        var skippedSubcommand = false, i = 0
        while i < args.count {
            let token = args[i]
            if token == "--" { return args.indices.contains(i + 1) ? args[i + 1] : nil }
            if inlineFlags.contains(token) || token.hasPrefix("--eval=") || token.hasPrefix("--print=") { return nil }
            if token.hasPrefix("-") {
                i += skipsValue.contains(token) ? 2 : 1
                continue
            }
            if exe == "env" && token.contains("=") { i += 1; continue }
            if allowsSubcommand && !skippedSubcommand && subcommands.contains(token.lowercased()) {
                skippedSubcommand = true; i += 1; continue
            }
            if exe == "env", matchSpecificTool(token) == nil {
                let nextExe = Usage.baseName(token).lowercased()
                if isWrapperOrRuntime(nextExe) { return targetToken(for: nextExe, arguments: Array(args[(i + 1)...]), depth: depth + 1) }
            }
            return token
        }
        return nil
    }

    private static func matchSpecificTool(_ rawToken: String) -> DevToolKind? {
        let lower = rawToken.lowercased(), base = Usage.baseName(lower)
        if base == "claude" || base == "claude-code" || lower.contains("/claude-code/") || lower.contains("/claude/versions/") { return .claude }
        if base == "codex" || base.hasPrefix("codex-") || lower.contains("/@openai/codex/") || lower.contains("/codex/") { return .codex }
        if base == "opencode" || base == "open-code" { return .opencode }
        if base == "next" || base.hasPrefix("next-server") || base.hasPrefix("next-router") || lower.contains("/next/dist/") { return .next }
        if base == "vite" || base == "vite.js" || lower.contains("/vite/bin/vite") { return .vite }
        return nil
    }

    private static func directKind(for exe: String) -> DevToolKind? {
        if exe == "uv" || exe == "uvx" { return .uv }
        if isPython(exe) { return .python }
        if exe == "node" || exe == "nodejs" { return .node }
        if exe == "qemu" || exe.hasPrefix("qemu-") { return .qemu }
        if exe == "tart" { return .tart }
        if swiftNames.contains(exe) { return .swift }
        if exe == "cargo" { return .cargo }
        return (exe == "go" || exe == "gopls" || isVersioned(exe, prefix: "go")) ? .go : nil
    }

    private static func enrichedLabel(kind: DevToolKind, arguments: [String]) -> String? {
        let args = Array(arguments.dropFirst())
        if kind == .python {
            let skips = flagsFor("python"); var i = 0
            while i < args.count {
                let token = args[i]
                if token == "-c" { return nil }
                if token == "-m" { return args.indices.contains(i + 1) ? "\(kind.displayName) · \(args[i + 1])" : nil }
                if token.hasPrefix("-") { i += skips.contains(token) ? 2 : 1; continue }
                return (token.contains("/") || token.contains(".")) ? "\(kind.displayName) · \(Usage.baseName(token))" : nil
            }
            return nil
        }
        guard kind == .node, let script = targetToken(for: "node", arguments: args),
              script.contains("/") || script.contains(".") else { return nil }
        return "\(kind.displayName) · \(Usage.baseName(script))"
    }
}
