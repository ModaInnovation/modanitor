import ModaAppCore
import ModaDesign
import SwiftUI

/// 点表头依次为倒序、正序、恢复默认。
struct ColumnSort<Column: Equatable>: Equatable {
    let column: Column
    var ascending = false

    static func next(_ current: Self?, clicking column: Column) -> Self? {
        guard let current, current.column == column else { return Self(column: column) }
        return current.ascending ? nil : Self(column: column, ascending: true)
    }
}

private func sortHeader<Column: Equatable>(_ title: String, _ column: Column, _ sort: Binding<ColumnSort<Column>?>,
                                           width: CGFloat?, alignment: Alignment = .trailing) -> some View {
    SortHeader(title: title, ascending: sort.wrappedValue?.column == column ? sort.wrappedValue?.ascending : nil, width: width, alignment: alignment) {
        sort.wrappedValue = .next(sort.wrappedValue, clicking: column)
    }
    .frame(width: width)
}

// MARK: - 流量

struct TrafficView: View {
    @ObservedObject var monitor: Monitor
    @ObservedObject var clock: HistoryClock
    @ObservedObject var network: NetworkMonitor
    @Binding var query: String
    let showConnections: (String) -> Void
    @ViewState private var range = HistoryRange.live
    @ViewState private var history: DiskReport?
    @ViewState private var sort: ColumnSort<DiskColumn>?
    @ViewState private var expanded: String?
    @ViewState private var showAll = false

    private var live: Bool { range == .live }

