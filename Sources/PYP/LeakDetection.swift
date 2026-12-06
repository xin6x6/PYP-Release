import CoreGraphics
import Foundation
import Darwin

enum LeakRegion: String, CaseIterable {
    case mainland = "CN", hongKong = "HK", macao = "MO", taiwan = "TW"
    case unitedStates = "US", singapore = "SG", malaysia = "MY"
    case japan = "JP", korea = "KR", unitedKingdom = "GB"

    var title: String {
        switch self {
        case .mainland: "中国大陆"
        case .hongKong: "香港"
        case .macao: "澳门"
        case .taiwan: "台湾"
        case .unitedStates: "美国"
        case .singapore: "新加坡"
        case .malaysia: "马来西亚"
        case .japan: "日本"
        case .korea: "韩国"
        case .unitedKingdom: "英国"
        }
    }

    // Baseline for personal accounts. The user can override this per region.
    var restrictedProviders: Set<Provider> {
        switch self {
        case .mainland: [.codex, .chatgpt, .claude, .gemini]
        case .hongKong, .macao: [.codex, .chatgpt, .claude]
        default: []
        }
    }

    static func displayName(for code: String) -> String {
        if let region = Self(rawValue: code) { return region.title }
        return Locale(identifier: "zh-Hans").localizedString(forRegionCode: code) ?? code
    }
}

enum LeakPlacement: String, CaseIterable {
    case topLeft, topCenter, topRight, bottomLeft, bottomCenter, bottomRight

    var title: String {
        switch self {
        case .topLeft: "左上"
        case .topCenter: "上方居中"
        case .topRight: "右上"
        case .bottomLeft: "左下"
        case .bottomCenter: "下方居中"
        case .bottomRight: "右下"
        }
    }

    func origin(for size: CGSize, in bounds: CGRect) -> CGPoint {
        let margin: CGFloat = 12
        let x: CGFloat
        switch self {
        case .topLeft, .bottomLeft: x = bounds.minX + margin
        case .topCenter, .bottomCenter: x = bounds.midX - size.width / 2
        case .topRight, .bottomRight: x = bounds.maxX - margin - size.width
        }
        let top = self == .topLeft || self == .topCenter || self == .topRight
        return CGPoint(x: x, y: top ? bounds.maxY - margin - size.height : bounds.minY + margin)
    }
}

enum LeakSource: String, CaseIterable {
    case ip = "IP", dns = "DNS"
}

struct NetworkLocation: Equatable {
    let ip: String
    let countryCode: String?
    var anycast = false

    var region: String { countryCode.map(LeakRegion.displayName) ?? "地区未知" }

    static func isKnownAnycast(_ operatorName: String) -> Bool {
        let name = operatorName.lowercased()
        return ["cloudflare", "google", "quad9", "opendns", "adguard", "cleanbrowsing", "nextdns"]
            .contains(where: name.contains)
    }

    static func countryCode(_ raw: String?) -> String? {
        guard let code = raw?.uppercased(), code != "ZZ", Locale.Region.isoRegions.contains(Locale.Region(code)) else {
            return nil
        }
        return code
    }
}

struct ProbeResult: Equatable {
    enum DNSMethod: Equatable {
        case netCoffee, systemFallback
    }

    let locations: [NetworkLocation]
    let complete: Bool
    var dnsMethod: DNSMethod? = nil
    var usedIPIP = false

    static let unavailable = Self(locations: [], complete: false)

    /// A previously detected match is only cleared by a conclusive subsequent probe.
    func matches(_ region: LeakRegion) -> Bool? {
        if locations.contains(where: { !$0.anycast && $0.countryCode == region.rawValue }) { return true }
        guard complete, !locations.isEmpty,
              locations.allSatisfy({ !$0.anycast && $0.countryCode != nil }) else { return nil }
        return false
    }

    /// A family that returned no public IP does not prevent a DNS sample.
    /// A returned address with an unknown region still needs confirmation.
    func allowsDNSProbe(_ region: LeakRegion) -> Bool {
        !locations.isEmpty && locations.allSatisfy {
            !$0.anycast && $0.countryCode != nil && $0.countryCode != region.rawValue
        }
    }
}

final class LeakDetector {
    typealias Handler = (LeakSource, ProbeResult) -> Void

