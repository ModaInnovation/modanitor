import ModaAppCore
import ModaDesign
import SwiftUI

enum NetworkTab: CaseIterable {
    case traffic, connections, map

    var title: String {
        switch self {
        case .traffic: tr("流量", "Traffic")
        case .connections: tr("连接", "Connections")
        case .map: tr("拓扑", "Map")
        }
    }
}

struct NetworkPage: View {
    @ObservedObject var monitor: Monitor
    @ObservedObject var network: NetworkMonitor
    @Binding var query: String
    @Binding var tab: NetworkTab

    var body: some View {
        ModaSegmentedPicker(tr("查看", "View"), selection: $tab, options: NetworkTab.allCases) { $0.title }
            .task { await network.watch() }
        switch tab {
        case .traffic:
            TrafficView(monitor: monitor, clock: monitor.historyClock, network: network, query: $query) { app in
                query = app
                tab = .connections
            }
        case .connections: ConnectionsView(monitor: monitor, network: network, query: $query)
        case .map: NetworkMapView(monitor: monitor, network: network)
        }
        HStack(spacing: 4) {
            Text(tr("国旗按 IP 推断，全球共用的地址按登记地显示。", "Flags are inferred from IP addresses. Anycast addresses use their registered country."))
            Link(tr("数据来自 DB-IP", "IP Geolocation by DB-IP"), destination: URL(string: "https://db-ip.com")!).foregroundStyle(ModaTheme.accentText)
        }
        .font(ModaTypography.caption).foregroundStyle(ModaTheme.quiet)
    }
}

private struct NetworkMapView: View {
    @ObservedObject var monitor: Monitor
    @ObservedObject var network: NetworkMonitor
    @ViewState private var selected: String?
    @ViewState private var hovered: String?
    @ViewState private var pinned: [String] = []
    @ViewState private var pinnedSites: [String] = []

    var body: some View {
        Group {
            if let map = network.map {
                HStack(spacing: 14) {
                    if map[NetworkMap.proxied] != nil {
                        LegendItem(title: tr("经代理", "Via proxy"), color: NetworkTint.proxied, line: true)
                        LegendItem(title: tr("直连", "Direct"), color: NetworkTint.direct, line: true)
                    }
                    if !map.branches.isEmpty { LegendItem(title: tr("虚拟网", "Virtual"), color: NetworkTint.virtual, line: true) }
                    Spacer(minLength: 0)
                    if network.outside != nil, !network.probing {
                        Button(tr("收起路径", "Hide path")) { network.hideOutside() }
                    }
                    Button(network.probing ? tr("正在探测…", "Tracing…") : tr("探测外网路径", "Trace internet path")) { Task { await network.probeOutside() } }
                        .disabled(network.probing)
                        .help(tr("向公共 DNS 逐跳探测，并向 Cloudflare 查询出口 IP。", "Traces hops to a public DNS server and asks Cloudflare for your public IP."))
                }
                .font(ModaTypography.caption)
                .buttonStyle(ActionStyle(size: .small))
                LocateSitesPrompt(network: network)
                if network.connectionsUnavailable {
                    ModaInlineBanner(tone: .warning, message: tr("暂时读不到连接，图中只有网卡和路由。", "Connections are unavailable. Only interfaces and routes are shown."))
                }
                let apps = map.passengers(owners: network.owners, names: monitor.appNames, limit: 9, pinned: pinned, rate: network.rate)
                let sites = map.sites(owners: network.owners, limit: 11, pinned: pinnedSites, codes: network.codes, rate: network.rate)
                VStack(spacing: 0) {
                    RouteMap(map: map, apps: apps, proxied: sites.proxied, direct: sites.direct, selected: $selected, hovered: $hovered, detail: detail)
                        .onChange(of: hovered != nil || selected != nil) { _, busy in
                            pinned = busy ? apps.map(\.id).filter { $0 != Passenger.others } : []
                            pinnedSites = busy ? (sites.proxied + sites.direct).filter { $0.kind != .others }.map(\.id) : []
                        }
                    if !map.branches.isEmpty { BranchMap(nodes: map.branches, selected: $selected, detail: detail) }
                }
            } else {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity)
            }
            Text(tr("线越粗，流量越大。经代理的站点名由本机代理提供，直连只能看到地址。每 5 秒刷新，不读取内容。探测会向外网发送请求。",
                    "Thicker lines carry more traffic. Site names come from your local proxy; direct connections show addresses only. Refreshes every 5 seconds. Contents are never read. Tracing sends requests to the internet."))
                .font(ModaTypography.caption).foregroundStyle(ModaTheme.quiet).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func detail(_ node: MapNode) -> AnyView {
        AnyView(ScrollView { NetworkNodeDetail(node: node, monitor: monitor, network: network).padding(16) }
            .scrollBounceBehavior(.basedOnSize).frame(width: 420).frame(maxHeight: 440))
    }
}

/// 点开后的详情弹窗，挂在被点的站点或应用上。
private struct NodePopover: ViewModifier {
    let node: MapNode
    @Binding var selected: String?
    let detail: (MapNode) -> AnyView
    @ViewState private var escape: Any?

