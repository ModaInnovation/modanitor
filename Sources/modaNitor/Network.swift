import Darwin
import Foundation
import os
import SystemConfiguration

struct IPAddress: Hashable, Sendable {
    let bytes: [UInt8]

    init?(bytes: [UInt8]) {
        // IPv4 映射地址统一按 IPv4 归类。
        if bytes.count == 16, bytes[..<10].allSatisfy({ $0 == 0 }), bytes[10] == 0xFF, bytes[11] == 0xFF {
            self.bytes = Array(bytes[12...])
        } else {
            guard bytes.count == 4 || bytes.count == 16 else { return nil }
            self.bytes = bytes
        }
    }

    init?(_ text: String) {
        let bare = text.prefix { $0 != "%" }
        var v4 = in_addr(), v6 = in6_addr()
        if inet_pton(AF_INET, String(bare), &v4) == 1 {
            self.init(bytes: withUnsafeBytes(of: v4) { Array($0) })
        } else if inet_pton(AF_INET6, String(bare), &v6) == 1 {
            self.init(bytes: withUnsafeBytes(of: v6) { Array($0) })
        } else {
            return nil
        }
    }

    var isV4: Bool { bytes.count == 4 }
    var isUnspecified: Bool { bytes.allSatisfy { $0 == 0 } }
    var isLoopback: Bool { isV4 ? bytes[0] == 127 : bytes.dropLast().allSatisfy { $0 == 0 } && bytes[15] == 1 }
    var isLinkLocal: Bool { isV4 ? bytes[0] == 169 && bytes[1] == 254 : bytes[0] == 0xFE && bytes[1] & 0xC0 == 0x80 }
    var isMulticast: Bool { isV4 ? bytes[0] & 0xF0 == 0xE0 || bytes == [255, 255, 255, 255] : bytes[0] == 0xFF }
    /// 含运营商级 NAT 的 100.64/10，Tailscale 也用这一段。
    var isPrivate: Bool {
        guard isV4 else { return bytes[0] & 0xFE == 0xFC }
        return bytes[0] == 10 || (bytes[0] == 172 && bytes[1] & 0xF0 == 16) || (bytes[0] == 192 && bytes[1] == 168)
            || (bytes[0] == 100 && bytes[1] & 0xC0 == 64)
    }
    /// 198.18/15 不会出现在公网上，代理的 TUN 模式常用它代替真实地址。
    var isProxyPlaceholder: Bool { isV4 && bytes[0] == 198 && bytes[1] & 0xFE == 18 }

    var text: String {
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        return inet_ntop(isV4 ? AF_INET : AF_INET6, bytes, &buffer, socklen_t(buffer.count)) == nil ? "" : String(cString: buffer)
    }
}

struct IPNetwork: Hashable, Sendable {
    let address: IPAddress
    let prefix: Int

    func contains(_ other: IPAddress) -> Bool {
        guard other.bytes.count == address.bytes.count else { return false }
        let whole = prefix / 8, rest = prefix % 8
        guard address.bytes.prefix(whole) == other.bytes.prefix(whole) else { return false }
        guard rest > 0 else { return true }
        let mask = UInt8(truncatingIfNeeded: 0xFF << (8 - rest))
        return address.bytes[whole] & mask == other.bytes[whole] & mask
    }
}

enum LinkKind: String, Sendable {
    case wifi, ethernet, bridge, hotspot, virtual, tunnel, peer, loopback, hidden

    init(name: String, isWiFi: Bool) {
        let base = name.prefix { !$0.isNumber }
        switch base {
        case "lo": self = .loopback
        case "utun", "tun", "tap", "ipsec", "ppp", "wg": self = .tunnel
        case "vmenet", "vmnet", "vnic", "feth": self = .virtual
        // 系统为虚拟机和共享网络建的桥从 100 开始编号，bridge0 是雷雳网桥。
        case "bridge": self = (Int(name.dropFirst(6)) ?? 0) >= 100 ? .virtual : .bridge
        case "awdl", "llw", "nan": self = .peer
        case "ap": self = .hotspot
        case "en": self = isWiFi ? .wifi : .ethernet
        default: self = .hidden
        }
    }
}

