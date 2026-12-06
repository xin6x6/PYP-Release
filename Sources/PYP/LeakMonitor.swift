import Combine
import Foundation

final class LeakMonitor: ObservableObject {
    @Published private(set) var enabled: Bool
    @Published private(set) var region: LeakRegion?
    @Published private(set) var placement: LeakPlacement
    @Published private(set) var results: [LeakSource: ProbeResult] = [:]
    @Published private(set) var matches: Set<LeakSource> = []
    @Published private(set) var isChecking = false
    @Published private(set) var didTimeOut = false
    @Published private(set) var lastChecked: Date?
    @Published private(set) var networkAvailable = false
    @Published private var rules: [String: [String]]

    var onChange: (() -> Void)?
    private let defaults: UserDefaults
    private let detector: LeakDetector
    private var ipv4 = false
    private var ipv6 = false
    private var interfaces: [String] = []
    private var nextCheck = Double.infinity
    private var checkDeadline: Double?
    private var dnsMatchMethod: ProbeResult.DNSMethod?

    init(defaults: UserDefaults = .standard, detector: LeakDetector = LeakDetector()) {
        self.defaults = defaults
        self.detector = detector
        enabled = (defaults.object(forKey: "leakDetection") as? Bool) ?? true
        region = defaults.string(forKey: "leakRegion").flatMap(LeakRegion.init(rawValue:))
        placement = defaults.string(forKey: "leakPlacement").flatMap(LeakPlacement.init(rawValue:)) ?? .topRight
        rules = defaults.dictionary(forKey: "leakRules") as? [String: [String]] ?? [:]
    }

    var restrictedProviders: Set<Provider> {
        guard let region else { return [] }
        return rules[region.rawValue].map { Set($0.compactMap(Provider.init(rawValue:))) } ?? region.restrictedProviders
    }

    var dnsSkipReason: String? {
        guard enabled, networkAvailable, let region, let ip = results[.ip],
              !ip.allowsDNSProbe(region) else { return nil }
        return ip.matches(region) == true ? "IP 命中，已跳过" : "IP 地区待确认，已跳过"
    }

    func setEnabled(_ value: Bool) {
        guard enabled != value else { return }
        enabled = value
        defaults.set(value, forKey: "leakDetection")
        if value {
            check()
        } else {
            cancelCheck()
            didTimeOut = false
            results = [:]
            matches = []
            dnsMatchMethod = nil
            lastChecked = nil
        }
        onChange?()
    }

    func selectRegion(_ value: LeakRegion?) {
        guard region != value else { return }
        cancelCheck()
        didTimeOut = false
        lastChecked = nil
        region = value
        defaults.set(value?.rawValue, forKey: "leakRegion")
        matches = []
        dnsMatchMethod = nil
        for (source, result) in results where value.flatMap(result.matches) == true {
            matches.insert(source)
            if source == .dns { dnsMatchMethod = result.dnsMethod }
        }
        results = [:]
        onChange?()
        check()
    }

    func setPlacement(_ value: LeakPlacement) {
        guard placement != value else { return }
        placement = value
        defaults.set(value.rawValue, forKey: "leakPlacement")
        onChange?()
    }

    func setRestricted(_ provider: Provider, restricted: Bool) {
        guard let region else { return }
        var providers = restrictedProviders
        if restricted { providers.insert(provider) } else { providers.remove(provider) }
        rules[region.rawValue] = providers.map(\.rawValue).sorted()
        defaults.set(rules, forKey: "leakRules")
        onChange?()
    }

    func networkChanged(ipv4: Bool, ipv6: Bool, interfaces: [String]) {
        guard self.ipv4 != ipv4 || self.ipv6 != ipv6 || self.interfaces != interfaces else { return }
        cancelCheck()
        networkAvailable = ipv4 || ipv6
        self.ipv4 = ipv4
        self.ipv6 = ipv6
        self.interfaces = interfaces
        results = [:]
        didTimeOut = false
        if networkAvailable { check() }
        onChange?()
    }

    func poll(at time: Double) {
        if let checkDeadline, time >= checkDeadline {
            detector.cancel()
            finishCheck(timedOut: true)
            return
        }
        if enabled && networkAvailable && region != nil && !isChecking && time >= nextCheck {
            check()
        }
    }

    func check() {
        guard enabled, networkAvailable, !isChecking, let region else { return }
        results = [:]
        didTimeOut = false
        isChecking = true
        let now = ProcessInfo.processInfo.systemUptime
        checkDeadline = now + 30
        nextCheck = now + 300
        detector.start(ipv4: ipv4, ipv6: ipv6, region: region, onResult: { [weak self] source, result in
            self?.accept(source, result)
        }, onFinish: { [weak self] in
            self?.finishCheck(timedOut: false)
        })
    }

    func stop() { cancelCheck() }

    private func cancelCheck() {
        detector.cancel()
        checkDeadline = nil
        isChecking = false
    }

    private func finishCheck(timedOut: Bool) {
        checkDeadline = nil
        didTimeOut = timedOut
        isChecking = false
        lastChecked = Date()
    }

    func accept(_ source: LeakSource, _ result: ProbeResult) {
        results[source] = result
        if source == .dns, let dnsMatchMethod, result.dnsMethod != dnsMatchMethod {
            matches.remove(.dns)
            self.dnsMatchMethod = nil
        }
        if let region, let match = result.matches(region) {
            if match { matches.insert(source) } else { matches.remove(source) }
            if source == .dns { dnsMatchMethod = match ? result.dnsMethod : nil }
        }
        onChange?()
    }
}