    var body: some View {
        HStack {
            ModaSegmentedPicker(tr("时间范围", "Range"), selection: $range, options: HistoryRange.allCases) { $0.title }
                .controlSize(.small)
            SearchField(text: $query)
        }
        .onChange(of: range) { _, _ in history = nil }
        .task(id: range.reloadToken(savedMinute: clock.savedMinute)) {
            guard !live else { return }
            let end = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970 / 60) * 60)
            let next = await monitor.diskReport(since: end - range.seconds, until: end, step: range.step, table: .net)
            if !Task.isCancelled { history = next }
        }
        if live {
            let traffic = monitor.traffic
            content(DiskReport(total: traffic.today, buckets: traffic.recent, end: traffic.recent.last?.date ?? Date()), measured: traffic.measured)
        } else if let history {
            content(history, measured: nil)
        } else {
            ProgressView().controlSize(.small).frame(maxWidth: .infinity)
        }
        Text(tr("整机取自网卡计数。经代理的流量同时记在应用和代理程序名下，各应用相加会超过整机。本机程序之间的通信不计入。应用流量每分钟、站点流量每小时存入本机，保留 30 天，可在「历史」中清空。",
                "This Mac’s total comes from the network interfaces. Proxied traffic counts for both the app and the proxy, so apps can add up to more. Traffic between programs on this Mac is excluded. App totals are saved every minute and site totals every hour, on this Mac only, for 30 days. Clear them in History."))
            .font(ModaTypography.caption).foregroundStyle(ModaTheme.quiet).fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private func content(_ report: DiskReport, measured: Set<ProcessIdentity>?) -> some View {
        if report.total.seconds > 0 {
            let apps = Self.ranked(report, measured: measured, names: monitor.appNames, query: query, sort: sort)
            let peak = apps.map { $0.amounts.total.read + $0.amounts.total.written }.max() ?? 0
            let proxies = Set(network.topology.proxyPIDs.compactMap { network.owners[$0] })
            DiskChart(report: report, range: range, app: apps.first { $0.id == expanded } ?? Self.machine, process: nil, network: true)
            ModaSettingsCard {
                if apps.isEmpty, !query.isEmpty {
                    NoMatches(query: $query)
                } else if apps.isEmpty {
                    Text(tr("这段时间没有网络流量。", "No network traffic in this range.")).padding(.vertical, 12)
                } else {
                    HStack(spacing: 5) {
                        Text(tr("应用", "App")).frame(maxWidth: .infinity, alignment: .leading)
                        ForEach(DiskColumn.allCases, id: \.self) { sortHeader(title($0), $0, $sort, width: 71) }
                    }
                    .font(ModaTypography.caption).foregroundStyle(ModaTheme.quiet)
                    LazyVStack(spacing: 0) {
                        ForEach(apps.enumerated().filter { showAll || !query.isEmpty || $0.offset < 15 || $0.element.id == expanded }, id: \.element.id) { _, app in
                            ModaSettingsDivider()
                            row(app, isProxy: proxies.contains(app.id), peak: peak)
                        }
                    }
                    if apps.count > 15, query.isEmpty {
                        ModaSettingsDivider()
                        ShowAllButton(showAll: $showAll, limit: 15, total: apps.count)
                    }
                }
            }
        } else {
            ModaSettingsCard {
                ModaEmptyState(symbol: Page.network.symbol, title: tr("暂无流量数据", "No traffic data yet"),
                               message: live ? tr("等待连续两次读数，约需 10 秒。", "Waiting for two consecutive readings, about 10 seconds.")
                                   : tr("每分钟汇总一次，这段时间还没有记录。", "No minutes recorded in this range yet."))
                    .frame(maxWidth: .infinity)
            }
        }
    }

    static var machine: DiskApp {
        DiskApp(id: TrafficMeter.machine.app, name: tr("整机", "This Mac"), amounts: DiskAmounts(),
                processes: [DiskRow(id: TrafficMeter.machine, amounts: DiskAmounts())], matches: [])
    }

    static func ranked(_ report: DiskReport, measured: Set<ProcessIdentity>?, names: [String: String], query: String, sort: ColumnSort<DiskColumn>?) -> [DiskApp] {
        let apps = DiskApp.ranked(report, measured: measured, names: names, query: query, column: sort?.column ?? .read, ascending: sort?.ascending ?? false)
            .filter { $0.id != TrafficMeter.machine.app }
        guard sort == nil else { return apps }
        func total(_ app: DiskApp) -> Double { app.amounts.total.read + app.amounts.total.written }
        return apps.sorted { (total($0), $1.id) > (total($1), $0.id) }
    }

    private func title(_ column: DiskColumn) -> String {
        switch column {
        case .readRate: live ? tr("下载", "Down/s") : tr("平均下载", "Avg down/s")
        case .writeRate: live ? tr("上传", "Up/s") : tr("平均上传", "Avg up/s")
        case .read: live ? tr("今日下载", "Down today") : tr("累计下载", "Down")
        case .written: live ? tr("今日上传", "Up today") : tr("累计上传", "Up")
        }
    }

    @ViewBuilder private func row(_ app: DiskApp, isProxy: Bool, peak: Double) -> some View {
        let open = expanded == app.id
        Button { expanded = open ? nil : app.id } label: {
            HStack(spacing: 5) {
                DisclosureChevron(expanded: open)
                AppIcon(id: app.id)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(verbatim: app.name).font(ModaTypography.body.weight(.medium)).lineLimit(1).truncationMode(.middle)
                        if isProxy {
                            Text(tr("代理转发", "Proxy")).font(ModaTypography.caption).foregroundStyle(NetworkTint.proxied).fixedSize()
                                .help(tr("其他应用经它转发的流量也算在这里。", "Includes traffic it forwards for other apps."))
                        }
                    }
                    ShareBar(bytes: app.amounts.total, peak: peak)
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(.trailing, 8)
                numbers(app.amounts)
            }
            .frame(minHeight: 42).contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(app.name)
        .accessibilityHint(open ? tr("收起进程", "Hide processes") : tr("展开进程并查看曲线", "Show processes and chart"))
        ForEach(open ? (app.processes.count > 1 ? app.processes : []) : app.matches) { process in
            HStack(spacing: 5) {
                Text(verbatim: process.id.name).lineLimit(1).truncationMode(.middle).padding(.leading, 40)
                Spacer(minLength: 0)
                numbers(process.amounts)
            }
            .font(ModaTypography.caption).foregroundStyle(ModaTheme.quiet).frame(minHeight: 28)
        }
        if open { AppSites(monitor: monitor, clock: clock, app: app.id, range: range) }
        if open, live {
            Button(tr("查看连接", "Show connections")) { showConnections(app.name) }
                .buttonStyle(ActionStyle(size: .small)).padding(.leading, 40).padding(.vertical, 5)
        }
    }

    private func numbers(_ amounts: DiskAmounts) -> some View {
        ForEach(DiskColumn.allCases, id: \.self) { key in
            let rate = key == .readRate || key == .writeRate
            AmountText(value: key.value(amounts), rate: rate, tint: rate ? (key == .readRate ? NetworkTint.down : NetworkTint.up) : ModaTheme.ink, width: 71)
        }
    }
}

