import AppKit
import Combine
import Foundation
import KillSwitchCore
import NetworkExtension
import SystemExtensions

final class KillSwitchController: NSObject, ObservableObject, OSSystemExtensionRequestDelegate {
    @Published private(set) var document: KillSwitchFile.Document?
    @Published private(set) var configurationError: String?
    @Published private(set) var configured = false
    @Published private(set) var working = false
    @Published private(set) var needsRestart = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var status = "未开启"

    private let file: KillSwitchFile
    private var manager: NETransparentProxyManager?
    private var activation: OSSystemExtensionRequest?

    var extensionBundled: Bool {
        let directory = Bundle.main.bundleURL.appendingPathComponent("Contents/Library/SystemExtensions")
        return FileManager.default.fileExists(atPath: directory
            .appendingPathComponent(KillSwitchRules.providerID + ".systemextension").path)
    }

    init(defaults: UserDefaults = .standard) {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        file = KillSwitchFile(url: support.appendingPathComponent("PYP/kill-switch.txt"))
        super.init()
        do {
            try file.createIfMissing(
                domains: defaults.stringArray(forKey: "killSwitchDomains") ?? KillSwitchRules.defaults,
                processes: defaults.stringArray(forKey: "killSwitchProcesses") ?? [],
                port: defaults.string(forKey: "killSwitchSOCKSPort") ?? ""
            )
            _ = readConfiguration()
        } catch {
            configurationError = error.localizedDescription
        }
        if extensionBundled { reload() }
    }

    var hasPendingChanges: Bool {
        guard configured, let activeRules, let document else { return false }
        return activeRules.port != document.port || activeRules.domains != document.domains ||
            activeRules.processes != document.processes
    }

    var configurationPath: String { file.url.path }

    private var activeRules: KillSwitchRules? {
        let config = (manager?.protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration
        return (config?["rules"] as? Data).flatMap { try? JSONDecoder().decode(KillSwitchRules.self, from: $0) }
    }

    func openConfiguration() {
        if !NSWorkspace.shared.open(file.url) {
            configurationError = "无法打开配置文件。"
        }
    }

    @discardableResult
    func readConfiguration() -> Bool {
        do {
            document = try file.load()
            configurationError = nil
            return true
        } catch {
            configurationError = error.localizedDescription
            return false
        }
    }

    @discardableResult
    func editConfiguration(_ update: (KillSwitchFile.Document) throws -> KillSwitchFile.Document) -> Bool {
        do {
            let original = try file.load()
            let updated = try update(original)
            if updated.text != original.text { try file.write(updated) }
            document = updated
            configurationError = nil
            return true
        } catch {
            configurationError = error.localizedDescription
            return false
        }
    }

    func refreshStatus() {
        guard !working else { return }
        guard let manager, manager.isEnabled else {
            needsRestart = false
            setStatus("未开启")
            return
        }
        let proxyStatus = manager.connection.status
        let stopped = proxyStatus == .disconnected || proxyStatus == .invalid
        if needsRestart != stopped { needsRestart = stopped }
        guard proxyStatus == .connected else {
            setStatus(manager.connection.status == .connecting ? "正在启动系统代理" : "系统代理未运行 · 规则未生效")
            return
        }
        let connected = activeRules.map { KillSwitchRules.shadowrocketConnected($0.serviceID) } ?? false
        setStatus(connected ? "系统代理运行中 · 命中连接仅可通过 SOCKS5" :
            "系统代理运行中 · Shadowrocket 断开，阻断命中连接")
    }

    private func setStatus(_ value: String) {
        if status != value { status = value }
    }

    func enable() {
        guard !working, extensionBundled else { return }
        guard readConfiguration(), let document else { return }
        guard let port = document.port, !document.domains.isEmpty || !document.processes.isEmpty else {
            errorMessage = "请输入 Shadowrocket 的 SOCKS5 端口，并至少添加一条规则。"
            return
        }
        working = true
        errorMessage = nil
        let domains = document.domains
        let processes = document.processes
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let result = Result { try KillSwitchRules.shadowrocketServiceID() }
            DispatchQueue.main.async {
                guard let self else { return }
                do {
                    let service = try result.get()
                    let rules = KillSwitchRules(domains: domains, processes: processes, port: port, serviceID: service)
                    try self.activate(rules)
                } catch {
                    self.complete(error)
                }
            }
        }
    }