struct NetworkLink: Identifiable, Equatable, Sendable {
    let name: String
    let kind: LinkKind
    let title: String
    let running: Bool
    var networks: [IPNetwork] = []
    var received: UInt64 = 0
    var sent: UInt64 = 0

    var id: String { name }
    /// 只有链路本地地址的隧道是系统服务自用的，不当成 VPN。
    var isRoutable: Bool { networks.contains { !$0.address.isLinkLocal && !$0.address.isLoopback } }
}

struct NetworkRoute: Hashable, Sendable {
    let destination: IPNetwork
    let gateway: IPAddress?
    let link: String
    let scoped: Bool

    var isDefault: Bool { destination.prefix == 0 }
}

struct SystemProxy: Hashable, Sendable {
    let kind: String
    let host: String
    let port: Int

    var isLocal: Bool { host == "localhost" || IPAddress(host)?.isLoopback == true }
}

struct Endpoint: Hashable, Sendable {
    let address: IPAddress?
    let port: Int?

    init(address: IPAddress?, port: Int?) {
        self.address = address
        self.port = port
    }

    /// nettop 的 IPv4 用冒号隔开端口，IPv6 用最后一个点。
    init(_ text: Substring, v6: Bool) {
        guard let split = text.lastIndex(of: v6 ? "." : ":") else {
            address = nil
            port = nil
            return
        }
        address = IPAddress(String(text[..<split]))
        port = Int(text[text.index(after: split)...])
    }
}

struct NetworkConnection: Hashable, Sendable {
    let pid: pid_t
    let process: String
    let transport: String
    let local: Endpoint
    let remote: Endpoint
    let link: String
    let state: String
    var received: UInt64
    var sent: UInt64

    var isListening: Bool { state == "Listen" }
}

/// 一条连接最终走向哪里。
enum NetworkZone: String, CaseIterable, Sendable {
    case local, proxy, virtual, tunnel, peer, lan, upstream, internet
}

struct NetworkTopology: Equatable, Sendable {
    var links: [NetworkLink] = []
    var routes: [NetworkRoute] = []
    var dns: [IPAddress] = []
    var proxies: [SystemProxy] = []
    var connections: [NetworkConnection] = []
    /// 本机代理给出的真实目标，按来源端口对应到应用的连接。
    var sites: [String: ProxySite] = [:]

    func site(of connection: NetworkConnection) -> ProxySite? { sites.isEmpty ? nil : sites[connection.source] }

    /// 系统实际使用的出口，限定网卡的默认路由只作备用。
    var defaultRoute: NetworkRoute? {
        let all = routes.filter { $0.isDefault && $0.gateway?.isLinkLocal != true }
        return all.first { !$0.scoped && $0.destination.address.isV4 } ?? all.first { !$0.scoped }
    }

    /// 监听系统代理端口的进程。它自己的连接才是真正的出口流量。
    var proxyPIDs: Set<pid_t> {
        let ports = Set(proxies.filter(\.isLocal).map(\.port))
        return Set(connections.filter { $0.isListening && $0.local.port.map(ports.contains) == true }.map(\.pid))
    }

    func zone(of connection: NetworkConnection) -> NetworkZone? {
        guard !connection.isListening, let remote = connection.remote.address, !remote.isUnspecified else { return nil }
        if remote.isLoopback {
            let viaProxy = proxies.contains { $0.isLocal && $0.port == connection.remote.port }
            return viaProxy ? .proxy : .local
        }
        if remote.isProxyPlaceholder { return .proxy }
        // 连到本机自己的地址不会离开这台 Mac。
        if links.contains(where: { $0.networks.contains { $0.address == remote } }) { return .local }
        let link = links.first { $0.name == connection.link }
        switch link?.kind {
        case .tunnel: return .tunnel
        case .virtual, .hotspot: return .virtual
        case .peer: return .peer
        default: break
        }
        if remote.isLinkLocal || remote.isMulticast || link?.networks.contains(where: { $0.contains(remote) }) == true { return .lan }
        return remote.isPrivate ? .upstream : .internet
    }
}

