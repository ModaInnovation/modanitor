import XCTest
@testable import modaNitor

final class NetworkTests: XCTestCase {
    private let output = """
    ,state,bytes_in,bytes_out,
    Browser, Beta.42,,900,90,
    tcp4 192.168.1.20:50001<->127.0.0.1:7890,Established,10,1,
    tcp4 192.168.1.20:50002<->192.168.1.9:445,Established,20,2,
    tcp4 192.168.1.20:50003<->10.8.0.5:22,Established,30,3,
    tcp4 192.168.1.20:50004<->203.0.113.7:443,Established,40,4,
    tcp6 fe80::1%utun4.1025<->fe80::2%utun4.1026,Established,50,5,
    tcp4 192.168.64.1:50005<->192.168.64.2:22,Established,60,6,
    tcp4 127.0.0.1:50006<->127.0.0.1:5432,Established,70,7,
    tcp4 192.168.1.20:50007<->192.168.1.20:8080,Established,80,8,
    udp4 *:5353<->*:*,,1,1,
    proxyd.77,,0,0,
    tcp4 127.0.0.1:7890<->*:*,Listen,,,
    """

    private func network(_ text: String, _ prefix: Int) -> IPNetwork { IPNetwork(address: IPAddress(text)!, prefix: prefix) }

    func testConnectionsAreAttributedAndSortedIntoZones() throws {
        let links = [
            NetworkLink(name: "en0", kind: .wifi, title: "Wi-Fi", running: true, networks: [network("192.168.1.20", 24)]),
            NetworkLink(name: "utun4", kind: .tunnel, title: "utun4", running: true, networks: [network("fe80::1", 64)]),
            NetworkLink(name: "bridge100", kind: .virtual, title: "bridge100", running: true, networks: [network("192.168.64.1", 24)]),
        ]
        let connections = try XCTUnwrap(NetworkReader.parseConnections(output, links: links))
        XCTAssertEqual(connections.count, 10)
        XCTAssertEqual([3, 4, 5].map { connections[$0].link }, ["en0", "utun4", "bridge100"])
        XCTAssertEqual(connections[0].process, "Browser, Beta")
        XCTAssertEqual(connections[0].pid, 42)
        XCTAssertEqual(connections[4].remote, Endpoint("fe80::2.1026", v6: true))
        let topology = NetworkTopology(
            links: links,
            proxies: [SystemProxy(kind: "HTTP", host: "127.0.0.1", port: 7890)], connections: connections)
        XCTAssertEqual(connections.map(topology.zone), [.proxy, .lan, .upstream, .internet, .tunnel, .virtual, .local, .local, nil, nil])
        XCTAssertEqual(topology.proxyPIDs, [77])
        XCTAssertFalse(topology.links[1].isRoutable)
    }

    func testMapSeparatesProxiedTrafficAndDrawsOnlyWhatWasRead() throws {
        let links = [
            NetworkLink(name: "en0", kind: .wifi, title: "Wi-Fi", running: true, networks: [network("fd00::20", 64), network("192.168.1.20", 24)]),
            NetworkLink(name: "utun4", kind: .tunnel, title: "utun4", running: true, networks: [network("fe80::1", 64)]),
        ]
        let topology = NetworkTopology(
            links: links,
            routes: [NetworkRoute(destination: network("0.0.0.0", 0), gateway: IPAddress("192.168.1.1"), link: "en0", scoped: false)],
            proxies: [SystemProxy(kind: "HTTP", host: "127.0.0.1", port: 7890)],
            connections: try XCTUnwrap(NetworkReader.parseConnections(output + "\ntcp4 192.168.1.20:50009<->198.51.100.4:443,Established,5,5,", links: links)))
        let map = NetworkMap(topology)
        XCTAssertEqual(map.nodes.first { $0.id == NetworkMap.direct }?.connections.map(\.pid), [42])
        XCTAssertEqual(map.nodes.first { $0.id == NetworkMap.proxied }?.connections.map(\.pid), [77])
        XCTAssertEqual(map.nodes(in: .virtual).map(\.id), ["system"])
        XCTAssertEqual(map.primaryLink, "link.en0")
        XCTAssertEqual(map["link.en0"]?.detail, "192.168.1.20/24", "同时有两种地址时站名显示 IPv4")
        XCTAssertEqual(map.branches.map(\.id), ["system"])
        XCTAssertNil(NetworkMap(NetworkTopology()).primaryLink)
        // 代理程序不算应用；同一应用的直连与代理连接分开。
        let apps = map.passengers(owners: [42: "/Applications/Browser.app"], names: [:], limit: 6) { _ in Traffic(down: 1, up: 0) }
        XCTAssertEqual(apps.map(\.name), ["Browser"])
        XCTAssertEqual(apps[0].proxied.count, 1)
        // 固定顺序时不随流量重排，也不会被挤进「其他」。
        var rows = NetworkMap(topology)
        rows.nodes = [MapNode(id: NetworkMap.direct, tier: .internet, symbol: "", title: "", connections: topology.connections.filter { $0.pid == 42 }
            + (1...3).map { NetworkConnection(pid: $0, process: "p\($0)", transport: "tcp", local: Endpoint("192.0.2.1:1", v6: false), remote: Endpoint("192.0.2.2:2", v6: false), link: "en0", state: "", received: 0, sent: 0) })]
        let busy: (NetworkConnection) -> Traffic = { Traffic(down: Double($0.pid), up: 0) }
        XCTAssertEqual(rows.passengers(owners: [:], names: [:], limit: 3, rate: busy).map(\.id), ["Browser, Beta", "p3", Passenger.others])
        XCTAssertEqual(rows.passengers(owners: [:], names: [:], limit: 3, pinned: ["p1", "已断开"], rate: busy).map(\.id), ["p1", "已断开", Passenger.others])
        // 外网、局域网各 1 条；这里没有 bridge100，连到虚拟机的那条和 10.8.0.5 都算上级内网。
        XCTAssertEqual(apps[0].direct.count, 4)
    }