/// 数字比单位醒目，为零时淡出。
struct AmountText: View {
    let value: Double?
    let rate: Bool
    let tint: Color
    let width: CGFloat

    var body: some View {
        let parts = value.map { Format.disk($0, rate: rate).split(separator: " ", maxSplits: 1).map(String.init) } ?? ["—"]
        let active = (value ?? 0) >= 1
        HStack(alignment: .firstTextBaseline, spacing: 3) {
            Text(verbatim: parts[0]).font(ModaTypography.caption.monospacedDigit()).fontWeight(active ? .medium : .regular)
                .foregroundStyle(active ? tint : ModaTheme.textTertiary)
            if parts.count > 1 { Text(verbatim: parts[1]).font(.system(size: 10)).foregroundStyle(ModaTheme.textTertiary) }
        }
        .lineLimit(1).minimumScaleFactor(0.85).frame(width: width, alignment: .trailing)
    }
}

/// 在所有应用里的占比，下载和上传分色。
private struct ShareBar: View {
    let bytes: DiskBytes
    let peak: Double

    var body: some View {
        GeometryReader { proxy in
            let scale = proxy.size.width / max(peak, 1)
            HStack(spacing: 1) {
                Capsule().fill(NetworkTint.down).frame(width: bytes.read * scale)
                Capsule().fill(NetworkTint.up).frame(width: bytes.written * scale)
            }
        }
        .frame(height: 3).accessibilityHidden(true)
    }
}

/// 展开应用后列出它访问的站点。
struct AppSites: View {
    @ObservedObject var monitor: Monitor
    @ObservedObject var clock: HistoryClock
    let app: String
    let range: HistoryRange
    @ViewState private var sites: [SiteUsage] = []
    @ViewState private var showAll = false

    var body: some View {
        VStack(spacing: 0) {
            ForEach(sites.prefix(showAll ? 200 : 8)) { item in
                HStack(spacing: 5) {
                    SiteFlags(codes: item.codes, isPrivate: IPAddress(item.site).map { $0.isPrivate || $0.isLinkLocal || $0.isMulticast } ?? false)
                    Text(verbatim: item.site.isEmpty ? tr("未识别的站点", "Unidentified sites") : item.site).lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(IPAddress(item.site) == nil && !item.site.isEmpty ? ModaTheme.ink : ModaTheme.quiet)
                    Circle().fill(item.proxied ? NetworkTint.proxied : NetworkTint.direct).frame(width: 5, height: 5)
                        .help(item.proxied ? tr("经代理", "Via proxy") : tr("直连", "Direct"))
                    Spacer(minLength: 0)
                    AmountText(value: item.bytes.read, rate: false, tint: ModaTheme.ink, width: 71)
                    AmountText(value: item.bytes.written, rate: false, tint: ModaTheme.ink, width: 71)
                }
                .font(ModaTypography.caption).padding(.leading, 40).frame(minHeight: 26)
            }
            if sites.count > 8 { ShowAllButton(showAll: $showAll, limit: 8, total: min(sites.count, 200)) }
        }
        .task(id: "\(app) \(range.rawValue) \(clock.savedMinute)") {
            let now = Date(), since = range == .live ? Calendar.current.startOfDay(for: now) : now - range.seconds
            let next = await monitor.siteUsage(app: app, since: since, until: now + 60)
            if !Task.isCancelled { sites = next }
        }
    }
}

