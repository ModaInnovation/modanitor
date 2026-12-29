import Foundation
import ModaAppCore
import os

struct Traffic: Equatable, Sendable {
    var down = 0.0
    var up = 0.0

    var total: Double { down + up }

    static func + (a: Self, b: Self) -> Self { Self(down: a.down + b.down, up: a.up + b.up) }
}

struct ContainerNetwork: Equatable, Sendable {
    let name: String
    let subnets: [String]
    let containers: [String]
}

struct TraceHop: Equatable, Sendable {
    let index: Int
    let address: IPAddress?
    let milliseconds: Double?
}

struct PublicExit: Equatable, Sendable {
    let address: String
    let country: String?
}

struct OutsideProbe: Equatable, Sendable {
    let target: String
    let hops: [TraceHop]
    let direct: PublicExit?
    let proxied: PublicExit?
}

/// 代理转发的一条连接实际去了哪里。
struct ProxySite: Equatable, Sendable {
    let host: String
    let port: Int?
    let address: IPAddress?
    /// 使用的代理线路。
    let line: String
    let rule: String

    var isDirect: Bool { line == "DIRECT" }
}

/// 线路图右侧的一个目标。经代理的按主域名合并，直连的只有地址。
struct NetworkSite: Identifiable, Equatable, Sendable {
    enum Kind: Sendable { case named, address, unknown, others }

    let id: String
    let name: String
    let kind: Kind
    var connections: [NetworkConnection] = []
    var traffic = Traffic()
    /// 正在访问它的应用，流量多的在前。
    var apps: [String] = []
    var facts: [MapFact] = []
    /// 所在国家或地区，连接多的在前。
    var codes: [String] = []

    var node: MapNode {
        MapNode(id: id, tier: .internet, symbol: "", title: name, detail: tr("\(connections.count) 条连接", connections.count == 1 ? "1 connection" : "\(connections.count) connections"),
                connections: connections, traffic: traffic, facts: facts, factsTitle: facts.isEmpty ? nil : tr("域名与代理线路", "Hosts and proxy lines"), codes: codes)
    }

    /// ponytail: 只认常见的两段后缀（如 com.cn、co.uk），遇到合并过头的后缀再换成完整的公共后缀表。
    static func mainDomain(_ host: String) -> String {
        let parts = host.split(separator: ".")
        guard IPAddress(host) == nil, parts.count > 2 else { return host }
        let second = ["com", "co", "net", "org", "gov", "edu", "ac"].contains(parts[parts.count - 2]) && parts[parts.count - 1].count == 2
        return parts.suffix(second ? 3 : 2).joined(separator: ".")
    }
}