    func testRatesUseCounterDeltasAndIgnoreResets() throws {
        let old = NetworkTopology(connections: try XCTUnwrap(NetworkReader.parseConnections(output)))
        let text = output.replacingOccurrences(of: "Established,40,4", with: "Established,140,24").replacingOccurrences(of: "Established,20,2", with: "Established,0,2")
        let new = NetworkTopology(connections: try XCTUnwrap(NetworkReader.parseConnections(text)))
        let rates = NetworkMonitor.rates(from: old, to: new, elapsed: 2).0
        XCTAssertEqual(rates[new.connections[3].key], Traffic(down: 50, up: 10))
        XCTAssertEqual(rates[new.connections[1].key], Traffic())
        XCTAssertTrue(NetworkMonitor.rates(from: old, to: new, elapsed: nil).0.isEmpty)
    }

    func testCommandOutputParsing() throws {
        let hops = NetworkCommand.parseTrace("traceroute to 192.0.2.1\n 1  *\n 2  10.0.0.1  4.163 ms")
        XCTAssertEqual(hops, [TraceHop(index: 1, address: nil, milliseconds: nil), TraceHop(index: 2, address: IPAddress("10.0.0.1"), milliseconds: 4.163)])
        XCTAssertEqual(NetworkCommand.parseExit("fl=1\nip=203.0.113.5\nloc=US"), PublicExit(address: "203.0.113.5", country: "US"))
        XCTAssertNil(NetworkCommand.parseExit("<html>blocked</html>"))
        let networks = Data(#"[{"Name":"app","IPAM":{"Config":[{"Subnet":"172.18.0.0/16"}]}},{"Name":"none","IPAM":{"Config":null}}]"#.utf8)
        let containers = Data(#"[{"Names":["/db"],"NetworkSettings":{"Networks":{"app":{"IPAddress":"172.18.0.2"}}}}]"#.utf8)
        XCTAssertEqual(NetworkCommand.parseContainers(networks: networks, containers: containers),
                       [ContainerNetwork(name: "app", subnets: ["172.18.0.0/16"], containers: ["db"])])
    }

    func testUnknownColumnsAreRejected() {
        XCTAssertNil(NetworkReader.parseConnections(",bytes_in,state,bytes_out,\nA.1,,0,0,"))
        XCTAssertNil(NetworkReader.parseConnections(""))
    }

    func testAddressRanges() throws {
        XCTAssertTrue(network("10.20.9.7", 22).contains(try XCTUnwrap(IPAddress("10.20.11.254"))))
        XCTAssertFalse(network("10.20.9.7", 22).contains(try XCTUnwrap(IPAddress("10.20.12.1"))))
        XCTAssertEqual(IPAddress("::ffff:192.0.2.1"), IPAddress("192.0.2.1"))
        XCTAssertEqual(IPAddress("100.64.0.1")?.isPrivate, true)
        XCTAssertEqual(IPAddress("172.32.0.1")?.isPrivate, false)
        XCTAssertEqual(IPAddress("198.18.0.9")?.isProxyPlaceholder, true)
        XCTAssertNil(IPAddress("*"))
    }

    func testReadsThisMacNetwork() throws {
        let links = NetworkReader.links()
        XCTAssertTrue(try XCTUnwrap(links.first { $0.name == "lo0" }).networks.contains(network("127.0.0.1", 8)))
        let topology = NetworkTopology(links: links, routes: NetworkReader.routes(), dns: NetworkReader.dns(), proxies: NetworkReader.proxies())
        let route = try XCTUnwrap(topology.defaultRoute)
        let gateway = try XCTUnwrap(route.gateway), link = try XCTUnwrap(links.first { $0.name == route.link })
        XCTAssertTrue(link.networks.contains { $0.contains(gateway) }, "网关应在出口网卡的网段内")
        if ProcessInfo.processInfo.environment["MODANITOR_NETWORK"] != nil {
            for link in links { print(link.name, link.kind, link.title, link.running, link.isRoutable, link.networks.map { "\($0.address.text)/\($0.prefix)" }) }
            for route in topology.routes { print("route", route.destination.address.text, route.destination.prefix, route.gateway?.text ?? "-", route.link, route.scoped) }
            print("dns", topology.dns.map(\.text), "proxy", topology.proxies)
        }
    }
}