enum NetworkReader {
    // 不取 interface 列：nettop 查网卡名要多花约十倍处理器时间，改由本机地址推出。
    static let nettopArguments = ["-L", "0", "-s", "\(Int(NettopStream.interval))", "-x", "-n", "-J", "state,bytes_in,bytes_out"]

    /// 列名对不上说明系统改了格式，宁可报读不到，也不显示错位的数据。
    static func parse(_ output: String, links: [NetworkLink] = []) -> NetworkReading? {
        var lines = output.split(whereSeparator: \.isNewline)
        guard let header = lines.first, header.hasSuffix(",state,bytes_in,bytes_out,") else { return nil }
        lines.removeFirst()
        let owners = Dictionary(links.flatMap { link in link.networks.map { ($0.address, link.name) } }, uniquingKeysWith: { first, _ in first })
        var owner: (pid: pid_t, name: String)?
        var result = NetworkReading(), known: [NetworkConnection.Key: Int] = [:]
        for line in lines {
            // 进程名里可能有逗号，所以从右往左取固定的三列。
            let fields = line.split(separator: ",", omittingEmptySubsequences: false).dropLast()
            guard fields.count >= 4 else { continue }
            let columns = Array(fields.suffix(3)), title = fields.dropLast(3).joined(separator: ",")
            guard let arrow = title.range(of: "<->"), let space = title.firstIndex(of: " "),
                  ["tcp4", "tcp6", "udp4", "udp6"].contains(title[..<space]) else {
                owner = title.lastIndex(of: ".").flatMap { dot in
                    pid_t(title[title.index(after: dot)...]).map { ($0, String(title[..<dot])) }
                }
                if let owner {
                    result.processes[owner.pid] = NetworkReading.Counter(name: owner.name, received: UInt64(columns[1]) ?? 0, sent: UInt64(columns[2]) ?? 0)
                }
                continue
            }
            guard let owner else { continue }
            let transport = title[..<space], v6 = transport.hasSuffix("6")
            let near = title[title.index(after: space)..<arrow.lowerBound], local = Endpoint(near, v6: v6)
            // 链路本地地址自带网卡名，如 fe80::1%utun4.1025。
            let zone = near.firstIndex(of: "%").map { String(near[near.index(after: $0)...].prefix { $0 != "." }) }
            let item = NetworkConnection(
                pid: owner.pid, process: owner.name, transport: String(transport.dropLast()),
                local: local,
                remote: Endpoint(title[arrow.upperBound...], v6: v6),
                link: zone ?? local.address.flatMap { owners[$0] } ?? "", state: String(columns[0]),
                received: UInt64(columns[1]) ?? 0, sent: UInt64(columns[2]) ?? 0)
            // 同一进程可有多条地址完全相同的 UDP 记录。不合并的话，两次读数会配错对，凭空多出流量。
            if let index = known[item.key] {
                result.connections[index].received += item.received
                result.connections[index].sent += item.sent
            } else {
                known[item.key] = result.connections.count
                result.connections.append(item)
            }
        }
        return result
    }

    private static let knownTitles = OSAllocatedUnfairLock<(names: [String], titles: [String: (title: String, isWiFi: Bool)])>(initialState: ([], [:]))

    /// 网卡名称查询较慢，网卡没有增减就沿用。
    private static func titles() -> [String: (title: String, isWiFi: Bool)] {
        var names: [String] = []
        if let list = if_nameindex() {
            var item = list
            while let name = item.pointee.if_name { names.append(String(cString: name)); item += 1 }
            if_freenameindex(list)
        }
        if let known = knownTitles.withLock({ $0.names == names && !names.isEmpty ? $0.titles : nil }) { return known }
        let found = readTitles()
        knownTitles.withLock { $0 = (names, found) }
        return found
    }