/// 系统自带命令的读取与解析。
enum NetworkCommand {
    static func run(_ path: String, _ arguments: [String], timeout: Double) -> String? {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: path)
        task.arguments = arguments
        task.environment = ["LC_ALL": "C"]
        // nettop 的输入端若是空设备会空转并占满处理器，这里给它一个一直没有数据的管道。
        let input = Pipe(), output = Pipe()
        task.standardInput = input
        task.standardOutput = output
        task.standardError = FileHandle.nullDevice
        guard (try? task.run()) != nil else { return nil }
        let watchdog = DispatchWorkItem { if task.isRunning { task.terminate() } }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: watchdog)
        let data = output.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        watchdog.cancel()
        withExtendedLifetime(input) {}
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - 代理的目标站点

    /// 应用只连到本机代理，真实目标只有代理知道。mihomo 系的客户端在启动参数里给出只读查询用的本机套接字。
    static func proxySites(_ pids: Set<pid_t>) -> [String: ProxySite] {
        sockets(pids).filter(isTrusted).reduce(into: [:]) { result, socket in
            guard let text = run("/usr/bin/curl", ["-s", "--max-time", "2", "--max-filesize", "16777216", "--unix-socket", socket, "http://localhost/connections"], timeout: 4) else { return }
            result.merge(parseSites(Data(text.utf8))) { first, _ in first }
        }
    }

    private static let knownSockets = OSAllocatedUnfairLock<(pids: Set<pid_t>, paths: [String])>(initialState: ([], []))

    /// 代理进程不变就不用再查启动参数。
    private static func sockets(_ pids: Set<pid_t>) -> [String] {
        guard !pids.isEmpty else { return [] }
        if let paths = knownSockets.withLock({ $0.pids == pids ? $0.paths : nil }) { return paths }
        guard let output = run("/bin/ps", ["-ww", "-o", "uid=,args=", "-p", pids.map(String.init).joined(separator: ",")], timeout: 3) else { return [] }
        let paths = output.split(separator: "\n").compactMap { controlSocket($0) }
        knownSockets.withLock { $0 = (pids, paths) }
        return paths
    }

    /// 启动参数由那个进程说了算，所以只连当前用户或系统自己的套接字，不跟随符号链接。
    static func isTrusted(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFSOCK && (info.st_uid == getuid() || info.st_uid == 0)
    }

    /// 每行是用户编号加启动参数。其他用户的进程不采信。
    static func controlSocket(_ line: Substring, user: uid_t = getuid()) -> String? {
        let arguments = line.drop { $0 == " " }
        guard let owner = uid_t(arguments.prefix { $0 != " " }), owner == user || owner == 0 else { return nil }
        guard let flag = arguments.range(of: "-ext-ctl-unix ") else { return nil }
        let rest = arguments[flag.upperBound...]
        return String(rest[..<(rest.range(of: " -")?.lowerBound ?? rest.endIndex)]).trimmingCharacters(in: .whitespaces)
    }

    /// 线路名常以国旗开头，界面里不显示表情符号。
    private static func plain(_ line: String) -> String {
        let text = String(String.UnicodeScalarView(line.unicodeScalars.filter { !$0.properties.isEmojiPresentation && $0.value != 0xFE0F })).trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? line : text
    }

    static func parseSites(_ data: Data) -> [String: ProxySite] {
        struct Report: Decodable {
            struct Item: Decodable {
                struct Metadata: Decodable {
                    let network, sourceIP, sourcePort: String
                    let host, sniffHost, destinationIP, destinationPort, remoteDestination: String?
                }
                let metadata: Metadata
                let chains: [String]?
                let rule: String?
            }
            let connections: [Item]?
        }
        return ((try? JSONDecoder().decode(Report.self, from: data))?.connections ?? []).reduce(into: [:]) { result, item in
            let meta = item.metadata
            guard let source = IPAddress(meta.sourceIP), let host = [meta.host, meta.sniffHost, meta.destinationIP].compactMap({ $0 }).first(where: { !$0.isEmpty }) else { return }
            // 直连时 remoteDestination 是真实地址；走代理时它是代理节点，不能当成目标。
            let direct = item.chains?.first == "DIRECT" ? meta.remoteDestination.flatMap { IPAddress($0) } : nil
            result["\(meta.network) \(source.text) \(meta.sourcePort)"] = ProxySite(
                host: host, port: meta.destinationPort.flatMap(Int.init), address: direct ?? meta.destinationIP.flatMap { IPAddress($0) },
                line: plain(item.chains?.first ?? ""), rule: item.rule ?? "")
        }
    }

    // MARK: - 容器

    static func containerNetworks(home: String = NSHomeDirectory()) -> [ContainerNetwork] {
        let sockets = ["/.docker/run/docker.sock", "/.orbstack/run/docker.sock", "/.colima/default/docker.sock"].map { home + $0 }
        return sockets.filter(FileManager.default.fileExists).flatMap { socket -> [ContainerNetwork] in
            func get(_ path: String) -> Data? {
                run("/usr/bin/curl", ["-s", "--max-time", "2", "--unix-socket", socket, "http://localhost\(path)"], timeout: 4).map { Data($0.utf8) }
            }
            guard let networks = get("/networks"), let containers = get("/containers/json") else { return [] }
            return parseContainers(networks: networks, containers: containers)
        }
    }

    static func parseContainers(networks: Data, containers: Data) -> [ContainerNetwork] {
        struct Network: Decodable {
            struct IPAM: Decodable {
                struct Config: Decodable { let Subnet: String? }
                let Config: [Config]?
            }
            let Name: String
            let IPAM: IPAM?
        }
        struct Container: Decodable {
            struct Settings: Decodable {
                struct Empty: Decodable {}
                let Networks: [String: Empty]?
            }
            let Names: [String]
            let NetworkSettings: Settings?
        }
        let running = (try? JSONDecoder().decode([Container].self, from: containers)) ?? []
        return ((try? JSONDecoder().decode([Network].self, from: networks)) ?? []).compactMap { network in
            let subnets = (network.IPAM?.Config ?? []).compactMap(\.Subnet)
            guard !subnets.isEmpty else { return nil }
            let members = running.filter { $0.NetworkSettings?.Networks?[network.Name] != nil }
                .compactMap { $0.Names.first.map { String($0.drop { $0 == "/" }) } }.sorted()
            return ContainerNetwork(name: network.Name, subnets: subnets, containers: members)
        }.sorted { ($0.containers.count, $1.name) > ($1.containers.count, $0.name) }
    }

    // MARK: - 只在用户点按后执行

    static func outside(dns: [IPAddress], proxies: [SystemProxy]) -> OutsideProbe {
        let target = dns.first { !$0.isPrivate && !$0.isLoopback && !$0.isLinkLocal && $0.isV4 }?.text ?? "1.1.1.1"
        let trace = run("/usr/sbin/traceroute", ["-n", "-q", "1", "-w", "1", "-m", "15", target], timeout: 20) ?? ""
        let proxy = proxies.first.map { "\($0.kind == "SOCKS" ? "socks5h" : "http")://\($0.host):\($0.port)" }
        return OutsideProbe(target: target, hops: parseTrace(trace), direct: exit(["--noproxy", "*"]),
                            proxied: proxy.flatMap { exit(["--proxy", $0]) })
    }

    static func parseTrace(_ text: String) -> [TraceHop] {
        text.split(separator: "\n").compactMap { line in
            let words = line.split(separator: " ")
            guard words.count >= 2, let index = Int(words[0]) else { return nil }
            return TraceHop(index: index, address: IPAddress(String(words[1])), milliseconds: words.count >= 3 ? Double(words[2]) : nil)
        }
    }

    private static func exit(_ route: [String]) -> PublicExit? {
        run("/usr/bin/curl", ["-s", "--max-time", "6"] + route + ["https://www.cloudflare.com/cdn-cgi/trace"], timeout: 8).flatMap(parseExit)
    }

    static func parseExit(_ text: String) -> PublicExit? {
        let pairs = text.split(separator: "\n").compactMap { line -> (String, String)? in
            let parts = line.split(separator: "=", maxSplits: 1)
            return parts.count == 2 ? (String(parts[0]), String(parts[1])) : nil
        }
        let values = Dictionary(pairs, uniquingKeysWith: { first, _ in first })
        guard let address = values["ip"], IPAddress(address) != nil else { return nil }
        return PublicExit(address: address, country: values["loc"])
    }
}

