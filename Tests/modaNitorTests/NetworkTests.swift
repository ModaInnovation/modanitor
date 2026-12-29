import os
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
        let connections = try XCTUnwrap(NetworkReader.parse(output, links: links)?.connections)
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
            connections: try XCTUnwrap(NetworkReader.parse(output + "\ntcp4 192.168.1.20:50009<->198.51.100.4:443,Established,5,5,", links: links)?.connections))
        let map = NetworkMap(topology)
        XCTAssertEqual(map.nodes.first { $0.id == NetworkMap.direct }?.connections.map(\.pid), [42])
        XCTAssertEqual(map.nodes.first { $0.id == NetworkMap.proxied }?.connections.map(\.pid), [77])
        XCTAssertEqual(map.nodes(in: .virtual).map(\.id), ["system"])
        XCTAssertEqual(map.primaryLink, "link.en0")
        XCTAssertEqual(map["link.en0"]?.detail, "192.168.1.20/24", "同时有两种地址时站名显示 IPv4")
        XCTAssertEqual(map.branches.map(\.id), ["system"])
        XCTAssertNil(NetworkMap(NetworkTopology()).primaryLink)
        // 只有一个网关时收进网卡详情，出现上级内网才展开路径。
        XCTAssertTrue(map.showsPath)
        var plain = topology
        plain.connections.removeAll { topology.zone(of: $0) == .upstream }
        XCTAssertFalse(NetworkMap(plain).showsPath)
        XCTAssertTrue(NetworkMap(plain, outside: OutsideProbe(target: "1.1.1.1", hops: [], direct: nil, proxied: nil)).showsPath, "途中没有回应也要让人看到探测完成")
        XCTAssertTrue(NetworkMap(plain)["link.en0"]?.facts.contains { $0.value == "192.168.1.1" } == true)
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
        let old = NetworkTopology(connections: try XCTUnwrap(NetworkReader.parse(output)?.connections))
        let text = output.replacingOccurrences(of: "Established,40,4", with: "Established,140,24").replacingOccurrences(of: "Established,20,2", with: "Established,0,2")
        let new = NetworkTopology(connections: try XCTUnwrap(NetworkReader.parse(text)?.connections))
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

    func testClosedConnectionsStayCountedAndLocalTrafficIsLeftOut() throws {
        let links = [NetworkLink(name: "en0", kind: .wifi, title: "Wi-Fi", running: true, networks: [network("192.168.1.20", 24)], received: 1000, sent: 100)]
        func reading(_ body: String) throws -> NetworkReading { try XCTUnwrap(NetworkReader.parse(",state,bytes_in,bytes_out,\n" + body, links: links)) }
        let local = "tcp4 127.0.0.1:50006<->127.0.0.1:5432,Established", out = "tcp4 192.168.1.20:50004<->203.0.113.7:443,Established"
        let old = try reading("App.42,,100,10,\n\(local),60,6,\n\(out),40,4,\nGone.7,,50,5,")
        // 外网连接多收 200 后断开，本机连接多收 1000；期间新起的进程已经退出，只剩合计。
        let new = try reading("App.42,,1300,30,\n\(local),1060,6,\nGone.7,,50,5,\ncurl.99,,500,20,")
        let isLocal = { NetworkTopology(links: links).zone(of: $0) == .local }
        XCTAssertEqual(TrafficMeter.bytes(from: old, to: new, isLocal: isLocal), [42: DiskBytes(read: 200, written: 20), 99: DiskBytes(read: 500, written: 20)])
        var later = links
        later[0].received = 3000
        later[0].sent = 150
        XCTAssertEqual(TrafficMeter.machineBytes(from: links, to: later + [NetworkLink(name: "utun4", kind: .tunnel, title: "", running: true, received: 9, sent: 9)]),
                       DiskBytes(read: 2000, written: 50))
        // 换了一次 nettop 后进程合计从头算起，这一轮只记整机。
        let topology = NetworkTopology(links: later, connections: new.connections)
        XCTAssertEqual(NetworkMonitor.usage(from: nil, to: new, links: (links, later), topology: topology, owners: [:]), [TrafficMeter.machine: DiskBytes(read: 2000, written: 50)])
    }

    @MainActor func testTrafficIsSavedRestoredAndCleared() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("history.sqlite"), start = Calendar.current.startOfDay(for: Date()) + 36_000
        func make() -> Monitor { Monitor(defaults: UserDefaults(suiteName: "modaNitorTests.traffic")!, logURL: folder.appendingPathComponent("log.json"), historyURL: url) }
        let app = DiskProcess(app: "/Applications/Browser.app", name: "Browser", identity: TrafficMeter.identity)
        func bucket(_ time: Double) -> DiskBucket {
            DiskBucket(date: start + time, seconds: 5, bytes: [app: DiskBytes(read: 500, written: 50), TrafficMeter.machine: DiskBytes(read: 600, written: 60)])
        }
        let first = make()
        for time in [10.0, 15, 70] { await first.recordTraffic(bucket(time)) }
        await first.stop()?.value
        let second = make()
        await second.recordTraffic(bucket(80))
        XCTAssertEqual(second.traffic.today.bytes[app], DiskBytes(read: 2000, written: 200))
        let live = DiskReport(total: second.traffic.today, buckets: second.traffic.recent, end: start + 80)
        let rows = TrafficView.ranked(live, measured: second.traffic.measured, names: [:], query: "", sort: nil)
        XCTAssertEqual(rows.map(\.name), ["Browser"], "整机总量不能混进应用列表")
        XCTAssertEqual(rows[0].amounts.rate, DiskBytes(read: 100, written: 10))
        let saved = await second.diskReport(since: start, until: start + 120, step: 1, table: .net)
        XCTAssertEqual(saved.buckets.map(\.seconds), [10, 5])
        XCTAssertEqual(saved.total.bytes[TrafficMeter.machine]?.read, 1800)
        // 整机曲线不能因为它不属于任何应用而画成空的。
        XCTAssertEqual(DiskChart(report: live, range: .live, app: TrafficView.machine, process: nil, network: true).series.last?.rate, DiskBytes(read: 120, written: 12))
        let disk = await second.diskReport(since: start, until: start + 120, step: 1)
        XCTAssertTrue(disk.buckets.isEmpty, "网络流量不能写进磁盘活动")
        await second.clearHistory()
        XCTAssertTrue(second.traffic.today.bytes.isEmpty)
        let cleared = await second.diskReport(since: start, until: start + 120, step: 1, table: .net)
        XCTAssertTrue(cleared.buckets.isEmpty)
    }

    func testConnectionRowsSearchSortAndKeepOrderWhilePinned() throws {
        let connections = try XCTUnwrap(NetworkReader.parse(output)?.connections)
        let topology = NetworkTopology(proxies: [SystemProxy(kind: "HTTP", host: "127.0.0.1", port: 7890)], connections: connections)
        let rows = ConnectionRow.all(in: topology, owners: [42: "/Applications/Browser.app"], names: [:]) { Traffic(down: Double($0.received), up: 0) }
        XCTAssertEqual(rows.count, 8, "监听端口和没有对端的不列")
        XCTAssertEqual(rows.filter { $0.matches("203.0.113.7:443") }.map(\.address), ["203.0.113.7"])
        XCTAssertEqual(rows.filter { $0.matches("5432") }.count, 1)
        XCTAssertEqual(rows.filter { $0.matches("browser") }.count, 8)
        XCTAssertEqual(ConnectionRow.sorted(rows, by: nil).first?.connection.received, 80)
        XCTAssertEqual(ConnectionRow.sorted(rows, by: ColumnSort(column: .port, ascending: true)).first?.connection.remote.port, 22)
        XCTAssertEqual(ConnectionRow.sorted(rows, by: nil, pinned: [rows[2].id, rows[0].id]).prefix(2).map(\.id), [rows[2].id, rows[0].id])
        let first = ColumnSort<ConnectionRow.Column>.next(nil, clicking: .down), second = ColumnSort.next(first, clicking: .down)
        XCTAssertEqual([first?.ascending, second?.ascending], [false, true])
        XCTAssertNil(ColumnSort.next(second, clicking: .down))
    }

    /// 真实启动一次：每轮输出都要完整可读，停止后不能留下 nettop。
    func testStreamDeliversWholeBlocksAndStopsCleanly() async throws {
        let stream = NettopStream()
        var readings: [NetworkReading] = []
        for await block in stream.blocks {
            readings.append(try XCTUnwrap(NetworkReader.parse(try XCTUnwrap(block.text))))
            if readings.count == 2 { break }
        }
        XCTAssertFalse(readings[1].processes.isEmpty)
        stream.stop()
        try await Task.sleep(for: .seconds(1))
        let left = try XCTUnwrap(NetworkCommand.run("/bin/ps", ["-axo", "ppid=,args="], timeout: 5))
            .split(separator: "\n").filter { $0.contains("/usr/bin/nettop") && $0.split(separator: " ").first.map(String.init) == String(getpid()) }
        XCTAssertTrue(left.isEmpty)
    }

    /// 同一进程有几条地址相同的 UDP 记录时，不能把它们的差额当成流量。
    func testIdenticalSocketsAreMergedSoIdleAppsStayAtZero() throws {
        let body = ",state,bytes_in,bytes_out,\nmDNSResponder.7,,1100,110,\nudp4 *:5353<->*:*,,100,10,\nudp4 *:5353<->*:*,,1000,100,"
        let old = try XCTUnwrap(NetworkReader.parse(body))
        XCTAssertEqual(old.connections.map(\.received), [1100])
        XCTAssertTrue(TrafficMeter.bytes(from: old, to: old) { _ in false }.isEmpty)
        let new = try XCTUnwrap(NetworkReader.parse(body.replacingOccurrences(of: ",,1100,110,", with: ",,1130,110,").replacingOccurrences(of: ",,1000,100,", with: ",,1030,100,")))
        XCTAssertEqual(TrafficMeter.bytes(from: old, to: new) { _ in false }, [7: DiskBytes(read: 30, written: 0)])
    }

    func testClosedConnectionsUseTheirFinalCounts() throws {
        func reading(_ body: String) throws -> NetworkReading { try XCTUnwrap(NetworkReader.parse(",state,bytes_in,bytes_out,\n" + body)) }
        let out = "tcp4 192.168.1.20:50004<->203.0.113.7:443,Established"
        let old = try reading("App.42,,40,4,\n\(out),40,4,"), new = try reading("App.42,,9240,204,")
        // 已知的外网连接断开前又收了 200，另有一条本机短连接收了 9000。按条数估算会错算成全部或一半。
        let finished = try reading("App.42,,0,0,\n\(out),240,104,\ntcp4 127.0.0.1:50009<->127.0.0.1:5432,Closed,9000,100,").connections
        let isLocal = { NetworkTopology().zone(of: $0) == .local }
        XCTAssertEqual(TrafficMeter.bytes(from: old, to: new, finished: finished, isLocal: isLocal), [42: DiskBytes(read: 200, written: 100)])
    }

    /// 代理是系统进程，没有准确计数。一次经代理的下载不能算成代理的上传。
    func testProxyForwardingIsNotCountedAsUpload() throws {
        func reading(_ body: String) throws -> NetworkReading { try XCTUnwrap(NetworkReader.parse(",state,bytes_in,bytes_out,\n" + body)) }
        let listen = "tcp4 127.0.0.1:7890<->*:*,Listen,,,"
        let old = try reading("proxyd.77,,0,0,\n\(listen)"), new = try reading("proxyd.77,,9100,9200,\n\(listen)\nApp.42,,9000,100,")
        let finished = try reading("App.42,,0,0,\ntcp4 127.0.0.1:50009<->127.0.0.1:7890,Closed,9000,100,").connections
        let topology = NetworkTopology(proxies: [SystemProxy(kind: "HTTP", host: "127.0.0.1", port: 7890)])
        // 代理从外网收 9000、向外网发 200；另外的 100 和 9000 是与应用之间的。
        XCTAssertEqual(TrafficMeter.bytes(from: old, to: new, finished: finished) { topology.zone(of: $0) == .local },
                       [77: DiskBytes(read: 9000, written: 200), 42: DiskBytes(read: 9000, written: 100)])
    }

    /// 真实建立一条转瞬即逝的本机连接，确认系统接口仍给出地址和字节数。
    func testSystemReportsShortLivedConnections() async throws {
        let closed = try XCTUnwrap(ClosedConnections())
        try await Task.sleep(for: .seconds(1))
        let server = Process(), port = Int.random(in: 20_000...40_000)
        server.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
        server.arguments = ["-l", "127.0.0.1", String(port)]
        server.standardInput = FileHandle.nullDevice
        server.standardOutput = FileHandle.nullDevice
        try server.run()
        defer { server.terminate() }
        try await Task.sleep(for: .milliseconds(300))
        _ = NetworkCommand.run("/usr/bin/curl", ["-s", "--noproxy", "*", "--max-time", "1", "http://127.0.0.1:\(port)/"], timeout: 3)
        try await Task.sleep(for: .seconds(1))
        let item = try XCTUnwrap(closed.take().first { $0.remote.port == port })
        XCTAssertEqual(item.remote.address, IPAddress("127.0.0.1"))
        XCTAssertEqual(item.transport, "tcp")
        XCTAssertGreaterThan(item.sent, 0)
    }

    func testProxyReportNamesSitesAndSplitsExits() throws {
        XCTAssertEqual(NetworkCommand.controlSocket("    0 /a b/mihomo -d /x -ext-ctl-unix /var/run/a b/m.sock -f /y"), "/var/run/a b/m.sock")
        XCTAssertNil(NetworkCommand.controlSocket("  502 /a/mihomo -ext-ctl-unix /tmp/m.sock", user: 501), "其他用户的进程不采信")
        XCTAssertFalse(NetworkCommand.isTrusted("/etc/hosts"), "普通文件不能当成控制接口")
        XCTAssertNil(NetworkCommand.controlSocket("0 /usr/bin/other -d /x"))
        func item(_ port: Int, _ host: String, _ address: String, _ line: String) -> String {
            #"{"metadata":{"network":"tcp","sourceIP":"127.0.0.1","sourcePort":"\#(port)","host":"\#(host)","destinationIP":"\#(address)","destinationPort":"443"},"chains":["\#(line)","组"],"rule":"Match"}"#
        }
        let report = #"{"connections":["# + [item(50001, "api.example.com", "", "\u{1F1FA}\u{1F1F8} 节点 2"), item(50002, "www.example.com", "", "节点"), item(50003, "cdn.site.com.cn", "203.0.113.9", "DIRECT")].joined(separator: ",") + "]}"
        let text = """
        ,state,bytes_in,bytes_out,
        App.42,,0,0,
        tcp4 127.0.0.1:50001<->127.0.0.1:7890,Established,1,0,
        tcp4 127.0.0.1:50002<->127.0.0.1:7890,Established,1,0,
        tcp4 127.0.0.1:50003<->127.0.0.1:7890,Established,1,0,
        tcp4 127.0.0.1:50004<->127.0.0.1:7890,Established,1,0,
        tcp4 192.168.1.20:50005<->203.0.113.7:22,Established,1,0,
        proxyd.77,,0,0,
        tcp4 127.0.0.1:7890<->*:*,Listen,,,
        tcp4 192.168.1.20:50006<->198.51.100.4:443,Established,1,0,
        tcp4 192.168.1.20:50007<->203.0.113.9:443,Established,1,0,
        """
        var topology = NetworkTopology(proxies: [SystemProxy(kind: "HTTP", host: "127.0.0.1", port: 7890)], connections: try XCTUnwrap(NetworkReader.parse(text)?.connections))
        topology.sites = NetworkCommand.parseSites(Data(report.utf8))
        let map = NetworkMap(topology), sites = map.sites(owners: [:], limit: 10) { Traffic(down: Double($0.received), up: 0) }
        XCTAssertEqual(sites.proxied.map(\.name).first, "example.com")
        XCTAssertEqual(sites.proxied.map(\.connections.count), [2, 1])
        XCTAssertEqual(sites.proxied.map(\.kind), [.named, .unknown])
        XCTAssertEqual(sites.proxied[0].facts.map(\.value), ["节点 2", "节点"])
        XCTAssertEqual(Set(sites.direct.map(\.name)), ["site.com.cn", "203.0.113.7"])
        // 代理按规则放行的那条从直连出口走。
        XCTAssertEqual(map[NetworkMap.proxied]?.connections.map(\.remote.port), [443])
        XCTAssertEqual(map[NetworkMap.direct]?.connections.count, 2)
        XCTAssertEqual(map.sites(owners: [:], limit: 2) { _ in Traffic() }.proxied.map(\.kind), [.others])
        XCTAssertEqual(NetworkSite.mainDomain("203.0.113.7"), "203.0.113.7")
    }

    func testCountriesUseTheRealDestination() throws {
        func item(_ port: Int, _ host: String, _ address: String, _ remote: String, _ line: String) -> String {
            #"{"metadata":{"network":"tcp","sourceIP":"127.0.0.1","sourcePort":"\#(port)","host":"\#(host)","destinationIP":"\#(address)","destinationPort":"443","remoteDestination":"\#(remote)"},"chains":["\#(line)"]}"#
        }
        let report = #"{"connections":["# + [item(1, "a.test", "", "8.8.8.8", "节点"), item(2, "b.test", "", "114.114.114.114", "DIRECT"), item(3, "c.test", "133.11.0.1", "8.8.8.8", "节点")].joined(separator: ",") + "]}"
        let sites = NetworkCommand.parseSites(Data(report.utf8))
        func codes(_ port: Int) throws -> [String] {
            let connection = try XCTUnwrap(NetworkReader.parse(",state,bytes_in,bytes_out,\nApp.1,,0,0,\ntcp4 127.0.0.1:\(port)<->127.0.0.1:7890,Established,1,0,")?.connections.first)
            return SiteLocator.codes(of: connection, site: sites[connection.source], located: ["a.test": ["US", "JP"]])
        }
        XCTAssertEqual(try codes(1), ["US", "JP"], "代理节点的地址不能当成目标，用查询到的全部地区")
        XCTAssertEqual(try codes(2), ["CN"])
        XCTAssertEqual(try codes(3), ["JP"])
    }

    @MainActor func testLocatorCachesRetriesAndAccumulates() async {
        let calls = OSAllocatedUnfairLock(initialState: [String]())
        let locator = SiteLocator { host in
            let count = calls.withLock { $0.append(host); return $0.filter { $0 == host }.count }
            return host == "bad.test" ? nil : [IPAddress(count == 1 ? "8.8.8.8" : "133.11.0.1")!]
        }
        let now = Date()
        let first = await locator.locate(["a.test", "bad.test"], now: now), again = await locator.locate(["a.test", "bad.test"], now: now + 60)
        XCTAssertTrue(first)
        XCTAssertFalse(again)
        XCTAssertEqual(calls.withLock { $0.count }, 2)
        _ = await locator.locate(["a.test", "bad.test"], now: now + 400)
        XCTAssertEqual(calls.withLock { $0.last }, "bad.test")
        _ = await locator.locate(["a.test"], now: now + 2000)
        XCTAssertEqual(locator.countries, ["a.test": ["US", "JP"]])
        // 整批查不通要报告出来，一分钟内不再空查，恢复后撤掉提示。
        let down = OSAllocatedUnfairLock(initialState: (fails: true, calls: 0))
        let blocked = SiteLocator { _ in down.withLock { $0.calls += 1; return $0.fails ? nil : [IPAddress("8.8.8.8")!] } }
        let reported = await blocked.locate(["a.test", "b.test"], now: now)
        XCTAssertTrue(reported)
        XCTAssertTrue(blocked.failing)
        _ = await blocked.locate(["a.test", "c.test"], now: now + 30)
        XCTAssertEqual(down.withLock { $0.calls }, 2)
        down.withLock { $0.fails = false }
        _ = await blocked.locate(["a.test", "b.test"], now: now + 61)
        XCTAssertFalse(blocked.failing)
        XCTAssertEqual(blocked.countries.count, 2)
        XCTAssertEqual(SiteLocator.parse(Data(#"{"Answer":[{"type":5,"data":"x.test."},{"type":1,"data":"8.8.8.8"}]}"#.utf8)), [IPAddress("8.8.8.8")!])
        XCTAssertNil(SiteLocator.parse(Data("<html>".utf8)))
    }

    @MainActor func testSiteTrafficIsStoredHourlyAndCleared() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let start = Calendar.current.startOfDay(for: Date()) + 36_000
        let monitor = Monitor(defaults: UserDefaults(suiteName: "modaNitorTests.sites")!, logURL: folder.appendingPathComponent("log.json"), historyURL: folder.appendingPathComponent("history.sqlite"))
        func key(_ app: String, _ record: SiteRecord) -> DiskProcess { DiskProcess(app: app, name: record.text, identity: TrafficMeter.identity) }
        let one = SiteRecord(proxied: true, site: "a.test", codes: ["US"]), two = SiteRecord(proxied: true, site: "a.test", codes: ["JP", "US"]), local = SiteRecord(proxied: false, site: "8.8.8.8", codes: ["US"])
        for (time, record) in [(10.0, one), (70, two), (130, local), (3700, one)] {
            await monitor.recordTraffic(DiskBucket(date: start + time, seconds: 5), sites: [key("App", record): DiskBytes(read: 100, written: 10), key("Other", record): DiskBytes(read: 1, written: 0)])
        }
        await monitor.stop()?.value
        let rows = await monitor.siteUsage(app: "App", since: start + 30, until: start + 7200)
        XCTAssertEqual(rows.map(\.site), ["a.test", "8.8.8.8"])
        XCTAssertEqual(rows[0].bytes, DiskBytes(read: 300, written: 30))
        XCTAssertEqual(Set(rows[0].codes), ["US", "JP"])
        await monitor.clearHistory()
        let cleared = await monitor.siteUsage(app: "App", since: start, until: start + 7200)
        XCTAssertTrue(cleared.isEmpty)
    }

    func testUnknownColumnsAreRejected() {
        XCTAssertNil(NetworkReader.parse(",bytes_in,state,bytes_out,\nA.1,,0,0,"))
        XCTAssertNil(NetworkReader.parse(""))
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