    func retry() {
        guard !working, configured else { return }
        working = true
        errorMessage = nil
        reload(start: true)
    }

    func disable() {
        guard !working, let manager else { return }
        working = true
        errorMessage = nil
        manager.isEnabled = false
        manager.saveToPreferences { [weak self] error in
            DispatchQueue.main.async {
                if error == nil { manager.connection.stopVPNTunnel() }
                self?.reload(previousError: error)
            }
        }
    }

    private var pendingRules: KillSwitchRules?

    private func activate(_ rules: KillSwitchRules) throws {
        guard rules.isValid else { throw CocoaError(.validationMissingMandatoryProperty) }
        pendingRules = rules
        setStatus("等待 macOS 启用 PYP 网络扩展")
        let request = OSSystemExtensionRequest.activationRequest(forExtensionWithIdentifier: KillSwitchRules.providerID,
                                                                  queue: .main)
        activation = request
        request.delegate = self
        OSSystemExtensionManager.shared.submitRequest(request)
    }

    func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        setStatus("请在系统设置的「登录项与扩展 → 网络扩展」中允许 PYP")
    }

    func request(_ request: OSSystemExtensionRequest, actionForReplacingExtension existing: OSSystemExtensionProperties,
                 withExtension ext: OSSystemExtensionProperties) -> OSSystemExtensionRequest.ReplacementAction {
        .replace
    }

    func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) {
        activation = nil
        defer { pendingRules = nil }
        guard result == .completed, let rules = pendingRules else {
            complete(NSError(domain: "PYP.KillSwitch", code: 2,
                             userInfo: [NSLocalizedDescriptionKey: "请重启 Mac，然后重新开启功能。"]))
            return
        }
        configure(rules)
    }

    func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
        activation = nil
        pendingRules = nil
        complete(error)
    }

    private func configure(_ rules: KillSwitchRules) {
        NETransparentProxyManager.loadAllFromPreferences { [weak self] managers, error in
            DispatchQueue.main.async {
                guard let self else { return }
                if let error { self.complete(error); return }
                let manager = self.findManager(in: managers) ?? NETransparentProxyManager()
                do {
                    let tunnel = NETunnelProviderProtocol()
                    tunnel.providerBundleIdentifier = KillSwitchRules.providerID
                    tunnel.serverAddress = "127.0.0.1"
                    tunnel.providerConfiguration = ["rules": try JSONEncoder().encode(rules)]
                    manager.protocolConfiguration = tunnel
                    manager.localizedDescription = "PYP · Shadowrocket Kill Switch"
                    manager.isEnabled = true
                    manager.saveToPreferences { [weak self] error in
                        DispatchQueue.main.async {
                            if let error { self?.reload(previousError: error) }
                            else { self?.reload(start: true) }
                        }
                    }
                } catch {
                    self.complete(error)
                }
            }
        }
    }

    private func reload(start: Bool = false, previousError: Error? = nil) {
        NETransparentProxyManager.loadAllFromPreferences { [weak self] managers, loadError in
            DispatchQueue.main.async {
                guard let self else { return }
                if loadError == nil {
                    self.manager = self.findManager(in: managers)
                    self.configured = self.manager?.isEnabled ?? false
                }
                var error = previousError ?? loadError
                if start, error == nil {
                    do { try self.manager?.connection.startVPNTunnel() }
                    catch let startError { error = startError }
                }
                self.complete(error)
            }
        }
    }

    private func findManager(in managers: [NETransparentProxyManager]?) -> NETransparentProxyManager? {
        managers?.first {
            ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == KillSwitchRules.providerID
        }
    }

    private func complete(_ error: Error?) {
        working = false
        errorMessage = error?.localizedDescription
        refreshStatus()
    }
}
