import Foundation
import ModaAppCore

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

    static func connections(links: [NetworkLink]) -> [NetworkConnection]? {
        run("/usr/bin/nettop", NetworkReader.nettopArguments, timeout: 8).flatMap { NetworkReader.parseConnections($0, links: links) }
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

    subscript(id: String?) -> MapNode? { nodes.first { $0.id == id } }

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

    func nodes(in tier: MapNode.Tier) -> [MapNode] { nodes.filter { $0.tier == tier } }

    init() {}

    init(_ topology: NetworkTopology, rates: [NetworkConnection.Key: Traffic] = [:], linkRates: [String: Traffic] = [:],
         containers: [ContainerNetwork] = [], outside: OutsideProbe? = nil) {
        let zones = Dictionary(grouping: topology.connections.compactMap { item in topology.zone(of: item).map { (zone: $0, item: item) } },
                               by: \.zone).mapValues { $0.map(\.item) }
        let proxyPIDs = topology.proxyPIDs
        self.proxyPIDs = proxyPIDs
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
        let direct = internet.filter { !proxyPIDs.contains($0.pid) }, viaProxy = internet.filter { proxyPIDs.contains($0.pid) }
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

    var key: Key { Key(pid: pid, transport: transport, local: local, remote: remote) }
}

/// 只在网络页打开时读取，不在后台常驻。
@MainActor
final class NetworkMonitor: ObservableObject {
    @Published private(set) var map: NetworkMap?
    @Published private(set) var connectionsUnavailable = false
    @Published private(set) var outside: OutsideProbe?
    @Published private(set) var probing = false
    private(set) var topology = NetworkTopology()
    private var rates: [NetworkConnection.Key: Traffic] = [:]
    private var linkRates: [String: Traffic] = [:]
    private var containers: [ContainerNetwork] = []
    private var sampledAt: UInt64?
    private var refreshing = false
    private var localeObserver: NSObjectProtocol?

    init() {
        // 节点文字在生成时就定下语言，切换后要重新生成。
        localeObserver = NotificationCenter.default.addObserver(forName: ModaLocale.changedNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { if self?.map != nil { self?.rebuild() } }
        }
    }

    deinit { localeObserver.map(NotificationCenter.default.removeObserver) }

    func refresh() async {
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        let (next, containers, readable, now) = await Task.detached(priority: .utility) {
            let links = NetworkReader.links(), connections = NetworkCommand.connections(links: links)
            let topology = NetworkTopology(links: links, routes: NetworkReader.routes(), dns: NetworkReader.dns(),
                                           proxies: NetworkReader.proxies(), connections: connections ?? [])
            return (topology, NetworkCommand.containerNetworks(), connections != nil, DispatchTime.now().uptimeNanoseconds)
        }.value
        // 隔太久的两次读数算出的是平均值，不当成当前速率。
        let elapsed = sampledAt.map { Double(now - $0) / 1e9 }.flatMap { $0 > 0 && $0 < 30 ? $0 : nil }
        (rates, linkRates) = Self.rates(from: topology, to: next, elapsed: elapsed)
        topology = next
        self.containers = containers
        connectionsUnavailable = !readable
        sampledAt = now
        rebuild()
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