    func body(content: Content) -> some View {
        content.popover(isPresented: Binding(get: { selected == node.id }, set: { if !$0, selected == node.id { selected = nil } })) {
            // 系统的半透明底会发灰。放大一圈，把箭头也盖住。
            detail(node).background(ModaTheme.canvas.padding(-40))
                // 这里的弹窗收不到取消快捷键，打开期间直接监听 Esc。
                .onAppear {
                    escape = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                        guard event.keyCode == 53 else { return event }
                        selected = nil
                        return nil
                    }
                }
                .onDisappear {
                    escape.map(NSEvent.removeMonitor)
                    escape = nil
                }
        }
    }
}

// MARK: - 主线

/// 应用从左侧上车，经过本机代理、网卡和各级网络，到右侧的目标站点。
struct RouteMap: View {
    let map: NetworkMap
    let apps: [Passenger]
    let proxied: [NetworkSite]
    let direct: [NetworkSite]
    @Binding var selected: String?
    @Binding var hovered: String?
    let detail: (MapNode) -> AnyView

    fileprivate static let row: CGFloat = 29, top: CGFloat = 38, siteRow: CGFloat = 23, header: CGFloat = 36

    /// 外网一侧从上到下的各行，每组以出口开头。
    private struct Line: Identifiable {
        let id: String
        let y: CGFloat
        let exit: MapNode
        let site: NetworkSite?
        var color: Color { NetworkTint.exit(exit.id) }
    }

    private var outside: (lines: [Line], end: CGFloat) {
        var lines: [Line] = [], y = Self.top
        for (id, sites) in [(NetworkMap.proxied, proxied), (NetworkMap.direct, direct)] {
            guard let exit = map[id], id == NetworkMap.proxied || map.primaryLink != nil else { continue }
            lines.append(Line(id: id, y: y + Self.header / 2, exit: exit, site: nil))
            y += Self.header
            for site in sites {
                lines.append(Line(id: site.id, y: y + Self.siteRow / 2, exit: exit, site: site))
                y += Self.siteRow
            }
            y += 9
        }
        return (lines, y)
    }

    var body: some View {
        let outside = outside
        let height = max(262, Self.top + CGFloat(apps.count) * Self.row + 14, outside.end + 4)
        GeometryReader { proxy in
            let layout = Layout(width: proxy.size.width, height: height, map: map)
            ZStack(alignment: .topLeading) {
                zones(layout)
                lines(layout, outside.lines)
                ForEach(Array(apps.enumerated()), id: \.element.id) { index, app in
                    appRow(app).frame(width: layout.appEnd - 14, alignment: .leading)
                        .position(x: 10 + (layout.appEnd - 14) / 2, y: rowY(index))
                }
                ForEach(layout.stops) { station($0, layout) }
                if let node = map[NetworkMap.proxy] { proxyStation(node, layout) }
                ForEach(outside.lines) { line in
                    let width = layout.width - layout.site - 6
                    Group {
                        if let site = line.site { siteRow(site) } else { exitRow(line.exit, color: line.color) }
                    }
                    .frame(width: width, alignment: .leading).position(x: layout.site + width / 2, y: line.y)
                }
            }
        }
        .frame(height: height)
    }

    struct Stop: Identifiable {
        let node: MapNode
        let x: CGFloat
        let above: Bool
        var id: String { node.id }
    }

    struct Layout {
        let width: CGFloat, height: CGFloat
        let mac: CGFloat, inner: CGFloat, middle: CGFloat, appEnd: CGFloat, site: CGFloat
        let proxy: CGPoint
        let fork: CGFloat
        let stops: [Stop]
        let proxiedWidth: CGFloat, directWidth: CGFloat
        let proxiedY: CGFloat, directY: CGFloat
        static let gap: CGFloat = 4