// MARK: - 连接

/// 连接明细里的一行。
struct ConnectionRow: Identifiable {
    enum Column: Equatable { case app, address, port, route, down, up }

    let connection: NetworkConnection
    let app: String
    let name: String
    let zone: NetworkZone
    let viaProxyApp: Bool
    let site: ProxySite?
    let codes: [String]
    let rate: Traffic

    var id: NetworkConnection.Key { connection.key }
    /// 经代理的显示真实目标，不显示本机代理的地址。
    var address: String { site?.host ?? connection.remote.address?.text ?? "*" }
    var port: Int? { site?.port ?? connection.remote.port }

    var tint: Color {
        switch zone {
        case .proxy: site?.isDirect == true ? NetworkTint.direct : NetworkTint.proxied
        case .internet: viaProxyApp ? NetworkTint.proxied : NetworkTint.direct
        case .virtual, .tunnel: NetworkTint.virtual
        case .local, .peer, .lan, .upstream: ModaTheme.quiet
        }
    }

    var route: String {
        switch zone {
        case .local: tr("本机", "This Mac")
        case .proxy: site?.isDirect == true ? tr("规则直连", "By rule") : tr("经代理", "Via proxy")
        case .virtual: tr("虚拟机", "VM")
        case .tunnel: "VPN"
        case .peer: tr("设备直连", "Peer")
        case .lan: tr("局域网", "LAN")
        case .upstream: tr("上级内网", "Upstream")
        case .internet: viaProxyApp ? tr("代理出口", "Proxy exit") : tr("直连", "Direct")
        }
    }

    /// 只列有对端的连接。监听端口在拓扑的「这台 Mac」里看。
    static func all(in topology: NetworkTopology, owners: [pid_t: String], names: [String: String],
                    codes: (NetworkConnection) -> [String] = { _ in [] }, rate: (NetworkConnection) -> Traffic) -> [Self] {
        let proxies = topology.proxyPIDs
        var seen = Set<NetworkConnection.Key>()
        return topology.connections.compactMap { item in
            guard let zone = topology.zone(of: item), seen.insert(item.key).inserted else { return nil }
            let app = owners[item.pid] ?? item.process
            return Self(connection: item, app: app, name: names[app] ?? Usage.baseName(app), zone: zone, viaProxyApp: proxies.contains(item.pid),
                        site: zone == .proxy ? topology.site(of: item) : nil, codes: codes(item), rate: rate(item))
        }
    }

    func matches(_ query: String) -> Bool {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return true }
        if ([name, Usage.baseName(app), connection.process, address, "\(address):\(port.map(String.init) ?? "*")", route] + codes + codes.map(CountryDatabase.name))
            .contains(where: { $0.localizedStandardContains(query) }) { return true }
        return [port, connection.remote.port, connection.local.port, Int(connection.pid)].contains(Int(query) ?? -1)
    }

    /// 默认速率高的在前，都空闲时按累计流量。鼠标停在表上时保持原有顺序，避免刷新后点错行。
    static func sorted(_ rows: [Self], by sort: ColumnSort<Column>?, pinned: [NetworkConnection.Key] = []) -> [Self] {
        let order = Dictionary(uniqueKeysWithValues: pinned.enumerated().map { ($1, $0) })
        func stable(_ a: Self, _ b: Self) -> Bool {
            if a.rate.total != b.rate.total { return a.rate.total > b.rate.total }
            let left = a.connection.received + a.connection.sent, right = b.connection.received + b.connection.sent
            if left != right { return left > right }
            return (a.name, a.address, a.connection.local.port ?? 0) < (b.name, b.address, b.connection.local.port ?? 0)
        }
        return rows.sorted { a, b in
            let left = order[a.id] ?? .max, right = order[b.id] ?? .max
            if left != right { return left < right }
            guard let sort else { return stable(a, b) }
            let result: ComparisonResult = switch sort.column {
            case .app: a.name.localizedStandardCompare(b.name)
            case .address: a.address.localizedStandardCompare(b.address)
            case .route: a.route.localizedStandardCompare(b.route)
            case .port: compare(a.port ?? 0, b.port ?? 0)
            case .down: compare(a.rate.down, b.rate.down)
            case .up: compare(a.rate.up, b.rate.up)
            }
            if result == .orderedSame { return stable(a, b) }
            return result == (sort.ascending ? .orderedAscending : .orderedDescending)
        }
    }

    private static func compare<Value: Comparable>(_ a: Value, _ b: Value) -> ComparisonResult {
        a == b ? .orderedSame : (a < b ? .orderedAscending : .orderedDescending)
    }
}

