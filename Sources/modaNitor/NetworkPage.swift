import ModaAppCore
import ModaDesign
import SwiftUI

struct NetworkPage: View {
    @ObservedObject var monitor: Monitor
    @ObservedObject var network: NetworkMonitor
    @ViewState private var selected: String?
    @ViewState private var hovered: String?
    @ViewState private var pinned: [String] = []

    var body: some View {
        Group {
            if let map = network.map {
                HStack(spacing: 14) {
                    if map[NetworkMap.proxied] != nil {
                        LegendItem(title: tr("经代理", "Via proxy"), color: ModaTheme.accent, line: true)
                        LegendItem(title: tr("直连", "Direct"), color: ModaTheme.success, line: true)
                    }
                    Spacer(minLength: 0)
                    Button(network.probing ? tr("正在探测…", "Tracing…") : tr("探测外网路径", "Trace internet path")) { Task { await network.probeOutside() } }
                        .disabled(network.probing)
                        .help(tr("向公共 DNS 逐跳探测，并向 Cloudflare 查询出口 IP。", "Traces hops to a public DNS server and asks Cloudflare for your public IP."))
                }
                .font(ModaTypography.caption)
                .buttonStyle(ActionStyle(size: .small))
                if network.connectionsUnavailable {
                    ModaInlineBanner(tone: .warning, message: tr("暂时读不到连接，图中只有网卡和路由。", "Connections are unavailable. Only interfaces and routes are shown."))
                }
                let snapshot = monitor.snapshot
                let names = Dictionary((snapshot?.apps ?? []).map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
                let apps = map.passengers(owners: snapshot?.ownerByPID ?? [:], names: names, limit: 7, pinned: pinned, rate: network.rate)
                VStack(spacing: 0) {
                    RouteMap(map: map, apps: apps, selected: $selected, hovered: $hovered, detail: detail)
                        .onChange(of: hovered != nil || selected != nil) { _, busy in
                            pinned = busy ? apps.map(\.id).filter { $0 != Passenger.others } : []
                        }
                    if !map.branches.isEmpty { BranchMap(nodes: map.branches, selected: $selected, detail: detail) }
                }
            } else {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity)
            }
            Text(tr("线越粗，流量越大。每 5 秒读取一次，离开此页即停止，不读取内容，也不保存。探测会向外网发送请求。",
                    "Thicker lines carry more traffic. Refreshes every 5 seconds while open. Contents are never read or saved. Tracing sends requests to the internet."))
                .font(ModaTypography.caption).foregroundStyle(ModaTheme.quiet).fixedSize(horizontal: false, vertical: true)
        }
        .task {
            while !Task.isCancelled {
                await network.refresh()
                try? await Task.sleep(for: .seconds(5))
            }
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

/// 应用从左侧上车，经过本机代理、网卡和各级网络，到右侧的出口。
struct RouteMap: View {
    let map: NetworkMap
    let apps: [Passenger]
    @Binding var selected: String?
    @Binding var hovered: String?
    let detail: (MapNode) -> AnyView

    fileprivate static let row: CGFloat = 29, top: CGFloat = 38
    private var height: CGFloat { max(262, Self.top + CGFloat(apps.count) * Self.row + 14) }

    var body: some View {
        GeometryReader { proxy in
            let layout = Layout(width: proxy.size.width, height: height, map: map)
            ZStack(alignment: .topLeading) {
                zones(layout)
                lines(layout)
                ForEach(Array(apps.enumerated()), id: \.element.id) { index, app in
                    appRow(app).frame(width: layout.appEnd - 14, alignment: .leading)
                        .position(x: 10 + (layout.appEnd - 14) / 2, y: rowY(index))
                }
                ForEach(layout.stops) { station($0, layout) }
                if let node = map[NetworkMap.proxy] { proxyStation(node, layout) }
                if let node = map[NetworkMap.proxied] { exit(node, y: layout.proxiedEnd.y, above: true, color: ModaTheme.accent, layout) }
                if map.primaryLink != nil, let node = map[NetworkMap.direct] {
                    exit(node, y: layout.directEnd.y, above: false, color: ModaTheme.success, layout)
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
        let mac: CGFloat, inner: CGFloat, middle: CGFloat, appEnd: CGFloat
        let proxy: CGPoint, proxiedEnd: CGPoint, directEnd: CGPoint
        let fork: CGFloat
        let stops: [Stop]
        let proxiedWidth: CGFloat, directWidth: CGFloat
        let proxiedY: CGFloat, directY: CGFloat
        static let gap: CGFloat = 4

        init(width: CGFloat, height: CGFloat, map: NetworkMap) {
            self.width = width
            self.height = height
            mac = width * 0.46
            inner = width * 0.72
            middle = (height + 24) / 2
            appEnd = mac * 0.52
            // 放在应用行的上沿，线都从下方汇入，不会穿过站名。
            proxy = CGPoint(x: mac * 0.77, y: RouteMap.top + RouteMap.row / 2 + 17)
            let hasProxy = map[NetworkMap.proxied] != nil
            directEnd = CGPoint(x: width - 46, y: hasProxy ? middle + 42 : middle)
            proxiedEnd = CGPoint(x: width - 46, y: middle - 42)
            var stops: [Stop] = []
            if let node = map[map.primaryLink] { stops.append(Stop(node: node, x: mac + Self.gap / 2, above: false)) }
            let upstream = map[NetworkMap.upstream], start = mac + Self.gap, room = inner - start
            if let node = map[NetworkMap.gateway] { stops.append(Stop(node: node, x: start + room * (upstream == nil ? 0.55 : 0.38), above: true)) }
            if let node = upstream { stops.append(Stop(node: node, x: start + room * 0.8, above: false)) }
            var fork = inner + 14
            if let node = map[NetworkMap.carrier] {
                fork = inner + (width - inner) * 0.24
                stops.append(Stop(node: node, x: fork, above: true))
            }
            self.fork = fork
            self.stops = stops
            proxiedWidth = hasProxy ? RouteMap.thickness(map[NetworkMap.proxied]?.traffic.total ?? 0) : 0
            directWidth = RouteMap.thickness(map[NetworkMap.direct]?.traffic.total ?? 0)
            proxiedY = middle - (directWidth + 2) / 2
            directY = hasProxy ? middle + (proxiedWidth + 2) / 2 : middle
        }
    }

    /// 每秒 1 KB 约 4 点，1 MB 约 7 点；没有流量时只留细线。
    static func thickness(_ rate: Double) -> CGFloat { rate < 1 ? 1.5 : min(9, 1.5 + 0.9 * log10(rate + 1)) }

    private func rowY(_ index: Int) -> CGFloat { Self.top + (CGFloat(index) + 0.5) * Self.row }

    private func zones(_ layout: Layout) -> some View {
        let gap = Layout.gap
        return ZStack(alignment: .topLeading) {
            zone(x: 0, width: layout.mac, fill: ModaTheme.card, radii: .init(topLeading: ModaRadius.panel, bottomLeading: map.branches.isEmpty ? ModaRadius.panel : 4, bottomTrailing: 4, topTrailing: 4))
            zone(x: layout.mac + gap, width: layout.inner - layout.mac - gap, fill: ModaTheme.well, radii: .init(topLeading: 4, bottomLeading: 4, bottomTrailing: 4, topTrailing: 4))
            zone(x: layout.inner + gap, width: layout.width - layout.inner - gap, fill: ModaTheme.well, radii: .init(topLeading: 4, bottomLeading: 4, bottomTrailing: map.branches.isEmpty ? ModaRadius.panel : 4, topTrailing: ModaRadius.panel))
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
            Text(tr("内网", "Private network")).offset(x: layout.mac + gap + 12, y: 11)
            Text(tr("外网", "Internet")).offset(x: layout.inner + gap + 12, y: 11)
        }
        .font(ModaTypography.sectionTitle)
    }

    private func zone(x: CGFloat, width: CGFloat, fill: Color, radii: RectangleCornerRadii) -> some View {
        UnevenRoundedRectangle(cornerRadii: radii, style: .continuous).fill(fill).frame(width: max(0, width), height: height).offset(x: x)
    }

    private func lines(_ layout: Layout) -> some View {
        Canvas { context, _ in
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
            // 弹窗开着时只亮它对应的应用。
            let hover = apps.first { app in selected.map { $0 == "app.\(app.id)" } ?? (app.id == hovered) }
            for (index, app) in apps.enumerated() {
                let y = rowY(index), focus = hover.map { $0.id == app.id }
                func strength(_ rate: Double) -> Double { focus.map { $0 ? 1 : 0.08 } ?? (rate < 1 ? 0.28 : 0.6) }
                if !app.direct.isEmpty {
                    let rate = app.directRate.total
                    draw(curve(CGPoint(x: layout.appEnd, y: y + (app.proxied.isEmpty ? 0 : 3)), CGPoint(x: first.x, y: layout.directY)),
                         ModaTheme.success, Self.thickness(rate) * 0.7, strength(rate))
                }
                if !app.proxied.isEmpty {
                    let rate = app.proxiedRate.total
                    draw(curve(CGPoint(x: layout.appEnd, y: y - (app.direct.isEmpty ? 0 : 3)), layout.proxy),
                         ModaTheme.accent, Self.thickness(rate) * 0.7, strength(rate))
                }
            }
            let last = max(layout.fork, first.x)
            if map[NetworkMap.proxied] != nil {
                var path = curve(layout.proxy, CGPoint(x: first.x, y: layout.proxiedY))
                path.addLine(to: CGPoint(x: last, y: layout.proxiedY))
                path.addPath(curve(CGPoint(x: last, y: layout.proxiedY), layout.proxiedEnd))
                draw(path, ModaTheme.accent, layout.proxiedWidth, hover.map { !$0.proxied.isEmpty } == false ? 0.15 : 1)
            }
            var path = Path()
            path.move(to: CGPoint(x: first.x, y: layout.directY))
            path.addLine(to: CGPoint(x: last, y: layout.directY))
            path.addPath(curve(CGPoint(x: last, y: layout.directY), layout.directEnd))
            draw(path, ModaTheme.success, layout.directWidth, hover.map { !$0.direct.isEmpty } == false ? 0.15 : 1)
        }
        .frame(height: height)
        .allowsHitTesting(false).accessibilityHidden(true)
    }

    private func appRow(_ app: Passenger) -> some View {
        let node = MapNode(id: "app.\(app.id)", tier: .host, symbol: "", title: app.name, connections: app.proxied + app.direct)
        return Button { selected = node.id } label: {
            HStack(spacing: 6) {
                if app.id == Passenger.others {
                    Image(systemName: "ellipsis").font(.system(size: 12, weight: .semibold)).foregroundStyle(ModaTheme.quiet).frame(width: 18, height: 18)
                } else {
                    AppIcon(id: app.id)
                }
                Text(verbatim: app.name).font(ModaTypography.caption.weight(.medium)).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 4).frame(height: 26)
            .background(selected == node.id || (selected == nil && hovered == app.id) ? ModaTheme.selectedFill : .clear, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 ? app.id : hovered == app.id ? nil : hovered }
        .help("\(app.name)\n" + tr("经代理 \(Format.disk(app.proxiedRate.total, rate: true))，直连 \(Format.disk(app.directRate.total, rate: true))",
                                   "Via proxy \(Format.disk(app.proxiedRate.total, rate: true)), direct \(Format.disk(app.directRate.total, rate: true))"))
        .modifier(NodePopover(node: node, selected: $selected, detail: detail))
    }

    @ViewBuilder private func station(_ stop: Stop, _ layout: Layout) -> some View {
        let tall = layout.proxiedWidth + layout.directWidth + 12
        stationButton(stop.node, at: CGPoint(x: stop.x, y: layout.middle)) {
            Capsule().fill(ModaTheme.card).overlay(Capsule().strokeBorder(ModaTheme.ink, lineWidth: 2)).frame(width: 13, height: max(17, tall))
        }
        label(stop.node.title, stop.node.detail, alignment: .center)
            .position(x: stop.x, y: layout.middle + (stop.above ? -1 : 1) * (max(17, tall) / 2 + 20))
    }

    @ViewBuilder private func proxyStation(_ node: MapNode, _ layout: Layout) -> some View {
        stationButton(node, at: layout.proxy) {
            Circle().fill(ModaTheme.card).overlay(Circle().strokeBorder(ModaTheme.accent, lineWidth: 3)).frame(width: 18, height: 18)
        }
        label(node.title, node.detail, alignment: .center)
            .position(x: layout.proxy.x, y: layout.proxy.y - 29)
    }

    @ViewBuilder private func exit(_ node: MapNode, y: CGFloat, above: Bool, color: Color, _ layout: Layout) -> some View {
        stationButton(node, at: CGPoint(x: layout.width - 46, y: y)) {
            Circle().fill(color).overlay(Circle().strokeBorder(ModaTheme.card, lineWidth: 2)).frame(width: 16, height: 16)
        }
        VStack(alignment: .trailing, spacing: 2) {
            label(node.title, node.detail, alignment: .trailing)
            TrafficText(traffic: node.traffic).font(.system(size: 10).monospacedDigit())
        }
        .allowsHitTesting(false)
        .frame(width: layout.width - layout.inner - 12, alignment: .trailing)
        .position(x: (layout.inner + layout.width) / 2 - 2, y: y + (above ? -36 : 36))
    }

    private func stationButton(_ node: MapNode, at point: CGPoint, @ViewBuilder marker: () -> some View) -> some View {
        Button { selected = node.id } label: {
            marker().scaleEffect(selected == node.id ? 1.2 : 1).frame(width: 34, height: 40).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("\(node.title)\n\(node.detail)")
        .accessibilityLabel(node.title).accessibilityValue(node.detail)
        .modifier(NodePopover(node: node, selected: $selected, detail: detail))
        .position(point)
    }

    private func label(_ title: String, _ detail: String, alignment: HorizontalAlignment) -> some View {
        VStack(alignment: alignment, spacing: 1) {
            Text(verbatim: title).font(ModaTypography.caption.weight(.semibold))
            Text(verbatim: detail).font(.system(size: 10.5).monospacedDigit()).foregroundStyle(ModaTheme.quiet)
        }
        .lineLimit(1).fixedSize().allowsHitTesting(false).accessibilityHidden(true)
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
            .stroke(ModaTheme.textTertiary.opacity(0.55), style: StrokeStyle(lineWidth: 2, lineCap: .round))
            .accessibilityHidden(true)
            Text(nodes.contains { $0.tier == .link } ? tr("虚拟网与其他网卡", "Virtual networks and other interfaces") : tr("虚拟网", "Virtual networks"))
                .font(ModaTypography.sectionTitle).offset(x: 40, y: 11)
            VStack(spacing: 0) { ForEach(nodes) { row($0) } }.padding(.leading, 42).padding(.trailing, 8).offset(y: Self.top)
        }
        .frame(height: height)
        .padding(.top, 4)
    }

    private func row(_ node: MapNode) -> some View {
        Button { selected = node.id } label: {
            HStack(spacing: 8) {
                Image(systemName: node.symbol).font(.system(size: 12, weight: .medium)).foregroundStyle(ModaTheme.quiet).frame(width: 18)
                Text(verbatim: node.title).font(ModaTypography.caption.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                if node.members > 0 {
                    HStack(spacing: 3) {
                        ForEach(0..<min(node.members, 12), id: \.self) { _ in Circle().fill(ModaTheme.accent).frame(width: 5, height: 5) }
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
        let snapshot = monitor.snapshot
        let names = Dictionary((snapshot?.apps ?? []).map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        return Dictionary(grouping: node.connections) { snapshot?.ownerByPID[$0.pid] ?? $0.process }.map { id, list in
            AppTraffic(id: id, name: names[id] ?? Usage.baseName(id), connections: list, traffic: list.reduce(Traffic()) { $0 + network.rate(of: $1) })
        }.sorted { a, b in
            a.traffic.total != b.traffic.total ? a.traffic.total > b.traffic.total : (a.connections.count, b.id) > (b.connections.count, a.id)
        }
    }

    var body: some View {
        let apps = apps, limit = 8, isApp = node.id.hasPrefix("app.") && apps.count == 1
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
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
        let groups = Dictionary(grouping: app.connections) { "\($0.remote.address?.text ?? "*") \($0.remote.port.map(String.init) ?? "*")" }
            .map { (key: $0.key, list: $0.value, traffic: $0.value.reduce(Traffic()) { $0 + network.rate(of: $1) }) }
            .sorted { $0.traffic.total != $1.traffic.total ? $0.traffic.total > $1.traffic.total : $0.key < $1.key }
        return ForEach(groups, id: \.key) { group in
            let first = group.list[0], viaProxy = network.topology.zone(of: first) == .proxy
            HStack(spacing: 6) {
                Text(verbatim: viaProxy ? tr("本机代理", "Local proxy") : first.remote.address?.text ?? "*")
                    .textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                Text(verbatim: first.remote.port.map(String.init) ?? "").foregroundStyle(ModaTheme.textTertiary)
                if group.list.count > 1 { Text(verbatim: "× \(group.list.count)").foregroundStyle(ModaTheme.textTertiary) }
                Spacer(minLength: 6)
                TrafficText(traffic: group.traffic)
            }
            .font(.system(size: 11).monospacedDigit()).foregroundStyle(ModaTheme.quiet).frame(minHeight: 21)
        }
    }
}

struct TrafficText: View {
    let traffic: Traffic

    var body: some View {
        HStack(spacing: 6) {
            part("arrow.down", traffic.down, tr("下载", "Down"))
            part("arrow.up", traffic.up, tr("上传", "Up"))
        }
        .foregroundStyle(traffic.total >= 1 ? ModaTheme.ink : ModaTheme.textTertiary)
    }

    private func part(_ symbol: String, _ value: Double, _ label: String) -> some View {
        HStack(spacing: 2) {
            Image(systemName: symbol).font(.system(size: 8, weight: .semibold))
            Text(verbatim: Format.disk(value, rate: true)).lineLimit(1)
        }
        .fixedSize()
        .accessibilityElement(children: .ignore).accessibilityLabel(label).accessibilityValue(Format.disk(value, rate: true))
    }
}