        init(width: CGFloat, height: CGFloat, map: NetworkMap) {
            self.width = width
            self.height = height
            let path = map.showsPath
            mac = width * (path ? 0.41 : 0.49)
            inner = path ? width * 0.575 : mac
            middle = (height + 24) / 2
            appEnd = width * (path ? 0.23 : 0.26)
            // 放在应用行的上沿，线都从下方汇入，不会穿过站名。
            proxy = CGPoint(x: width * (path ? 0.325 : 0.385), y: RouteMap.top + RouteMap.row / 2 + 19)
            var stops: [Stop] = []
            if let node = map[map.primaryLink] { stops.append(Stop(node: node, x: mac + Self.gap / 2, above: false)) }
            let upstream = map[NetworkMap.upstream], start = mac + Self.gap, room = inner - start
            if path, let node = map[NetworkMap.gateway] { stops.append(Stop(node: node, x: start + room * (upstream == nil ? 0.58 : 0.42), above: true)) }
            if let node = upstream { stops.append(Stop(node: node, x: start + room * 0.84, above: false)) }
            // 收起时给网卡的站名留出位置。
            var fork = inner + (path ? 10 : 42)
            if let node = map[NetworkMap.carrier] {
                fork = inner + 24
                stops.append(Stop(node: node, x: fork, above: true))
            }
            self.fork = fork
            // 有运营商站时多留一段，线不压住站名。
            site = fork + (map[NetworkMap.carrier] == nil ? 44 : 52)
            self.stops = stops
            let hasProxy = map[NetworkMap.proxied] != nil
            proxiedWidth = hasProxy ? RouteMap.thickness(map[NetworkMap.proxied]?.traffic.total ?? 0) : 0
            directWidth = RouteMap.thickness(map[NetworkMap.direct]?.traffic.total ?? 0)
            proxiedY = middle - (directWidth + 2) / 2
            directY = hasProxy ? middle + (proxiedWidth + 2) / 2 : middle
        }
    }

    /// 每秒 1 KB 约 4 点，1 MB 约 7 点；没有流量时只留细线。
    static func thickness(_ rate: Double) -> CGFloat { rate < 1 ? 1.5 : min(9, 1.5 + 0.9 * log10(rate + 1)) }

    private func rowY(_ index: Int) -> CGFloat { Self.top + (CGFloat(index) + 0.5) * Self.row }

    /// 悬停或点开的应用、站点所涉及的连接。弹窗开着时以弹窗为准。
    private var focus: Set<NetworkConnection.Key>? {
        let id = selected ?? hovered
        if let app = apps.first(where: { $0.nodeID == id }) { return Set((app.proxied + app.direct).map(\.key)) }
        return (proxied + direct).first { $0.id == id }.map { Set($0.connections.map(\.key)) }
    }