struct MapFact: Equatable, Sendable {
    let title: String
    let value: String
    var codes: [String] = []
}

struct MapNode: Identifiable, Equatable, Sendable {
    enum Tier: Int, CaseIterable, Sendable { case internet, carrier, upstream, gateway, link, host, virtual }

    let id: String
    let tier: Tier
    let symbol: String
    let title: String
    var detail = ""
    var connections: [NetworkConnection] = []
    var traffic = Traffic()
    var facts: [MapFact] = []
    var factsTitle: String?
    /// 网络里正在运行的容器数。
    var members = 0
    var codes: [String] = []
}

/// 线路图左侧的一个应用，直连和经代理的连接分开算。
struct Passenger: Identifiable, Equatable, Sendable {
    static let others = "others"

    let id: String
    let name: String
    var direct: [NetworkConnection] = []
    var proxied: [NetworkConnection] = []
    var directRate = Traffic()
    var proxiedRate = Traffic()

    var total: Double { directRate.total + proxiedRate.total }
    var nodeID: String { "app.\(id)" }

    mutating func merge(_ other: Self) {
        direct += other.direct
        proxied += other.proxied
        directRate = directRate + other.directRate
        proxiedRate = proxiedRate + other.proxiedRate
    }
}

/// 画图用的节点，全部由读数推出，不猜没有读到的设备。
struct NetworkMap: Equatable, Sendable {
    static let host = "host", proxy = "proxy", direct = "direct", proxied = "proxied"
    static let carrier = "carrier", upstream = "upstream", gateway = "gateway"

    var nodes: [MapNode] = []
    /// 默认出口所在网卡的节点。
    var primaryLink: String?
    private var proxyPIDs: Set<pid_t> = []
    private var sites: [String: ProxySite] = [:]
    private var probed = false

    subscript(id: String?) -> MapNode? { nodes.first { $0.id == id } }

    /// 途中只有一个网关时没什么可看，收进网卡详情；有上级内网或探测过外网时才展开整段路径。
    var showsPath: Bool { probed || self[Self.upstream] != nil }

    /// 不在主线上的网络，画成从本机分出的支线。
    var branches: [MapNode] { nodes.filter { ($0.tier == .link || $0.tier == .virtual) && $0.id != primaryLink } }

    /// 按当前流量排序的应用，超出的合并成一行。代理程序本身是线路上的一站，不算应用。
    /// pinned 里的应用保持原来的顺序，避免鼠标下的那一行突然换人。
    func passengers(owners: [pid_t: String], names: [String: String], limit: Int, pinned: [String] = [], rate: (NetworkConnection) -> Traffic) -> [Passenger] {
        var found: [String: Passenger] = [:]
        func add(_ list: [NetworkConnection], _ path: WritableKeyPath<Passenger, [NetworkConnection]>, _ total: WritableKeyPath<Passenger, Traffic>) {
            for item in list where !proxyPIDs.contains(item.pid) {
                let id = owners[item.pid] ?? item.process
                found[id, default: Passenger(id: id, name: names[id] ?? Usage.baseName(id))][keyPath: path].append(item)
                found[id]![keyPath: total] = found[id]![keyPath: total] + rate(item)
            }
        }
        for id in [Self.direct, Self.upstream, primaryLink] { add(self[id]?.connections ?? [], \.direct, \.directRate) }
        add(self[Self.proxy]?.connections ?? [], \.proxied, \.proxiedRate)
        // 连接断开后也先留着，否则下面的行会往上跳。
        for id in pinned where found[id] == nil { found[id] = Passenger(id: id, name: names[id] ?? Usage.baseName(id)) }
        let order = Dictionary(uniqueKeysWithValues: pinned.enumerated().map { ($1, $0) })
        let ranked = found.values.sorted { a, b in
            let left = order[a.id] ?? .max, right = order[b.id] ?? .max
            if left != right { return left < right }
            return a.total != b.total ? a.total > b.total : (a.direct.count + a.proxied.count, b.id) > (b.direct.count + b.proxied.count, a.id)
        }
        guard ranked.count > limit else { return ranked }
        let rest = ranked.count - limit + 1
        var others = Passenger(id: Passenger.others, name: tr("其他 \(rest) 个", "\(rest) others"))
        ranked.dropFirst(limit - 1).forEach { others.merge($0) }
        return ranked.prefix(limit - 1) + [others]
    }