struct ConnectionsView: View {
    @ObservedObject var monitor: Monitor
    @ObservedObject var network: NetworkMonitor
    @Binding var query: String
    /// 默认略去本机程序之间的连接，它们往往最多，会把联网的挤下去。
    @ViewState private var route = Self.outside
    @ViewState private var sort: ColumnSort<ConnectionRow.Column>?
    @ViewState private var expanded: NetworkConnection.Key?
    @ViewState private var pinned: [NetworkConnection.Key] = []
    @ViewState private var showAll = false

    private static let limit = 50, outside = "", everything = "*"

    var body: some View {
        let all = ConnectionRow.all(in: network.topology, owners: network.owners, names: monitor.appNames, codes: network.codes, rate: network.rate)
        let routes = Set(all.map(\.route)).sorted()
        let rows = ConnectionRow.sorted(all.filter(shown).filter { $0.matches(query) }, by: sort, pinned: pinned)
        HStack {
            ModaMenuPicker(tr("去向", "Route"), selection: $route, options: [Self.outside, Self.everything] + routes) {
                $0 == Self.outside ? tr("联网连接", "Network only") : $0 == Self.everything ? tr("全部连接", "All connections") : $0
            }
            SearchField(text: $query, prompt: tr("搜索应用、站点、国家或端口", "Search apps, sites, countries or ports"))
        }
        if !network.locatesSites, !network.unlocated.isEmpty { LocateSitesPrompt(network: network) }
        if network.connectionsUnavailable {
            ModaInlineBanner(tone: .warning, message: tr("暂时读不到连接，30 秒后自动重试。", "Connections are unavailable. Retrying in 30 seconds."))
        }
        ModaSettingsCard {
            if rows.isEmpty, !query.isEmpty {
                NoMatches(query: $query)
            } else if rows.isEmpty {
                Text(tr("现在没有连接。", "No connections right now.")).padding(.vertical, 12)
            } else {
                HStack(spacing: 8) {
                    sortHeader(tr("应用", "App"), .app, $sort, width: nil, alignment: .leading)
                    sortHeader(tr("目标", "Destination"), .address, $sort, width: 146, alignment: .leading)
                    sortHeader(tr("端口", "Port"), .port, $sort, width: 42)
                    sortHeader(tr("去向", "Route"), .route, $sort, width: 56, alignment: .leading)
                    sortHeader(tr("下载", "Down/s"), .down, $sort, width: 58)
                    sortHeader(tr("上传", "Up/s"), .up, $sort, width: 58)
                }
                .font(ModaTypography.caption)
                LazyVStack(spacing: 0) {
                    ForEach(rows.prefix(showAll ? .max : Self.limit)) { row in
                        ModaSettingsDivider()
                        self.row(row)
                    }
                }
                .onHover { pinned = $0 ? rows.map(\.id) : [] }
                if rows.count > Self.limit {
                    ModaSettingsDivider()
                    ShowAllButton(showAll: $showAll, limit: Self.limit, total: rows.count)
                }
            }
        }
        // 主动换排序或筛选时，不再沿用悬停时固定的顺序。
        .onChange(of: sort) { _, _ in pinned = [] }
        Text(tr("共 \(rows.count) 条连接，每 5 秒刷新，只显示、不保存。点一行查看协议、状态和累计流量。",
                "\(rows.count) connections. Refreshes every 5 seconds and is never saved. Click a row for protocol, state and totals."))
            .font(ModaTypography.caption).foregroundStyle(ModaTheme.quiet).fixedSize(horizontal: false, vertical: true)
    }