    private func zones(_ layout: Layout) -> some View {
        let gap = Layout.gap, bottom = map.branches.isEmpty ? ModaRadius.panel : 4
        return ZStack(alignment: .topLeading) {
            zone(x: 0, width: layout.mac, height: layout.height, fill: ModaTheme.card, radii: .init(topLeading: ModaRadius.panel, bottomLeading: bottom, bottomTrailing: 4, topTrailing: 4))
            if map.showsPath { zone(x: layout.mac + gap, width: layout.inner - layout.mac - gap, height: layout.height, fill: ModaTheme.well, radii: .init(topLeading: 4, bottomLeading: 4, bottomTrailing: 4, topTrailing: 4)) }
            zone(x: layout.inner + gap, width: layout.width - layout.inner - gap, height: layout.height, fill: ModaTheme.card, radii: .init(topLeading: 4, bottomLeading: 4, bottomTrailing: bottom, topTrailing: ModaRadius.panel))
            if let host = map[NetworkMap.host] {
                Button { selected = host.id } label: {
                    HStack(spacing: 5) {
                        Text(host.title)
                        Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold)).foregroundStyle(ModaTheme.textTertiary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(tr("查看对外开放的端口和本机内部连接", "See open ports and connections inside this Mac"))
                .modifier(NodePopover(node: host, selected: $selected, detail: detail))
                .offset(x: 12, y: 11)
            }
            if map.showsPath { Text(tr("内网", "Private")).offset(x: layout.mac + gap + 12, y: 11) }
            Text(tr("目标站点", "Destinations")).offset(x: layout.inner + gap + 12, y: 11)
        }
        .font(ModaTypography.caption.weight(.semibold)).foregroundStyle(ModaTheme.quiet)
    }

    private func zone(x: CGFloat, width: CGFloat, height: CGFloat, fill: Color, radii: RectangleCornerRadii) -> some View {
        UnevenRoundedRectangle(cornerRadii: radii, style: .continuous).fill(fill).frame(width: max(0, width), height: height).offset(x: x)
    }

    private func lines(_ layout: Layout, _ outside: [Line]) -> some View {
        let focus = focus
        return Canvas { context, _ in
            guard let first = layout.stops.first else { return }
            func draw(_ path: Path, _ color: Color, _ width: CGFloat, _ opacity: Double) {
                context.stroke(path, with: .color(color.opacity(opacity)), style: StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round))
            }
            func curve(_ a: CGPoint, _ b: CGPoint) -> Path {
                Path { path in
                    let middle = (a.x + b.x) / 2
                    path.move(to: a)
                    path.addCurve(to: b, control1: CGPoint(x: middle, y: a.y), control2: CGPoint(x: middle, y: b.y))
                }
            }
            func lit(_ list: [NetworkConnection]) -> Bool? { focus.map { keys in list.contains { keys.contains($0.key) } } }
            func strength(_ list: [NetworkConnection], _ rate: Double) -> Double { lit(list).map { $0 ? 1 : 0.07 } ?? (rate < 1 ? 0.25 : 0.6) }
            for (index, app) in apps.enumerated() {
                let y = rowY(index)
                if !app.direct.isEmpty {
                    let rate = app.directRate.total
                    draw(curve(CGPoint(x: layout.appEnd, y: y + (app.proxied.isEmpty ? 0 : 3)), CGPoint(x: first.x, y: layout.directY)),
                         NetworkTint.direct, Self.thickness(rate) * 0.7, strength(app.direct, rate))
                }
                if !app.proxied.isEmpty {
                    let rate = app.proxiedRate.total
                    draw(curve(CGPoint(x: layout.appEnd, y: y - (app.direct.isEmpty ? 0 : 3)), layout.proxy),
                         NetworkTint.proxied, Self.thickness(rate) * 0.7, strength(app.proxied, rate))
                }
            }
            for line in outside {
                guard let site = line.site else { continue }
                let y = line.exit.id == NetworkMap.proxied ? layout.proxiedY : layout.directY, end = CGPoint(x: layout.site - 7, y: line.y)
                let opacity = strength(site.connections, site.traffic.total)
                draw(curve(CGPoint(x: max(layout.fork, first.x), y: y), end), line.color, Self.thickness(site.traffic.total) * 0.6, opacity)
                context.fill(Path(ellipseIn: CGRect(x: end.x - 3.5, y: end.y - 3.5, width: 7, height: 7)), with: .color(line.color.opacity(max(opacity, 0.35))))
            }
            let last = max(layout.fork, first.x)
            func trunk(_ id: String) -> Double {
                let sites = id == NetworkMap.proxied ? proxied : direct
                return lit(sites.flatMap(\.connections)) == false ? 0.15 : 1
            }
            if map[NetworkMap.proxied] != nil {
                // 被规则判为直连的站点也先经过代理这一段。
                draw(curve(layout.proxy, CGPoint(x: first.x, y: layout.proxiedY)), NetworkTint.proxied, layout.proxiedWidth, lit(apps.flatMap(\.proxied)) == false ? 0.15 : 1)
                draw(Path { $0.move(to: CGPoint(x: first.x, y: layout.proxiedY)); $0.addLine(to: CGPoint(x: last, y: layout.proxiedY)) },
                     NetworkTint.proxied, layout.proxiedWidth, trunk(NetworkMap.proxied))
            }
            draw(Path { $0.move(to: CGPoint(x: first.x, y: layout.directY)); $0.addLine(to: CGPoint(x: last, y: layout.directY)) },
                 NetworkTint.direct, layout.directWidth, trunk(NetworkMap.direct))
        }
        .frame(height: layout.height)
        .allowsHitTesting(false).accessibilityHidden(true)
    }

    private func highlight(_ id: String) -> Color { selected == id || (selected == nil && hovered == id) ? ModaTheme.selectedFill : .clear }

