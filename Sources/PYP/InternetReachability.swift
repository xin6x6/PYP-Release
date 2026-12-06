import Combine
import Foundation
import Network
import Security

final class InternetReachability: ObservableObject {
    struct Path {
        let ipv4: Bool
        let ipv6: Bool
        var available: Bool { ipv4 || ipv6 }
    }

    typealias Probe = (Path, @escaping (Bool) -> Void) -> (() -> Void)

    @Published private(set) var online = true
    @Published private(set) var probeEnabled: Bool

    private let defaults: UserDefaults
    private let probe: Probe
    private var path: Path?
    private var nextCheck = Double.infinity
    private var cancelCheck: (() -> Void)?
    private var generation = 0

    init(defaults: UserDefaults = .standard, probe: Probe? = nil) {
        self.defaults = defaults
        self.probe = probe ?? Self.startTLSCheck
        probeEnabled = (defaults.object(forKey: "internetReachabilityProbe") as? Bool) ?? true
    }

    func setProbeEnabled(_ enabled: Bool) {
        guard enabled != probeEnabled else { return }
        probeEnabled = enabled
        defaults.set(enabled, forKey: "internetReachabilityProbe")
        if let path { pathChanged(path) }
    }

    func pathChanged(_ path: Path) {
        self.path = path
        stop()
        if !path.available || !probeEnabled {
            setOnline(path.available)
        } else {
            nextCheck = 0
        }
    }

    func poll(at time: Double) {
        guard let path, path.available, probeEnabled, cancelCheck == nil, time >= nextCheck else { return }
        nextCheck = .infinity
        generation += 1
        let current = generation
        cancelCheck = probe(path) { [weak self] online in
            DispatchQueue.main.async { [weak self] in
                guard let self, generation == current else { return }
                cancelCheck?()
                cancelCheck = nil
                setOnline(online)
                nextCheck = ProcessInfo.processInfo.systemUptime + (online ? 30 : 3)
            }
        }
    }

    func stop() {
        generation += 1
        cancelCheck?()
        cancelCheck = nil
        nextCheck = .infinity
    }

    private func setOnline(_ value: Bool) {
        if online != value { online = value }
    }

    private static let trustQueue = DispatchQueue(label: "pyp.internet.trust", qos: .utility)

    // Numeric destinations keep the reachability check independent of the current DNS resolver.
    private static func startTLSCheck(path: Path, completion: @escaping (Bool) -> Void) -> (() -> Void) {
        var targets: [(address: String, name: String)] = []
        if path.ipv4 {
            targets += [("1.1.1.1", "one.one.one.one"), ("8.8.8.8", "dns.google")]
        }
        if path.ipv6 {
            targets += [("2606:4700:4700::1111", "one.one.one.one"), ("2001:4860:4860::8888", "dns.google")]
        }
        let connections = targets.map { target in
            let tls = NWProtocolTLS.Options()
            let security = tls.securityProtocolOptions
            sec_protocol_options_set_tls_server_name(security, target.name)
            sec_protocol_options_set_verify_block(security, { _, peerTrust, verify in
                let trust = sec_trust_copy_ref(peerTrust).takeRetainedValue()
                let policy = SecPolicyCreateSSL(true, target.name as CFString)
                SecTrustSetNetworkFetchAllowed(trust, false)
                verify(SecTrustSetPolicies(trust, policy) == errSecSuccess && SecTrustEvaluateWithError(trust, nil))
            }, trustQueue)
            return NWConnection(host: NWEndpoint.Host(target.address), port: .https,
                                using: NWParameters(tls: tls))
        }
        var failed: Set<Int> = []
        var finished = false
        func cancel() {
            guard !finished else { return }
            finished = true
            connections.forEach {
                $0.stateUpdateHandler = nil
                $0.cancel()
            }
        }
        func finish(_ reachable: Bool) {
            guard !finished else { return }
            cancel()
            completion(reachable)
        }
        func start(_ index: Int) {
            let connection = connections[index]
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: finish(true)
                case .failed:
                    failed.insert(index)
                    if failed.count == connections.count { finish(false) }
                default: break
                }
            }
            connection.start(queue: .main)
        }
        if !connections.isEmpty { start(0) }
        if connections.count > 1 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                guard !finished else { return }
                (1..<connections.count).forEach(start)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { finish(false) }
        return cancel
    }
}