    private enum Family: CaseIterable {
        case ipv4, ipv6

        var traceURL: URL {
            switch self {
            case .ipv4: URL(string: "https://1.1.1.1/cdn-cgi/trace")!
            case .ipv6: URL(string: "https://[2606:4700:4700::1111]/cdn-cgi/trace")!
            }
        }

        func matches(_ ip: String) -> Bool {
            var address = in6_addr()
            return withUnsafeMutableBytes(of: &address) {
                inet_pton(self == .ipv4 ? AF_INET : AF_INET6, ip, $0.baseAddress) == 1
            }
        }
    }

    private struct GeoIP: Decodable {
        let countryCode: String?
        let isp: String?

        enum CodingKeys: String, CodingKey {
            case countryCode = "country_code"
            case isp
        }
    }

    private struct NetCoffeeDNS: Decodable {
        let token: String
        let servers: [String]

        enum CodingKeys: String, CodingKey {
            case token
            case servers = "dns_servers"
        }
    }

    private struct IPIPResponse: Decodable {
        struct Exit: Decodable {
            let ip: String
            let location: [String]

            var countryCode: String? {
                guard let country = location.first else { return nil }
                switch country {
                case "中国香港", "香港": return "HK"
                case "中国澳门", "澳门": return "MO"
                case "中国台湾", "台湾": return "TW"
                case "中国":
                    switch location.dropFirst().first {
                    case "香港", "香港特别行政区": return "HK"
                    case "澳门", "澳门特别行政区": return "MO"
                    case "台湾", "台湾省": return "TW"
                    default: return "CN"
                    }
                default:
                    let locale = Locale(identifier: "zh-Hans")
                    return Locale.Region.isoRegions.first { locale.localizedString(forRegionCode: $0.identifier) == country }?.identifier
                }
            }
        }

        let ret: String
        let data: Exit
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private struct Challenge: Decodable {
        let testId: String
        let hostnames: [String]
    }

    private struct DNSReport: Decodable {
        struct Resolver: Decodable {
            let ip: String
            let countryCode: String?
            let role: String?
            let anycast: Bool?
        }

        let lookups: Int
        let resolvers: [Resolver]
        let truncated: Bool?
    }

    private let session: URLSession
    private let resolveHost: (String) async -> Bool
    private var task: Task<Void, Never>?

    init(configuration: URLSessionConfiguration = .ephemeral, resolveHost: ((String) async -> Bool)? = nil) {
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 4
        configuration.timeoutIntervalForResource = 6
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
        self.resolveHost = resolveHost ?? DNSLocationProbe.resolves
    }