    private static func readTitles() -> [String: (title: String, isWiFi: Bool)] {
        var titles: [String: (title: String, isWiFi: Bool)] = [:]
        for item in SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] ?? [] {
            guard let name = SCNetworkInterfaceGetBSDName(item) as String? else { continue }
            titles[name] = (SCNetworkInterfaceGetLocalizedDisplayName(item) as String? ?? name,
                            SCNetworkInterfaceGetInterfaceType(item) == kSCNetworkInterfaceTypeIEEE80211)
        }
        return titles
    }

    static func links() -> [NetworkLink] {
        let titles = titles()
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { return [] }
        defer { freeifaddrs(head) }
        let counters = parseCounters(dump(family: 0, operation: NET_RT_IFLIST2))
        var order: [String] = [], found: [String: NetworkLink] = [:]
        for item in sequence(first: head, next: { $0?.pointee.ifa_next }).compactMap({ $0?.pointee }) {
            let name = String(cString: item.ifa_name)
            if found[name] == nil {
                let known = titles[name], count = counters[Int(if_nametoindex(name))]
                let kind = LinkKind(name: name, isWiFi: known?.isWiFi == true)
                order.append(name)
                found[name] = NetworkLink(name: name, kind: kind, title: known?.title ?? name,
                                          running: item.ifa_flags & UInt32(IFF_UP) != 0 && item.ifa_flags & UInt32(IFF_RUNNING) != 0,
                                          received: count?.received ?? 0, sent: count?.sent ?? 0)
            }
            guard let address = item.ifa_addr.flatMap({ Self.address(bytes($0)) }) else { continue }
            let full = address.bytes.count * 8
            let prefix = item.ifa_netmask.map { prefixLength(bytes($0), v4: address.isV4) } ?? full
            found[name]?.networks.append(IPNetwork(address: address, prefix: prefix))
        }
        return order.compactMap { found[$0] }.filter { $0.kind != .hidden }
    }

    static func routes() -> [NetworkRoute] {
        [AF_INET, AF_INET6].flatMap { family in
            parseRoutes(dump(family: family, operation: NET_RT_DUMP)) { index in
                var name = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
                return if_indextoname(UInt32(index), &name) == nil ? nil : String(cString: name)
            }
        }
    }

    static func dns() -> [IPAddress] {
        let value = SCDynamicStoreCopyValue(nil, "State:/Network/Global/DNS" as CFString) as? [String: Any]
        return (value?["ServerAddresses"] as? [String] ?? []).compactMap { IPAddress($0) }
    }

    static func proxies(_ settings: [String: Any]? = SCDynamicStoreCopyProxies(nil) as? [String: Any]) -> [SystemProxy] {
        guard let settings else { return [] }
        return ["HTTP", "HTTPS", "SOCKS"].compactMap { kind in
            guard settings["\(kind)Enable"] as? Int == 1, let host = settings["\(kind)Proxy"] as? String,
                  let port = settings["\(kind)Port"] as? Int else { return nil }
            return SystemProxy(kind: kind, host: host, port: port)
        }
    }

    // MARK: - 内核表

    private static func dump(family: Int32, operation: Int32) -> [UInt8] {
        var mib = [CTL_NET, PF_ROUTE, 0, family, operation, 0]
        for _ in 0..<3 {
            var size = 0
            guard sysctl(&mib, 6, nil, &size, nil, 0) == 0, size > 0 else { return [] }
            // 两次调用之间表可能变长，多留一些空间。
            size += size / 4 + 1024
            var buffer = [UInt8](repeating: 0, count: size)
            if sysctl(&mib, 6, &buffer, &size, nil, 0) == 0 { return Array(buffer.prefix(size)) }
            guard errno == ENOMEM else { return [] }
        }
        return []
    }

    private static func messages(_ data: [UInt8], _ body: (UnsafeRawBufferPointer) -> Void) {
        data.withUnsafeBytes { raw in
            var offset = 0
            while offset + 4 <= raw.count {
                let length = Int(raw.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
                guard length >= 4, offset + length <= raw.count else { return }
                body(UnsafeRawBufferPointer(rebasing: raw[offset..<offset + length]))
                offset += length
            }
        }
    }

    private static func parseCounters(_ data: [UInt8]) -> [Int: (received: UInt64, sent: UInt64)] {
        var result: [Int: (received: UInt64, sent: UInt64)] = [:]
        messages(data) { raw in
            guard raw[3] == UInt8(RTM_IFINFO2), raw.count >= MemoryLayout<if_msghdr2>.size else { return }
            let message = raw.loadUnaligned(as: if_msghdr2.self)
            result[Int(message.ifm_index)] = (message.ifm_data.ifi_ibytes, message.ifm_data.ifi_obytes)
        }
        return result
    }

    static func parseRoutes(_ data: [UInt8], linkName: (Int) -> String?) -> [NetworkRoute] {
        var result: [NetworkRoute] = []
        let header = MemoryLayout<rt_msghdr>.size
        messages(data) { raw in
            guard raw.count >= header else { return }
            let message = raw.loadUnaligned(as: rt_msghdr.self)
            var parts: [Int: [UInt8]] = [:], cursor = header
            for index in 0..<8 where message.rtm_addrs & (1 << index) != 0 && cursor < raw.count {
                let size = Int(raw[cursor])
                parts[index] = Array(raw[cursor..<min(cursor + size, raw.count)])
                cursor += size == 0 ? 4 : (size + 3) & ~3
            }
            guard let destination = parts[Int(RTAX_DST)].flatMap(address), !destination.isMulticast,
                  let link = linkName(Int(message.rtm_index)) else { return }
            let prefix = if message.rtm_flags & RTF_HOST == 0, let mask = parts[Int(RTAX_NETMASK)] {
                prefixLength(mask, v4: destination.isV4)
            } else {
                destination.isUnspecified ? 0 : destination.bytes.count * 8
            }
            let gateway = message.rtm_flags & RTF_GATEWAY != 0 ? parts[Int(RTAX_GATEWAY)].flatMap(address) : nil
            result.append(NetworkRoute(destination: IPNetwork(address: destination, prefix: prefix), gateway: gateway,
                                       link: link, scoped: message.rtm_flags & RTF_IFSCOPE != 0))
        }
        return result
    }

    private static func bytes(_ address: UnsafeMutablePointer<sockaddr>) -> [UInt8] {
        Array(UnsafeRawBufferPointer(start: address, count: Int(address.pointee.sa_len)))
    }

    /// 端口在两种地址里都紧跟在地址族后面。
    static func endpoint(_ raw: [UInt8]) -> Endpoint {
        Endpoint(address: address(raw), port: raw.count >= 4 ? Int(raw[2]) << 8 | Int(raw[3]) : nil)
    }

    private static func address(_ raw: [UInt8]) -> IPAddress? {
        guard raw.count >= 2 else { return nil }
        switch Int32(raw[1]) {
        case AF_INET:
            // 内核会省掉末尾的零。
            let value = Array(raw.dropFirst(4).prefix(4))
            return IPAddress(bytes: value + [UInt8](repeating: 0, count: 4 - value.count))
        case AF_INET6:
            var value = Array(raw.dropFirst(8).prefix(16))
            value += [UInt8](repeating: 0, count: 16 - value.count)
            // 链路本地地址的第 3、4 字节被内核借去存网卡编号。
            if value[0] == 0xFE, value[1] & 0xC0 == 0x80 { value[2] = 0; value[3] = 0 }
            return IPAddress(bytes: value)
        default:
            return nil
        }
    }

    private static func prefixLength(_ mask: [UInt8], v4: Bool) -> Int {
        mask.dropFirst(v4 ? 4 : 8).prefix(v4 ? 4 : 16).reduce(0) { $0 + $1.nonzeroBitCount }
    }
}
