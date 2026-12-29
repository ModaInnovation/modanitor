import Foundation

/// 经代理的域名由代理那一端解析，本机不知道最终地址。这里经同一个系统代理向 Cloudflare DNS 加密查询，
/// 得到出口附近看到的结果。会把域名发给 Cloudflare，所以默认关闭，由用户开启。
@MainActor
final class SiteLocator {
    typealias Lookup = @Sendable (String) async -> [IPAddress]?

    /// 域名到国家或地区。同一域名先后解析到不同地方时累加。
    private(set) var countries: [String: [String]] = [:]
    private var expires: [String: Date] = [:]
    private var running = false
    /// 整批都失败，多半是代理或网络连不上查询服务。
    private(set) var failing = false
    private var retryAt = Date.distantPast
    private let lookup: Lookup

    init(lookup: @escaping Lookup = SiteLocator.query) { self.lookup = lookup }

    /// 返回是否有新结果。每次最多查 24 个，其余留到下一轮，不集中占用网络。
    func locate(_ hosts: Set<String>, now: Date = Date()) async -> Bool {
        guard !running, now >= retryAt else { return false }
        running = true
        defer { running = false }
        let due = hosts.filter { expires[$0].map { $0 < now } ?? true }.sorted().prefix(24)
        guard !due.isEmpty else { return false }
        if expires.count > 4000 { expires = [:]; countries = [:] }
        let lookup = lookup
        var changed = false, failures = 0
        await withTaskGroup(of: (String, [String]?).self) { group in
            for host in due {
                group.addTask { (host, await lookup(host).map { Self.codes($0) }) }
            }
            for await (host, codes) in group {
                // 查到的半小时后再查，个别失败的五分钟后重试。
                if codes == nil { failures += 1 }
                expires[host] = now + (codes == nil ? 300 : 1800)
                let added = (codes ?? []).filter { countries[host]?.contains($0) != true }
                if !added.isEmpty {
                    countries[host, default: []] += added
                    changed = true
                }
            }
        }
        // 全部失败时一分钟后整批重来，期间不再逐批空等。
        let failed = failures == due.count
        if failed {
            due.forEach { expires[$0] = nil }
            retryAt = now + 60
        }
        defer { failing = failed }
        return changed || failed != failing
    }

    nonisolated static func codes(_ addresses: [IPAddress]) -> [String] {
        addresses.compactMap { CountryDatabase.shared?.code(of: $0) }.reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
    }

    /// 能确定最终地址就只给一个，否则给域名可能落在的全部国家或地区。
    nonisolated static func codes(of item: NetworkConnection, site: ProxySite?, located: [String: [String]]) -> [String] {
        guard let site else { return codes([item.remote.address].compactMap { $0 }) }
        if let address = site.address ?? IPAddress(site.host) { return codes([address]) }
        return located[site.host] ?? []
    }

    private nonisolated static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 5
        configuration.httpMaximumConnectionsPerHost = 4
        configuration.httpShouldSetCookies = false
        return URLSession(configuration: configuration)
    }()

    nonisolated static func query(_ host: String) async -> [IPAddress]? {
        var parts = URLComponents(string: "https://cloudflare-dns.com/dns-query")!
        parts.queryItems = [URLQueryItem(name: "name", value: host), URLQueryItem(name: "type", value: "A")]
        var request = URLRequest(url: parts.url!)
        request.setValue("application/dns-json", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await session.data(for: request), (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return parse(data)
    }

    nonisolated static func parse(_ data: Data) -> [IPAddress]? {
        struct Reply: Decodable {
            struct Answer: Decodable { let type: Int; let data: String }
            let Answer: [Answer]?
        }
        return (try? JSONDecoder().decode(Reply.self, from: data)).map { ($0.Answer ?? []).filter { $0.type == 1 }.compactMap { IPAddress($0.data) } }
    }
}

/// 历史里的一条站点流量。复用进程名那一列：出口、站点、国家或地区。
struct SiteRecord: Hashable {
    let proxied: Bool
    /// 空字符串表示没认出来。
    let site: String
    let codes: [String]

    var text: String { "\(proxied ? "p" : "d")\t\(site)\t\(codes.sorted().joined(separator: ","))" }

    init(proxied: Bool, site: String, codes: [String]) {
        self.proxied = proxied
        self.site = site
        self.codes = codes
    }

    init?(_ text: String) {
        let parts = text.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3 else { return nil }
        self.init(proxied: parts[0] == "p", site: parts[1], codes: parts[2].split(separator: ",").map(String.init))
    }
}

struct SiteUsage: Identifiable, Equatable {
    let proxied: Bool
    let site: String
    var codes: [String] = []
    var bytes = DiskBytes()

    var id: String { "\(proxied) \(site)" }
    var total: Double { bytes.read + bytes.written }

    /// 国家或地区变化过的同一站点合成一行。
    static func ranked(_ rows: [DiskProcess: DiskBytes], app: String) -> [Self] {
        var found: [String: Self] = [:]
        for (key, bytes) in rows where key.app == app {
            guard let record = SiteRecord(key.name) else { continue }
            var item = Self(proxied: record.proxied, site: record.site)
            item = found[item.id] ?? item
            item.bytes = item.bytes + bytes
            item.codes += record.codes.filter { !item.codes.contains($0) }
            found[item.id] = item
        }
        return found.values.sorted { ($0.total, $1.id) > ($1.total, $0.id) }
    }
}