    private func shown(_ row: ConnectionRow) -> Bool {
        switch route {
        // 代理转发出去的那一段与应用自己的连接重复，知道真实目标后默认不列。
        case Self.outside: row.zone != .local && !(row.viaProxyApp && !network.topology.sites.isEmpty)
        case Self.everything: true
        default: row.route == route
        }
    }

    @ViewBuilder private func row(_ row: ConnectionRow) -> some View {
        let open = expanded == row.id, item = row.connection
        Button { expanded = open ? nil : row.id } label: {
            HStack(spacing: 8) {
                HStack(spacing: 5) {
                    DisclosureChevron(expanded: open)
                    AppIcon(id: row.app)
                    Text(verbatim: row.name).fontWeight(.medium).lineLimit(1).truncationMode(.tail)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 5) {
                    SiteFlags(codes: row.codes, isPrivate: ![.proxy, .internet].contains(row.zone))
                    Text(verbatim: row.address).foregroundStyle(row.site == nil ? ModaTheme.quiet : ModaTheme.ink).lineLimit(1).truncationMode(.middle)
                }
                .frame(width: 146, alignment: .leading)
                Text(verbatim: row.port.map(String.init) ?? "—").foregroundStyle(ModaTheme.textTertiary).frame(width: 42, alignment: .trailing)
                Text(verbatim: row.route).foregroundStyle(row.tint).lineLimit(1).minimumScaleFactor(0.85).frame(width: 56, alignment: .leading)
                AmountText(value: row.rate.down, rate: true, tint: NetworkTint.down, width: 58)
                AmountText(value: row.rate.up, rate: true, tint: NetworkTint.up, width: 58)
            }
            .font(ModaTypography.caption.monospacedDigit()).frame(minHeight: 32).contentShape(Rectangle())
        }
        .buttonStyle(.plain).help("\(row.name)  \(row.address)")
        if open {
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 5) {
                GridRow {
                    fact(tr("进程", "Process"), "\(item.process) · PID \(item.pid)")
                    fact(tr("协议", "Protocol"), [item.transport.uppercased(), Self.state(item.state)].filter { !$0.isEmpty }.joined(separator: " · "))
                }
                GridRow {
                    fact(tr("目标", "Destination"), row.address)
                    if let site = row.site { fact(tr("代理线路", "Proxy line"), site.isDirect ? tr("规则直连", "Direct by rule") : site.line) }
                }
                GridRow {
                    fact(tr("本机地址", "Local address"), "\(item.local.address?.text ?? "*")  \(item.local.port.map(String.init) ?? "*")")
                    fact(tr("网卡", "Interface"), item.link.isEmpty ? "—" : item.link)
                }
                GridRow {
                    fact(tr("累计下载", "Downloaded"), Format.disk(Double(item.received)))
                    fact(tr("累计上传", "Uploaded"), Format.disk(Double(item.sent)))
                }
            }
            .font(ModaTypography.caption.monospacedDigit()).padding(.leading, 40).padding(.top, 2).padding(.bottom, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder private func fact(_ title: String, _ value: String) -> some View {
        Text(title).foregroundStyle(ModaTheme.quiet)
        Text(verbatim: value).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
    }

    static func state(_ text: String) -> String {
        switch text {
        case "Established": tr("已连接", "Established")
        case "SynSent", "SynReceived": tr("正在连接", "Connecting")
        case "CloseWait", "FinWait1", "FinWait2", "Closing", "LastAck", "TimeWait": tr("正在关闭", "Closing")
        default: text
        }
    }
}