    /// 两个出口各自到达的站点，流量多的在前，超出的合并成一行。
    func sites(owners: [pid_t: String], limit: Int, pinned: [String] = [], codes: (NetworkConnection) -> [String] = { _ in [] },
               rate: (NetworkConnection) -> Traffic) -> (proxied: [NetworkSite], direct: [NetworkSite]) {
        var found: [String: [String: NetworkSite]] = [Self.proxied: [:], Self.direct: [:]]
        func add(_ item: NetworkConnection, _ exit: String, _ name: String, _ kind: NetworkSite.Kind) {
            let id = "site.\(exit).\(name)"
            found[exit]?[id, default: NetworkSite(id: id, name: name, kind: kind)].connections.append(item)
        }
        for item in self[Self.proxy]?.connections ?? [] {
            if let site = sites[item.source] {
                let name = NetworkSite.mainDomain(site.host)
                add(item, site.isDirect ? Self.direct : Self.proxied, name, IPAddress(name) == nil ? .named : .address)
            } else {
                add(item, Self.proxied, tr("未识别的站点", "Unidentified sites"), .unknown)
            }
        }
        for item in self[Self.direct]?.connections ?? [] where !proxyPIDs.contains(item.pid) {
            add(item, Self.direct, item.remote.address?.text ?? "*", .address)
        }
        let order = Dictionary(uniqueKeysWithValues: pinned.enumerated().map { ($1, $0) })
        func ranked(_ exit: String) -> [NetworkSite] {
            (found[exit] ?? [:]).values.map { site in
                var site = site
                site.traffic = site.connections.reduce(Traffic()) { $0 + rate($1) }
                site.apps = Dictionary(grouping: site.connections) { owners[$0.pid] ?? $0.process }
                    .map { (id: $0.key, total: $0.value.reduce(0) { $0 + rate($1).total }) }
                    .sorted { ($0.total, $1.id) > ($1.total, $0.id) }.map(\.id)
                var hosts: [String: MapFact] = [:], counts: [String: Int] = [:]
                for item in site.connections {
                    let found = codes(item)
                    found.forEach { counts[$0, default: 0] += 1 }
                    guard let target = sites[item.source] else { continue }
                    let known = hosts[target.host]?.codes ?? []
                    hosts[target.host] = MapFact(title: target.host, value: target.isDirect ? tr("规则直连", "Direct by rule") : target.line,
                                                 codes: known + found.filter { !known.contains($0) })
                }
                site.codes = counts.sorted { ($0.value, $1.key) > ($1.value, $0.key) }.map(\.key)
                site.facts = hosts.values.sorted { $0.title < $1.title }
                return site
            }.sorted { a, b in
                let left = order[a.id] ?? .max, right = order[b.id] ?? .max
                if left != right { return left < right }
                return a.traffic.total != b.traffic.total ? a.traffic.total > b.traffic.total : (a.connections.count, b.id) > (b.connections.count, a.id)
            }
        }
        func capped(_ list: [NetworkSite], _ exit: String, _ limit: Int) -> [NetworkSite] {
            guard list.count > limit else { return list }
            let rest = list.dropFirst(limit - 1)
            var others = NetworkSite(id: "site.\(exit).others", name: tr("其他 \(rest.count) 个", "\(rest.count) others"), kind: .others)
            others.connections = rest.flatMap(\.connections)
            others.traffic = rest.reduce(Traffic()) { $0 + $1.traffic }
            others.codes = rest.flatMap(\.codes).reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
            return list.prefix(limit - 1) + [others]
        }
        let proxied = ranked(Self.proxied), direct = ranked(Self.direct), half = limit / 2
        return (capped(proxied, Self.proxied, max(half, limit - direct.count)), capped(direct, Self.direct, max(limit - half, limit - proxied.count)))
    }

    func nodes(in tier: MapNode.Tier) -> [MapNode] { nodes.filter { $0.tier == tier } }

    init() {}