    func start(ipv4: Bool, ipv6: Bool, region: LeakRegion, onResult: @escaping Handler,
               onFinish: @escaping () -> Void) {
        cancel()
        task = Task { @MainActor [self] in
            defer { if !Task.isCancelled { onFinish() } }
            let ip = await publicIP(ipv4: ipv4, ipv6: ipv6, region: region)
            guard !Task.isCancelled else { return }
            onResult(.ip, ip)
            guard !Task.isCancelled, ip.allowsDNSProbe(region) else { return }
            let dns = await dns()
            if !Task.isCancelled { onResult(.dns, dns) }
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
    }

    private func publicIP(ipv4: Bool, ipv6: Bool, region: LeakRegion) async -> ProbeResult {
        let families = Family.allCases.filter { $0 == .ipv4 ? ipv4 : ipv6 }
        var locations: [NetworkLocation] = []
        for family in families {
            guard !Task.isCancelled else { return .unavailable }
            guard let data = try? await fetchData(family.traceURL, accept: "text/plain"),
                  let trace = String(data: data, encoding: .utf8),
                  let ip = Self.traceField("ip", in: trace), family.matches(ip) else { continue }
            // A confirmed hit from the IP echo also avoids sending that address to the GeoIP endpoint.
            let traceCountry = NetworkLocation.countryCode(Self.traceField("loc", in: trace))
            if traceCountry == region.rawValue {
                locations.append(NetworkLocation(ip: ip, countryCode: region.rawValue))
                break
            }
            guard !Task.isCancelled else { return .unavailable }
            let geo = await locate(ip)
            let country = NetworkLocation.countryCode(geo?.countryCode) ?? traceCountry
            let location = NetworkLocation(ip: ip, countryCode: country)
            locations.append(location)
            if location.countryCode == region.rawValue { break }
        }
        if locations.isEmpty, !families.isEmpty, !Task.isCancelled,
           let fallback = try? await fetch(IPIPResponse.self, url: URL(string: "https://myip.ipip.net/json")!),
           fallback.ret == "ok", let family = families.first(where: { $0.matches(fallback.data.ip) }) {
            let location = NetworkLocation(ip: fallback.data.ip, countryCode: fallback.data.countryCode)
            // IPIP samples one outbound connection. Other address families remain unconfirmed.
            return ProbeResult(locations: [location], complete: families == [family] && location.countryCode != nil,
                               usedIPIP: true)
        }
        return ProbeResult(locations: locations, complete: !families.isEmpty &&
            families.count == locations.count && locations.allSatisfy { $0.countryCode != nil })
    }

    private static func traceField(_ name: String, in trace: String) -> String? {
        let prefix = name + "="
        return trace.split(whereSeparator: \.isNewline).first { $0.hasPrefix(prefix) }
            .map { String($0.dropFirst(prefix.count)) }
    }

    private func locate(_ ip: String) async -> GeoIP? {
        guard Self.isIPAddress(ip) else { return nil }
        return try? await fetch(GeoIP.self, url: URL(string: "https://ip.net.coffee/api/geoip/\(ip)")!)
    }

    private func locateResolvers(_ ips: [String]) async -> [String: GeoIP] {
        if ips.count == 1, let ip = ips.first, let geo = await locate(ip) { return [ip: geo] }
        let batchSize = 10
        return await withTaskGroup(of: [String: GeoIP].self) { group in
            for start in stride(from: 0, to: ips.count, by: batchSize) {
                let batch = ips[start..<min(ips.count, start + batchSize)]
                var url = URLComponents(string: "https://ip.net.coffee/api/geoip-batch")!
                url.queryItems = [URLQueryItem(name: "ips", value: batch.joined(separator: ","))]
                guard let endpoint = url.url else { continue }
                group.addTask { (try? await self.fetch([String: GeoIP].self, url: endpoint)) ?? [:] }
            }
            var locations: [String: GeoIP] = [:]
            for await batch in group { locations.merge(batch) { first, _ in first } }
            return locations
        }
    }

    private func netCoffeeDNS() async -> ProbeResult {
        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let answered = await withTaskGroup(of: Bool.self) { group in
            for round in 1...5 {
                let pixel = URL(string: "https://\(token)-\(round).d.ip.net.coffee/pixel.gif")!
                // With fake-IP routing, resolving the name alone can return a synthetic address
                // without sending the query to Net.Coffee. Make the same HTTPS request as its page.
                group.addTask { (try? await self.fetchData(pixel, accept: "image/gif")) != nil }
            }
            var count = 0
            for await success in group where success { count += 1 }
            return count
        }
        try? await Task.sleep(for: .milliseconds(1500))
        guard !Task.isCancelled else { return .unavailable }
        let resultURL = URL(string: "https://ip.net.coffee/api/dns/result/\(token)")!
        var servers: [String] = []
        for _ in 0..<3 {
            guard !Task.isCancelled else { return .unavailable }
            do {
                let report = try await fetch(NetCoffeeDNS.self, url: resultURL)
                if report.token == token, !report.servers.isEmpty,
                   report.servers.count <= 96, report.servers.allSatisfy(Self.isIPAddress) {
                    servers = Array(Set(report.servers)).sorted()
                    break
                }
            } catch let error as URLError where [.timedOut, .cannotFindHost, .cannotConnectToHost,
                                                 .dnsLookupFailed, .notConnectedToInternet].contains(error.code) {
                // Leave time for the system DNS fallback when the results endpoint is unreachable.
                break
            } catch {
                // The result may not have been published for this token yet.
            }
            try? await Task.sleep(for: .milliseconds(700))
        }
        guard !Task.isCancelled else { return .unavailable }
        let metadata = await locateResolvers(servers)
        let locations = servers.map { ip in
            let geo = metadata[ip]
            let isp = geo?.isp?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return NetworkLocation(ip: ip,
                countryCode: isp.isEmpty ? nil : NetworkLocation.countryCode(geo?.countryCode),
                anycast: NetworkLocation.isKnownAnycast(isp))
        }
        // The authoritative report lists resolvers, not one acknowledgement per HTTPS probe.
        return ProbeResult(locations: locations, complete: answered > 0 && !locations.isEmpty &&
            locations.allSatisfy { $0.countryCode != nil }, dnsMethod: .netCoffee)
    }

    private func dns() async -> ProbeResult {
        let netCoffee = await netCoffeeDNS()
        guard !Task.isCancelled else { return .unavailable }
        // A different diagnostic domain can take a different rule in a split tunnel.
        // Keep partial Net.Coffee evidence on its own and use system DNS only when it saw no resolver.
        if !netCoffee.locations.isEmpty { return netCoffee }
        let fallback = await existingDNS()
        return ProbeResult(locations: fallback.locations, complete: fallback.complete, dnsMethod: .systemFallback)
    }

    private func existingDNS() async -> ProbeResult {
        async let first = DNSLocationProbe.lookup()
        async let second = DNSLocationProbe.lookup()
        async let third = DNSLocationProbe.lookup()
        let reports = await [first, second, third].compactMap { $0 }
        let unique = reports.reduce(into: [NetworkLocation]()) { locations, report in
            if !locations.contains(report) { locations.append(report) }
        }
        if reports.count == 3 { return ProbeResult(locations: unique, complete: true) }
        if Task.isCancelled { return .unavailable }
        let fallback = await recursiveDNS()
        let combined = (unique + fallback.locations).reduce(into: [NetworkLocation]()) { locations, report in
            if !locations.contains(report) { locations.append(report) }
        }
        return ProbeResult(locations: combined, complete: fallback.complete)
    }

    private func recursiveDNS() async -> ProbeResult {
        guard let challenge = try? await fetch(Challenge.self, url: URL(string: "https://dnsleak.dev/api/new")!),
              challenge.testId.wholeMatch(of: #/[A-Za-z0-9]{6,40}/#) != nil,
              (1...24).contains(challenge.hostnames.count),
              challenge.hostnames.allSatisfy({ $0.hasPrefix(challenge.testId + "-")
                  && $0.wholeMatch(of: #/[A-Za-z0-9-]+\.t\.dnsleak\.dev/#) != nil }) else { return .unavailable }

        await withTaskGroup(of: Void.self) { group in
            for host in challenge.hostnames {
                group.addTask { _ = await self.resolveHost(host) }
            }
        }
        let url = URL(string: "https://dnsleak.dev/api/result/\(challenge.testId)")!
        var report: DNSReport?
        for _ in 0..<3 {
            guard !Task.isCancelled else { return .unavailable }
            report = (try? await fetch(DNSReport.self, url: url)) ?? report
            if let report, report.lookups >= challenge.hostnames.count { break }
            try? await Task.sleep(for: .milliseconds(600))
        }
        guard let report else { return .unavailable }
        let locations = report.resolvers.compactMap { resolver -> NetworkLocation? in
            guard resolver.role == "resolver", Self.isIPAddress(resolver.ip) else { return nil }
            return NetworkLocation(ip: resolver.ip, countryCode: NetworkLocation.countryCode(resolver.countryCode),
                                   anycast: resolver.anycast == true)
        }
        return ProbeResult(locations: locations,
                           complete: report.lookups >= challenge.hostnames.count && report.truncated != true)
    }

    private func fetch<Value: Decodable>(_ type: Value.Type, url: URL) async throws -> Value {
        let data = try await fetchData(url, accept: "application/json")
        return try JSONDecoder().decode(type, from: data)
    }

    private func fetchData(_ url: URL, accept: String) async throws -> Data {
        try Task.checkCancellation()
        var request = URLRequest(url: url)
        request.setValue(accept, forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              http.url?.scheme == "https", http.url?.host == url.host, data.count <= 512 * 1024 else {
            throw URLError(.badServerResponse)
        }
        return data
    }

    private static func isIPAddress(_ string: String) -> Bool {
        var ipv4 = in_addr()
        var ipv6 = in6_addr()
        return inet_pton(AF_INET, string, &ipv4) == 1 || inet_pton(AF_INET6, string, &ipv6) == 1
    }
}