    private func appRow(_ app: Passenger) -> some View {
        let node = MapNode(id: app.nodeID, tier: .host, symbol: "", title: app.name, connections: app.proxied + app.direct)
        return Button { selected = node.id } label: {
            HStack(spacing: 6) {
                if app.id == Passenger.others {
                    Image(systemName: "ellipsis").font(.system(size: 12, weight: .semibold)).foregroundStyle(ModaTheme.quiet).frame(width: 18, height: 18)
                } else {
                    AppIcon(id: app.id)
                }
                Text(verbatim: app.name).font(ModaTypography.caption.weight(app.total >= 1 ? .medium : .regular)).lineLimit(1).truncationMode(.tail)
                    .foregroundStyle(app.total >= 1 && app.id != Passenger.others ? ModaTheme.ink : ModaTheme.quiet)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 4).frame(height: 26)
            .background(highlight(node.id), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 ? node.id : hovered == node.id ? nil : hovered }
        .help("\(app.name)\n" + tr("经代理 \(Format.disk(app.proxiedRate.total, rate: true))，直连 \(Format.disk(app.directRate.total, rate: true))",
                                   "Via proxy \(Format.disk(app.proxiedRate.total, rate: true)), direct \(Format.disk(app.directRate.total, rate: true))"))
        .modifier(NodePopover(node: node, selected: $selected, detail: detail))
    }

    private func siteRow(_ site: NetworkSite) -> some View {
        let named = site.kind == .named
        return Button { selected = site.id } label: {
            HStack(spacing: 5) {
                SiteFlags(codes: site.codes)
                Text(verbatim: site.name)
                    .font(named ? ModaTypography.caption.weight(.medium) : .system(size: 11).monospacedDigit())
                    .foregroundStyle(named && site.traffic.total >= 1 ? ModaTheme.ink : ModaTheme.quiet)
                    .lineLimit(1).minimumScaleFactor(0.8).truncationMode(.middle)
                Spacer(minLength: 0)
                // 谁在访问，流量最多的一个。
                if site.kind != .others, let app = site.apps.first { AppIcon(id: app, size: 14) }
            }
            .padding(.horizontal, 4).frame(height: 21)
            .background(highlight(site.id), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 ? site.id : hovered == site.id ? nil : hovered }
        .help("\(site.name)\n\(Format.disk(site.traffic.total, rate: true))")
        .modifier(NodePopover(node: site.node, selected: $selected, detail: detail))
    }

    private func exitRow(_ node: MapNode, color: Color) -> some View {
        Button { selected = node.id } label: {
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: node.title).font(ModaTypography.caption.weight(.semibold)).foregroundStyle(color)
                TrafficText(traffic: node.traffic).font(.system(size: 10).monospacedDigit())
            }
            .padding(.horizontal, 4).frame(maxWidth: .infinity, alignment: .leading).frame(height: 34).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("\(node.title)\n\(node.detail)")
        .modifier(NodePopover(node: node, selected: $selected, detail: detail))
    }

    @ViewBuilder private func station(_ stop: Stop, _ layout: Layout) -> some View {
        stationButton(stop.node, at: CGPoint(x: stop.x, y: layout.middle)) {
            Circle().fill(ModaTheme.card).overlay(Circle().strokeBorder(ModaTheme.quiet, lineWidth: 1.5))
                .overlay(Image(systemName: stop.node.symbol).font(.system(size: 11, weight: .semibold)).foregroundStyle(ModaTheme.ink))
        }
        label(stop.node.title, stop.node.detail, color: ModaTheme.ink)
            .position(x: stop.x, y: layout.middle + (stop.above ? -33 : 33))
    }

    @ViewBuilder private func proxyStation(_ node: MapNode, _ layout: Layout) -> some View {
        stationButton(node, at: layout.proxy) {
            Circle().fill(NetworkTint.proxied)
                .overlay(Image(systemName: node.symbol).font(.system(size: 11, weight: .semibold)).foregroundStyle(ModaTheme.card))
        }
        label(node.title, node.detail, color: NetworkTint.proxied)
            .position(x: layout.proxy.x, y: layout.proxy.y - 31)
    }

    private func stationButton(_ node: MapNode, at point: CGPoint, @ViewBuilder marker: () -> some View) -> some View {
        Button { selected = node.id } label: {
            marker().frame(width: 26, height: 26).scaleEffect(selected == node.id ? 1.15 : 1).frame(width: 34, height: 40).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("\(node.title)\n\(node.detail)")
        .accessibilityLabel(node.title).accessibilityValue(node.detail)
        .modifier(NodePopover(node: node, selected: $selected, detail: detail))
        .position(point)
    }

    private func label(_ title: String, _ detail: String, color: Color) -> some View {
        VStack(spacing: 1) {
            Text(verbatim: title).font(ModaTypography.caption.weight(.semibold)).foregroundStyle(color)
            Text(verbatim: detail).font(.system(size: 10).monospacedDigit()).foregroundStyle(ModaTheme.textTertiary)
        }
        .lineLimit(1).frame(maxWidth: 90).allowsHitTesting(false).accessibilityHidden(true)
    }
}

// MARK: - 支线

/// 虚拟机、容器、VPN 等从本机分出的网络。
struct BranchMap: View {
    let nodes: [MapNode]
    @Binding var selected: String?
    let detail: (MapNode) -> AnyView

    private static let row: CGFloat = 34, top: CGFloat = 36, stem: CGFloat = 23

    var body: some View {
        let height = Self.top + CGFloat(nodes.count) * Self.row + 8
        ZStack(alignment: .topLeading) {
            UnevenRoundedRectangle(cornerRadii: .init(topLeading: 4, bottomLeading: ModaRadius.panel, bottomTrailing: ModaRadius.panel, topTrailing: 4), style: .continuous)
                .fill(ModaTheme.well)
            Path { path in
                for index in nodes.indices {
                    let y = Self.top + (CGFloat(index) + 0.5) * Self.row
                    path.move(to: CGPoint(x: Self.stem, y: index == 0 ? -10 : Self.top + (CGFloat(index) - 0.5) * Self.row - 8))
                    path.addLine(to: CGPoint(x: Self.stem, y: y - 8))
                    path.addQuadCurve(to: CGPoint(x: Self.stem + 8, y: y), control: CGPoint(x: Self.stem, y: y))
                    path.addLine(to: CGPoint(x: Self.stem + 17, y: y))
                }
            }
            .stroke(NetworkTint.virtual.opacity(0.6), style: StrokeStyle(lineWidth: 2, lineCap: .round))
            .accessibilityHidden(true)
            Text(nodes.contains { $0.tier == .link } ? tr("虚拟网与其他网卡", "Virtual networks and other interfaces") : tr("虚拟网", "Virtual networks"))
                .font(ModaTypography.caption.weight(.semibold)).foregroundStyle(NetworkTint.virtual).offset(x: 48, y: 12)
            VStack(spacing: 0) { ForEach(nodes) { row($0) } }.padding(.leading, 42).padding(.trailing, 8).offset(y: Self.top)
        }
        .frame(height: height)
        .padding(.top, 4)
    }

    private func row(_ node: MapNode) -> some View {
        // 空闲网络和系统自用链路退到次要。
        let idle = node.id == "system" || node.id == "container-empty"
        return Button { selected = node.id } label: {
            HStack(spacing: 8) {
                Image(systemName: node.symbol).font(.system(size: 12, weight: .medium)).foregroundStyle(idle ? ModaTheme.textTertiary : NetworkTint.virtual).frame(width: 18)
                Text(verbatim: node.title).font(ModaTypography.caption.weight(idle ? .regular : .semibold)).foregroundStyle(idle ? ModaTheme.quiet : ModaTheme.ink)
                    .lineLimit(1).truncationMode(.middle)
                if node.members > 0 {
                    HStack(spacing: 3) {
                        ForEach(0..<min(node.members, 12), id: \.self) { _ in Circle().fill(NetworkTint.virtual.opacity(0.75)).frame(width: 5, height: 5) }
                        if node.members > 12 { Text(verbatim: "+\(node.members - 12)").font(.system(size: 10)).foregroundStyle(ModaTheme.quiet) }
                    }
                    .accessibilityElement().accessibilityLabel(tr("\(node.members) 个容器", "\(node.members) containers"))
                }
                Spacer(minLength: 8)
                if node.traffic.total >= 1 { TrafficText(traffic: node.traffic).font(.system(size: 11).monospacedDigit()) }
                Text(verbatim: node.detail).font(.system(size: 11).monospacedDigit()).foregroundStyle(ModaTheme.quiet).lineLimit(1).fixedSize()
            }
            .padding(.horizontal, 6).frame(height: Self.row - 4)
            .background(selected == node.id ? ModaTheme.selectedFill : .clear, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .frame(height: Self.row).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .modifier(NodePopover(node: node, selected: $selected, detail: detail))
    }
}

// MARK: - 详情

struct NetworkNodeDetail: View {
    let node: MapNode
    @ObservedObject var monitor: Monitor
    @ObservedObject var network: NetworkMonitor
    @ViewState private var expanded: String?
    @ViewState private var allFacts = false
    @ViewState private var allApps = false

    private struct AppTraffic: Identifiable {
        let id: String
        let name: String
        let connections: [NetworkConnection]
        let traffic: Traffic
    }

    private var apps: [AppTraffic] {
        let names = monitor.appNames
        return Dictionary(grouping: node.connections) { network.owners[$0.pid] ?? $0.process }.map { id, list in
            AppTraffic(id: id, name: names[id] ?? Usage.baseName(id), connections: list, traffic: list.reduce(Traffic()) { $0 + network.rate(of: $1) })
        }.sorted { a, b in
            a.traffic.total != b.traffic.total ? a.traffic.total > b.traffic.total : (a.connections.count, b.id) > (b.connections.count, a.id)
        }
    }

    var body: some View {
        let apps = apps, limit = 8, isApp = node.id.hasPrefix("app.") && apps.count == 1
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                if !node.codes.isEmpty { FlagStack(codes: node.codes, size: 16, limit: 6).alignmentGuide(.firstTextBaseline) { $0[.bottom] - 3 } }
                Text(verbatim: node.title).font(.system(size: 15, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 8)
                if isApp {
                    TrafficText(traffic: apps[0].traffic).font(ModaTypography.caption.monospacedDigit())
                } else {
                    Text(verbatim: node.detail).font(ModaTypography.caption.monospacedDigit()).foregroundStyle(ModaTheme.quiet).textSelection(.enabled)
                }
            }
            if !node.facts.isEmpty {
                VStack(alignment: .leading, spacing: 7) {
                    if let title = node.factsTitle { heading(title) }
                    ForEach(Array(node.facts.prefix(allFacts ? .max : limit).enumerated()), id: \.offset) { _, fact in
                        HStack(spacing: 10) {
                            if !fact.codes.isEmpty { FlagStack(codes: fact.codes, limit: 6) }
                            Text(verbatim: fact.title).foregroundStyle(node.factsTitle == nil ? ModaTheme.quiet : ModaTheme.ink)
                            Spacer(minLength: 0)
                            Text(verbatim: fact.value).monospacedDigit().textSelection(.enabled)
                        }
                        .lineLimit(1).truncationMode(.middle).font(ModaTypography.caption)
                    }
                    more($allFacts, node.facts.count, limit)
                }
            }
            if isApp {
                VStack(alignment: .leading, spacing: 2) { remotes(apps[0]) }
            } else if !apps.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    if apps.count > 1 || !node.facts.isEmpty { heading(node.id == NetworkMap.host ? tr("本机内部连接", "Connections inside this Mac") : tr("经过这里的应用", "Apps passing through")).padding(.bottom, 3) }
                    ForEach(apps.prefix(allApps ? .max : limit)) { row($0) }
                    more($allApps, apps.count, limit)
                }
            } else if node.facts.isEmpty {
                Text(tr("现在没有连接。", "No connections right now.")).font(ModaTypography.caption).foregroundStyle(ModaTheme.quiet)
            }
        }
        .foregroundStyle(ModaTheme.ink)
    }

    private func heading(_ text: String) -> some View {
        Text(text).font(ModaTypography.caption.weight(.semibold)).foregroundStyle(ModaTheme.quiet)
    }

    @ViewBuilder private func more(_ all: Binding<Bool>, _ count: Int, _ limit: Int) -> some View {
        if count > limit {
            Button(all.wrappedValue ? tr("收起", "Show less") : tr("显示全部 \(count) 个", "Show all \(count)")) { all.wrappedValue.toggle() }
                .buttonStyle(.plain).foregroundStyle(ModaTheme.accentText).font(ModaTypography.caption).frame(minHeight: 24)
        }
    }

    @ViewBuilder private func row(_ app: AppTraffic) -> some View {
        let open = expanded == app.id
        Button { expanded = open ? nil : app.id } label: {
            HStack(spacing: 7) {
                AppIcon(id: app.id)
                Text(verbatim: app.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                Text(verbatim: "\(app.connections.count)").foregroundStyle(ModaTheme.textTertiary)
                    .accessibilityLabel(tr("\(app.connections.count) 条连接", "\(app.connections.count) connections"))
                DisclosureChevron(expanded: open)
                Spacer(minLength: 6)
                TrafficText(traffic: app.traffic)
            }
            .font(ModaTypography.caption.monospacedDigit()).frame(minHeight: 28).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        if open { remotes(app).padding(.leading, 25) }
    }

    private func remotes(_ app: AppTraffic) -> some View {
        let groups = Dictionary(grouping: app.connections) { item in
            let site = network.topology.site(of: item)
            return "\(site?.host ?? item.remote.address?.text ?? "*") \((site?.port ?? item.remote.port).map(String.init) ?? "*")"
        }
            .map { (key: $0.key, list: $0.value, traffic: $0.value.reduce(Traffic()) { $0 + network.rate(of: $1) }) }
            .sorted { $0.traffic.total != $1.traffic.total ? $0.traffic.total > $1.traffic.total : $0.key < $1.key }
        return ForEach(groups, id: \.key) { group in
            let first = group.list[0], site = network.topology.site(of: first), viaProxy = network.topology.zone(of: first) == .proxy
            HStack(spacing: 6) {
                Circle().fill(viaProxy && site?.isDirect != true ? NetworkTint.proxied : NetworkTint.direct).frame(width: 5, height: 5).accessibilityHidden(true)
                SiteFlags(codes: group.list.reduce(into: []) { result, item in network.codes(of: item).forEach { if !result.contains($0) { result.append($0) } } }, size: 13)
                Text(verbatim: site?.host ?? (viaProxy ? tr("未识别的站点", "Unidentified site") : first.remote.address?.text ?? "*"))
                    .foregroundStyle(site == nil ? ModaTheme.quiet : ModaTheme.ink)
                    .textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                Text(verbatim: (site?.port ?? first.remote.port).map(String.init) ?? "").foregroundStyle(ModaTheme.textTertiary)
                if group.list.count > 1 { Text(verbatim: "× \(group.list.count)").foregroundStyle(ModaTheme.textTertiary) }
                Spacer(minLength: 6)
                TrafficText(traffic: group.traffic)
            }
            .font(.system(size: 11).monospacedDigit()).foregroundStyle(ModaTheme.quiet).frame(minHeight: 21)
        }
    }
}

/// 不知道在哪里时用淡色地球占位，各行的名称仍然对齐。
struct SiteFlags: View {
    let codes: [String]
    var size: CGFloat = 14
    var isPrivate = false

    var body: some View {
        if codes.isEmpty {
            Image(systemName: isPrivate ? "house" : "globe").font(.system(size: size * 0.8)).foregroundStyle(ModaTheme.textTertiary.opacity(0.6)).frame(width: size, height: size)
                .help(isPrivate ? tr("内网地址", "Private address") : tr("所在地未知", "Location unknown")).accessibilityHidden(true)
        } else {
            FlagStack(codes: codes, size: size)
        }
    }
}

/// 开启前说明会发出什么；开启后查不通时说明原因。
struct LocateSitesPrompt: View {
    @ObservedObject var network: NetworkMonitor

    var body: some View {
        if network.locatesSites {
            if network.locator.failing {
                ModaInlineBanner(tone: .warning, message: tr("连不上 Cloudflare DNS，部分代理站点暂时没有国旗。每分钟自动重试。", "Can’t reach Cloudflare DNS, so some proxied sites have no flag. Retrying every minute."))
            }
        } else if !network.unlocated.isEmpty {
            ModaInlineBanner(tone: .info, message: tr("经代理的域名要查询后才能显示国旗。查询经你的代理发给 Cloudflare DNS（cloudflare-dns.com），只含域名。",
                                                  "Flags for proxied sites need a DNS lookup. Host names are sent through your proxy to Cloudflare DNS (cloudflare-dns.com)."),
                         actionTitle: tr("显示国旗", "Show flags"), onAction: { network.locatesSites = true })
        }
    }
}

/// 网络页的颜色各有固定含义：线路三种，收发两种，互不借用。
enum NetworkTint {
    static let proxied = ModaTheme.accent, direct = ModaTheme.success
    static let virtual = tint(0xA23B86, 0xE59AD2), down = tint(0x0A7896, 0x55C4E4), up = tint(0xB5540F, 0xFFA765)

    static func exit(_ id: String) -> Color { id == NetworkMap.proxied ? proxied : direct }

    private static func tint(_ light: Int, _ dark: Int) -> Color {
        func color(_ hex: Int) -> NSColor {
            NSColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        }
        return ModaTheme.dynamicColor(light: color(light), dark: color(dark))
    }
}

struct TrafficText: View {
    let traffic: Traffic

    var body: some View {
        HStack(spacing: 6) {
            part("arrow.down", traffic.down, tr("下载", "Down"), NetworkTint.down)
            part("arrow.up", traffic.up, tr("上传", "Up"), NetworkTint.up)
        }
    }

    private func part(_ symbol: String, _ value: Double, _ label: String, _ tint: Color) -> some View {
        HStack(spacing: 2) {
            Image(systemName: symbol).font(.system(size: 8, weight: .bold)).foregroundStyle(value >= 1 ? tint : ModaTheme.textTertiary)
            Text(verbatim: Format.disk(value, rate: true)).lineLimit(1).foregroundStyle(value >= 1 ? ModaTheme.ink : ModaTheme.textTertiary)
        }
        .fixedSize()
        .accessibilityElement(children: .ignore).accessibilityLabel(label).accessibilityValue(Format.disk(value, rate: true))
    }
}