    init(_ topology: NetworkTopology, rates: [NetworkConnection.Key: Traffic] = [:], linkRates: [String: Traffic] = [:],
         containers: [ContainerNetwork] = [], outside: OutsideProbe? = nil) {
        let zones = Dictionary(grouping: topology.connections.compactMap { item in topology.zone(of: item).map { (zone: $0, item: item) } },
                               by: \.zone).mapValues { $0.map(\.item) }
        let proxyPIDs = topology.proxyPIDs
        self.proxyPIDs = proxyPIDs
        sites = topology.sites
        probed = outside != nil
        let route = topology.defaultRoute
        func traffic(_ list: [NetworkConnection]) -> Traffic { list.reduce(Traffic()) { $0 + (rates[$1.key] ?? Traffic()) } }
        func count(_ list: [NetworkConnection]) -> String { tr("\(list.count) 条连接", list.count == 1 ? "1 connection" : "\(list.count) connections") }
        func add(_ id: String, _ tier: MapNode.Tier, _ symbol: String, _ title: String, _ detail: String,
                 _ list: [NetworkConnection] = [], traffic total: Traffic? = nil, facts: [MapFact] = [], factsTitle: String? = nil, members: Int = 0) {
            nodes.append(MapNode(id: id, tier: tier, symbol: symbol, title: title, detail: detail, connections: list,
                                 traffic: total ?? traffic(list), facts: facts, factsTitle: factsTitle, members: members))
        }
        func exitText(_ exit: PublicExit?) -> String? { exit.map { [$0.address, $0.country].compactMap { $0 }.joined(separator: " · ") } }

        // 外网
        let internet = zones[.internet] ?? [], hasProxy = !topology.proxies.isEmpty
        // 代理按规则直接放行的连接，出口仍是本地网络。
        let released = Set(topology.sites.values.filter(\.isDirect).compactMap { site in site.address.map { "\($0.text) \(site.port ?? 0)" } })
        func isDirect(_ item: NetworkConnection) -> Bool {
            !proxyPIDs.contains(item.pid) || released.contains("\(item.remote.address?.text ?? "") \(item.remote.port ?? 0)")
        }
        let direct = internet.filter(isDirect), viaProxy = internet.filter { !isDirect($0) }
        add(Self.direct, .internet, "globe", tr("直连", "Direct"), exitText(outside?.direct) ?? count(direct), direct,
            facts: exitText(outside?.direct).map { [MapFact(title: tr("出口 IP", "Public IP"), value: $0)] } ?? [])
        if hasProxy {
            add(Self.proxied, .internet, "globe.badge.chevron.backward", tr("经代理", "Via proxy"),
                exitText(outside?.proxied) ?? count(viaProxy), viaProxy,
                facts: exitText(outside?.proxied).map { [MapFact(title: tr("出口 IP", "Public IP"), value: $0)] } ?? [])
        }

        // 运营商：第一个公网路由器到探测目标之前的各跳，中间不回应的也列出来。
        let hops = outside?.hops ?? []
        var carrier = hops.drop { $0.address?.isPrivate != false }.filter { $0.address?.text != outside?.target }
        while carrier.last.map({ $0.address == nil }) == true { carrier.removeLast() }
        let answered = carrier.compactMap(\.address)
        if !answered.isEmpty {
            add(Self.carrier, .carrier, "point.topleft.down.to.point.bottomright.curvepath", tr("运营商", "Carrier"),
                tr("\(carrier.count) 跳", carrier.count == 1 ? "1 hop" : "\(carrier.count) hops"),
                facts: carrier.map { hop in
                    MapFact(title: tr("第 \(hop.index) 跳", "Hop \(hop.index)"),
                            value: [hop.address?.text ?? tr("未回应", "No reply"), hop.milliseconds.map { String(format: "%.0f ms", $0) }]
                                .compactMap { $0 }.joined(separator: " · "))
                } + [MapFact(title: tr("探测目标", "Trace target"), value: outside?.target ?? "")])
        }

        // 上级内网
        let upstream = zones[.upstream] ?? []
        let privateHops = hops.compactMap(\.address).filter { $0.isPrivate && $0 != route?.gateway }
        let hasUpstream = !upstream.isEmpty || !privateHops.isEmpty
        if hasUpstream {
            add(Self.upstream, .upstream, "building.2", tr("上级内网", "Upstream"),
                privateHops.isEmpty ? count(upstream) : privateHops.map(\.text).joined(separator: "、"), upstream,
                facts: privateHops.map { MapFact(title: tr("途经路由器", "Router on path"), value: $0.text) })
        }

        // 网关与物理网卡
        if let route {
            let dns = topology.dns.map(\.text).joined(separator: "、")
            add(Self.gateway, .gateway, "wifi.router", tr("网关", "Gateway"), route.gateway?.text ?? route.link,
                facts: [MapFact(title: tr("默认出口", "Default route"), value: route.link)]
                    + (dns.isEmpty ? [] : [MapFact(title: "DNS", value: dns)]))
        }
        let lan = zones[.lan] ?? [], virtual = zones[.virtual] ?? [], tunnel = zones[.tunnel] ?? []
        func subnets(_ link: NetworkLink) -> [String] {
            (link.networks.filter(\.address.isV4) + link.networks.filter { !$0.address.isV4 }).filter { !$0.address.isLinkLocal }.map { "\($0.address.text)/\($0.prefix)" }
        }
        func linkFacts(_ link: NetworkLink) -> [MapFact] {
            var facts = [MapFact(title: tr("网卡", "Interface"), value: link.name)] + subnets(link).map { MapFact(title: tr("本机地址", "Address"), value: $0) }
            if link.name == route?.link {
                if let gateway = route?.gateway { facts.append(MapFact(title: tr("网关", "Gateway"), value: gateway.text)) }
                if !topology.dns.isEmpty { facts.append(MapFact(title: "DNS", value: topology.dns.map(\.text).joined(separator: "、"))) }
            }
            facts += topology.routes.filter { $0.link == link.name && !$0.isDefault && $0.gateway != nil }.map {
                MapFact(title: tr("路由", "Route"), value: "\($0.destination.address.text)/\($0.destination.prefix) → \($0.gateway?.text ?? link.name)")
            }
            return facts
        }
        func linkDetail(_ link: NetworkLink) -> String { subnets(link).first ?? link.name }
        let physical = topology.links.filter { [.wifi, .ethernet, .bridge].contains($0.kind) && ($0.isRoutable || $0.name == route?.link) }
        for link in physical {
            add("link.\(link.name)", .link, link.kind == .wifi ? "wifi" : "cable.connector", link.title, linkDetail(link),
                lan.filter { $0.link == link.name }, traffic: linkRates[link.name], facts: linkFacts(link))
        }

        // 本机与代理
        let listening = topology.connections.filter { $0.isListening && $0.transport == "tcp" && $0.local.address == nil }
        let open = Dictionary(grouping: listening) { $0.local.port ?? 0 }.sorted { $0.key < $1.key }
        let local = zones[.local] ?? []
        add(Self.host, .host, "laptopcomputer", tr("这台 Mac", "This Mac"), count(local), local, facts: open.map { port, list in
            MapFact(title: Set(list.map(\.process)).sorted().joined(separator: "、"), value: String(port))
        }, factsTitle: tr("对外监听的端口", "Ports listening on all interfaces"))
        if hasProxy {
            let names = Set(topology.connections.filter { proxyPIDs.contains($0.pid) }.map(\.process)).sorted().joined(separator: "、")
            let ports = Set(topology.proxies.map { $0.isLocal ? tr("端口 \(String($0.port))", "Port \(String($0.port))") : $0.host }).sorted().joined(separator: "、")
            add(Self.proxy, .host, "arrow.triangle.branch", names.isEmpty ? tr("系统代理", "System proxy") : names, ports,
                (zones[.proxy] ?? []).filter { !proxyPIDs.contains($0.pid) },
                facts: topology.proxies.map { MapFact(title: tr("\($0.kind) 代理", "\($0.kind) proxy"), value: "\($0.host):\($0.port)") })
        }

        // 虚拟网
        for link in topology.links where [.virtual, .hotspot].contains(link.kind) && link.isRoutable {
            add("link.\(link.name)", .virtual, "square.stack.3d.up", tr("虚拟机网络", "Virtual machines"), linkDetail(link),
                virtual.filter { $0.link == link.name }, traffic: linkRates[link.name], facts: linkFacts(link))
        }
        for link in topology.links where link.kind == .tunnel && link.isRoutable {
            add("link.\(link.name)", .virtual, "lock.shield", tr("VPN 隧道 \(link.name)", "VPN tunnel \(link.name)"), linkDetail(link),
                topology.connections.filter { $0.link == link.name && topology.zone(of: $0) != nil }, traffic: linkRates[link.name], facts: linkFacts(link))
        }
        for network in containers where !network.containers.isEmpty {
            add("container.\(network.name)", .virtual, "shippingbox", network.name, network.subnets.joined(separator: "、"),
                facts: network.containers.map { MapFact(title: $0, value: "") }, factsTitle: tr("运行中的容器", "Running containers"),
                members: network.containers.count)
        }
        let empty = containers.filter(\.containers.isEmpty)
        if !empty.isEmpty {
            add("container-empty", .virtual, "shippingbox", tr("空闲的容器网络", "Idle container networks"), tr("\(empty.count) 个", "\(empty.count)"),
                facts: empty.map { MapFact(title: $0.name, value: $0.subnets.joined(separator: "、")) })
        }
        let system = topology.links.filter { ($0.kind == .tunnel && !$0.isRoutable) || ($0.kind == .peer && $0.running) }
        if !system.isEmpty {
            let names = Set(system.map(\.name))
            add("system", .virtual, "point.3.connected.trianglepath.dotted", tr("系统点对点链路", "macOS peer links"),
                tr("\(system.count) 条", "\(system.count) links"), (tunnel + (zones[.peer] ?? [])).filter { names.contains($0.link) },
                facts: system.map { MapFact(title: $0.name, value: $0.kind == .peer ? tr("设备间直连", "Device to device") : tr("系统隧道", "System tunnel")) })
        }

        primaryLink = route.map { "link.\($0.link)" }
    }
}

extension NetworkConnection {
    struct Key: Hashable, Sendable {
        let pid: pid_t
        let transport: String
        let local: Endpoint
        let remote: Endpoint
    }

    /// 与代理记录对应用的来源地址。
    var source: String { "\(transport) \(local.address?.text ?? "") \(local.port ?? 0)" }

    var key: Key { Key(pid: pid, transport: transport, local: local, remote: remote) }
}

/// 流量在后台持续累计；路由、容器和线路图只在网络页打开时读取。
@MainActor
final class NetworkMonitor: ObservableObject {
    @Published private(set) var map: NetworkMap?
    @Published private(set) var connectionsUnavailable = false
    @Published private(set) var outside: OutsideProbe?
    @Published private(set) var probing = false
    private(set) var topology = NetworkTopology()
    /// 联网进程各属于哪个应用。占用快照在后台不含系统进程，也赶不上刚启动的进程，所以这里补全。
    private(set) var owners: [pid_t: String] = [:]
    /// 提供进程归属，并保存累计的流量。
    weak var monitor: Monitor?
    private var rates: [NetworkConnection.Key: Traffic] = [:]
    private var linkRates: [String: Traffic] = [:]
    private var containers: [ContainerNetwork] = []
    private var last: (reading: NetworkReading, session: Int, uptime: UInt64, date: Date)?
    private var viewers = 0
    private var stream: NettopStream?
    private var closed: ClosedConnections?
    let locator: SiteLocator
    private static let locatesKey = "locatesProxiedSites"
    /// 是否查询经代理的域名落在哪个国家或地区。
    @Published var locatesSites = UserDefaults.standard.bool(forKey: NetworkMonitor.locatesKey) {
        didSet {
            UserDefaults.standard.set(locatesSites, forKey: Self.locatesKey)
            locate()
        }
    }
    private var localeObserver: NSObjectProtocol?

    init(locator: SiteLocator? = nil) {
        self.locator = locator ?? SiteLocator()
        // 节点文字在生成时就定下语言，切换后要重新生成。
        localeObserver = NotificationCenter.default.addObserver(forName: ModaLocale.changedNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { if self?.map != nil { self?.rebuild() } }
        }
    }

    deinit {
        localeObserver.map(NotificationCenter.default.removeObserver)
        stream?.stop()
    }

    func start() {
        guard stream == nil else { return }
        let stream = NettopStream()
        self.stream = stream
        closed = ClosedConnections()
        Task { [weak self] in
            for await block in stream.blocks { await self?.apply(block) }
        }
    }

    func stop() {
        stream?.stop()
        stream = nil
        closed = nil
    }

    /// 网络页打开期间一直等待，关闭时由任务取消结束。
    func watch() async {
        viewers += 1
        defer { viewers -= 1 }
        let proxies = topology.proxyPIDs
        let (routes, dns, containers, sites) = await Task.detached(priority: .userInitiated) {
            (NetworkReader.routes(), NetworkReader.dns(), NetworkCommand.containerNetworks(), NetworkCommand.proxySites(proxies))
        }.value
        topology.sites = sites
        topology.routes = routes
        topology.dns = dns
        self.containers = containers
        if last != nil { rebuild() }
        while !Task.isCancelled { try? await Task.sleep(for: .seconds(3600)) }
    }

    func apply(_ block: NettopStream.Block) async {
        let watched = viewers > 0, old = topology, snapshot = monitor?.snapshot, held = containers, known = owners, before = last?.reading, located = locator.countries
        // 睡眠或隔太久的两次读数算不出当前速率，重新建立基线。
        let previous = last.flatMap { last -> (reading: NetworkReading, session: Int, elapsed: Double)? in
            let elapsed = Double(block.uptime - last.uptime) / 1e9
            guard elapsed > 0, elapsed <= 30, abs(block.date.timeIntervalSince(last.date) - elapsed) <= 2 else { return nil }
            return (last.reading, last.session, elapsed)
        }
        let finished = closed?.take(until: block.uptime - UInt64(NettopStream.settling * 1e9)) ?? []
        let (next, reading, containers, owners, bucket, sites) = await Task.detached(priority: .utility) {
            () -> (NetworkTopology, NetworkReading?, [ContainerNetwork], [pid_t: String], DiskBucket?, [DiskProcess: DiskBytes]) in
            let links = NetworkReader.links()
            let reading = block.text.flatMap { NetworkReader.parse($0, links: links) }
            var next = NetworkTopology(links: links, routes: watched ? NetworkReader.routes() : old.routes, dns: watched ? NetworkReader.dns() : old.dns,
                                       proxies: NetworkReader.proxies(), connections: reading?.connections ?? [])
            // 刚断开的连接代理那边已经查不到，沿用上一次的结果。
            let targets = NetworkCommand.proxySites(next.proxyPIDs).merging(old.sites) { new, _ in new }
            let alive = Set(next.connections.map(\.source))
            next.sites = targets.filter { alive.contains($0.key) }
            let owners = (reading?.processes ?? [:]).reduce(into: [pid_t: String]()) { result, item in
                let (pid, counter) = item
                // 进程退出后仍沿用它在运行时的归属。
                result[pid] = snapshot?.ownerByPID[pid] ?? (before?.processes[pid]?.name == counter.name ? known[pid] : nil) ?? Self.owner(pid) ?? counter.name
            }
            var bucket: DiskBucket?, sites: [DiskProcess: DiskBytes] = [:]
            if let previous, let reading {
                if previous.session == block.session {
                    sites = TrafficMeter.sites(from: previous.reading, to: reading, finished: finished, topology: next, known: targets, owners: owners, located: located)
                }
                bucket = DiskBucket(date: block.date, seconds: previous.elapsed, bytes: Self.usage(
                    from: previous.session == block.session ? previous.reading : nil, to: reading, finished: finished, links: (old.links, links), topology: next, owners: owners))
            }
            return (next, reading, watched ? NetworkCommand.containerNetworks() : held, owners, bucket, sites)
        }.value
        (rates, linkRates) = Self.rates(from: old, to: next, elapsed: previous?.elapsed)
        topology = next
        self.containers = containers
        self.owners = owners
        last = reading.map { ($0, block.session, block.uptime, block.date) }
        if connectionsUnavailable != (reading == nil) { connectionsUnavailable = reading == nil }
        if let bucket { await monitor?.recordTraffic(bucket, sites: sites) }
        locate()
        if viewers > 0 { rebuild() }
    }

    func codes(of item: NetworkConnection) -> [String] {
        guard topology.zone(of: item) == .proxy else { return SiteLocator.codes(of: item, site: nil, located: [:]) }
        return topology.site(of: item).map { SiteLocator.codes(of: item, site: $0, located: locator.countries) } ?? []
    }

    /// 还不知道落在哪里的域名。
    var unlocated: Set<String> { Set(topology.sites.values.filter { $0.address == nil && IPAddress($0.host) == nil }.map(\.host)) }

    private func locate() {
        guard locatesSites else { return }
        let hosts = unlocated
        Task { if await locator.locate(hosts), viewers > 0 { rebuild() } }
    }

    /// 与占用页一致：归到负责进程最外层的应用。
    private nonisolated static func owner(_ pid: pid_t) -> String? {
        (Sampler.executablePath(Sampler.responsible(pid)) ?? Sampler.executablePath(pid)).map { Usage.outermostBundle($0) ?? $0 }
    }

    nonisolated static func usage(from old: NetworkReading?, to new: NetworkReading, finished: [NetworkConnection] = [], links: (old: [NetworkLink], new: [NetworkLink]),
                                  topology: NetworkTopology, owners: [pid_t: String]) -> [DiskProcess: DiskBytes] {
        var result: [DiskProcess: DiskBytes] = [:]
        let machine = TrafficMeter.machineBytes(from: links.old, to: links.new)
        if machine != DiskBytes() { result[TrafficMeter.machine] = machine }
        guard let old else { return result }
        for (pid, bytes) in TrafficMeter.bytes(from: old, to: new, finished: finished, isLocal: { topology.zone(of: $0) == .local }) {
            guard var name = new.processes[pid]?.name else { continue }
            // nettop 只给前 15 个字符。
            if name.count >= 15, let path = Sampler.executablePath(pid) { name = Usage.processName(path) }
            let key = DiskProcess(app: owners[pid] ?? name, name: name, identity: TrafficMeter.identity)
            result[key] = (result[key] ?? DiskBytes()) + bytes
        }
        return result
    }

    nonisolated static func rates(from old: NetworkTopology, to new: NetworkTopology, elapsed: Double?)
        -> ([NetworkConnection.Key: Traffic], [String: Traffic]) {
        guard let elapsed else { return ([:], [:]) }
        func rate(_ a: (UInt64, UInt64), _ b: (UInt64, UInt64)) -> Traffic {
            Traffic(down: b.0 >= a.0 ? Double(b.0 - a.0) / elapsed : 0, up: b.1 >= a.1 ? Double(b.1 - a.1) / elapsed : 0)
        }
        let before = Dictionary(old.connections.map { ($0.key, ($0.received, $0.sent)) }, uniquingKeysWith: { first, _ in first })
        let links = Dictionary(old.links.map { ($0.name, ($0.received, $0.sent)) }, uniquingKeysWith: { first, _ in first })
        return (
            // 两次读数之间新建的连接从零算起。
            Dictionary(new.connections.map { ($0.key, rate(before[$0.key] ?? (0, 0), ($0.received, $0.sent))) }, uniquingKeysWith: { first, _ in first }),
            Dictionary(new.links.compactMap { link in links[link.name].map { (link.name, rate($0, (link.received, link.sent))) } }, uniquingKeysWith: { first, _ in first })
        )
    }

    func rate(of connection: NetworkConnection) -> Traffic { rates[connection.key] ?? Traffic() }

    func hideOutside() {
        outside = nil
        rebuild()
    }

    func probeOutside() async {
        guard !probing else { return }
        probing = true
        defer { probing = false }
        let dns = topology.dns, proxies = topology.proxies
        outside = await Task.detached(priority: .utility) { NetworkCommand.outside(dns: dns, proxies: proxies) }.value
        rebuild()
    }

    private func rebuild() {
        map = NetworkMap(topology, rates: rates, linkRates: linkRates, containers: containers, outside: outside)
    }
}
