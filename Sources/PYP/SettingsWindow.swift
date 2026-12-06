import AppKit
import SwiftUI

enum PetSetting {
    case scale(Double), roaming(Bool), gravity(Bool), idle(Int), monitoring(Bool)
    case visible(Provider, Bool), quota(Provider, Double?)
}

struct PetSettings {
    let scale: Double
    let roaming: Bool
    let gravity: Bool
    let idle: Int
    let monitoring: Bool
    let trusted: Bool
    let visible: Set<Provider>
    let quotas: [Provider: Double]
}

final class SettingsState: ObservableObject {
    @Published var pets: PetSettings

    init(pets: PetSettings) { self.pets = pets }
}

private struct PreferencesView: View {
    @ObservedObject var settings: SettingsState
    @ObservedObject var leaks: LeakMonitor
    @ObservedObject var internet: InternetReachability
    @ObservedObject var killSwitch: KillSwitchController
    let change: (PetSetting) -> Void
    let openAccessibility: () -> Void

    var body: some View {
        TabView {
            petSettings.tabItem { Label("桌宠", systemImage: "pawprint") }
            networkSettings.tabItem { Label("网络检测", systemImage: "network") }
            KillSwitchSettings(controller: killSwitch)
                .tabItem { Label("Kill Switch", systemImage: "shield.lefthalf.filled") }
        }
        .padding(.top, 12)
        .frame(minWidth: 630, minHeight: 535)
    }

    private var petSettings: some View {
        Form {
            Section("外观与行为") {
                LabeledContent("桌宠大小") {
                    HStack {
                        Slider(value: petBinding(\.scale, update: PetSetting.scale), in: 0.5...1.8, step: 0.01)
                            .frame(width: 170)
                            .accessibilityLabel("桌宠大小")
                        Text("\(Int((settings.pets.scale * 100).rounded()))%")
                            .monospacedDigit().frame(width: 43, alignment: .trailing)
                    }
                }
                Toggle("开启重力", isOn: petBinding(\.gravity, update: PetSetting.gravity))
                Toggle("随机走动、攀爬和倒挂", isOn: petBinding(\.roaming, update: PetSetting.roaming))
                Picker("闲置离屏时间", selection: petBinding(\.idle, update: PetSetting.idle)) {
                    Text("30 秒").tag(30)
                    Text("2 分钟").tag(120)
                    Text("5 分钟").tag(300)
                    Text("15 分钟").tag(900)
                }
            }
            Section("桌面客户端") {
                Toggle("监测桌面客户端", isOn: petBinding(\.monitoring, update: PetSetting.monitoring))
                if settings.pets.monitoring && !settings.pets.trusted {
                    Button("打开辅助功能设置…", action: openAccessibility)
                }
                ForEach(Provider.allCases, id: \.self) { provider in
                    LabeledContent {
                        HStack(spacing: 15) {
                            Toggle("显示 \(provider.title) 桌宠", isOn: Binding(
                                get: { settings.pets.visible.contains(provider) },
                                set: { change(.visible(provider, $0)) }
                            ))
                            .labelsHidden()
                            Picker("剩余额度", selection: Binding(
                                get: { settings.pets.quotas[provider] },
                                set: { change(.quota(provider, $0)) }
                            )) {
                                Text(provider == .codex || provider == .claude ? "自动额度" : "额度未指定").tag(nil as Double?)
                                ForEach([100.0, 40, 15, 0], id: \.self) { value in
                                    Text("手动 \(Int(value))%").tag(Optional(value))
                                }
                            }
                            .labelsHidden().frame(width: 123)
                            .accessibilityLabel("\(provider.title) 剩余额度")
                        }
                    } label: {
                        Text(provider.title)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private var networkSettings: some View {
        Form {
            Section {
                Toggle("检查互联网连通性", isOn: Binding(get: { internet.probeEnabled }, set: internet.setProbeEnabled))
                LabeledContent("桌宠网络状态", value: internet.online ? "在线" : "断网")
            } footer: {
                Text("通过本机网络路径尝试连接 Cloudflare 和 Google 的固定地址。探测不发送 DNS 查询，对方可看到连接的出口 IP。关闭后仅使用 macOS 的网络路径状态。")
            }
            Section("检测结果") {
                Toggle("自动检测公网 IP 和 DNS", isOn: Binding(get: { leaks.enabled }, set: leaks.setEnabled))
                LabeledContent("公网 IP 地区") { probeSummary(.ip) }
                LabeledContent("DNS 解析器地区") { probeSummary(.dns) }
                LabeledContent("泄漏状态") {
                    Text(leakStatus).foregroundStyle(leaks.matches.isEmpty ? Color.secondary : Color.red)
                }
                HStack {
                    if leaks.isChecking {
                        ProgressView().controlSize(.small)
                        Text(leaks.results[.ip] == nil ? "正在检测公网 IP…" : "正在检测 DNS…")
                            .foregroundStyle(.secondary)
                    } else if let date = leaks.lastChecked {
                        Text("上次检测 " + date.formatted(date: .omitted, time: .standard))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("立即检测", action: leaks.check)
                        .disabled(!leaks.enabled || !leaks.networkAvailable || leaks.region == nil || leaks.isChecking)
                }
            }
            Section {
                Picker("泄漏地区", selection: Binding(get: { leaks.region }, set: leaks.selectRegion)) {
                    Text("请选择地区").tag(nil as LeakRegion?)
                    ForEach(LeakRegion.allCases, id: \.self) { region in
                        Text(region.title).tag(Optional(region))
                    }
                }
                Picker("提示位置", selection: Binding(get: { leaks.placement }, set: leaks.setPlacement)) {
                    ForEach(LeakPlacement.allCases, id: \.self) { placement in
                        Text(placement.title).tag(placement)
                    }
                }
                if let region = leaks.region {
                    LabeledContent("该地区需提示的 AI") {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(Provider.allCases, id: \.self) { provider in
                                Toggle(provider.title, isOn: Binding(
                                    get: { leaks.restrictedProviders.contains(provider) },
                                    set: { leaks.setRestricted(provider, restricted: $0) }
                                ))
                                .toggleStyle(.checkbox)
                            }
                        }
                    }
                    Text("已为\(region.title)填入默认规则，可按你的账户或使用环境调整。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            } header: {
                Text("泄漏规则")
            } footer: {
                Text("主探测未取得公网 IP 时，由 IPIP 补测。至少确认一个出口且已取得的 IP 均未命中时，再用 Net.Coffee 检测 DNS。Net.Coffee 未观测到解析器时，使用系统 DNS 补测。探测服务可看到各自收到的出口 IP。")
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder
    private func probeSummary(_ source: LeakSource) -> some View {
        if source == .dns, let reason = leaks.dnsSkipReason {
            Text(reason).foregroundStyle(.secondary)
        } else if let result = leaks.results[source], !result.locations.isEmpty {
            let regions = Set(result.locations.map { $0.region + ($0.anycast ? "（Anycast）" : "") }).sorted()
            VStack(alignment: .trailing, spacing: 4) {
                Text(regions.joined(separator: "、")).multilineTextAlignment(.trailing)
                if source == .ip {
                    Text(result.locations.map(\.ip).joined(separator: "  /  "))
                        .font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                }
                if result.usedIPIP {
                    Text("IPIP · 公网 IP 补测").font(.caption).foregroundStyle(.secondary)
                }
                if let method = result.dnsMethod {
                    Text(method == .netCoffee ? "Net.Coffee · 系统探测" : "Net.Coffee 未确认 · 系统 DNS 补测")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if !result.complete {
                    Text("部分线路未确认").font(.caption).foregroundStyle(.secondary)
                }
            }
        } else if leaks.didTimeOut && leaks.results[source] == nil {
            Text(source == .dns && leaks.results[.ip] == nil ? "IP 超时，未探测 DNS" : "探测超时")
                .foregroundStyle(.secondary)
        } else {
            Text(leaks.results[source]?.dnsMethod == .systemFallback ? "Net.Coffee 与系统补测均待确认" :
                 leaks.results[source] != nil ? "未能确认" : leaks.isChecking ? "检测中…" : "—")
                .foregroundStyle(.secondary)
        }
    }

    private var leakStatus: String {
        if !leaks.enabled { return "自动检测已关闭" }
        guard let region = leaks.region else { return "请先选择泄漏地区" }
        if !leaks.matches.isEmpty {
            let sources = LeakSource.allCases.filter(leaks.matches.contains)
                .map { $0 == .dns ? "系统 DNS" : $0.rawValue }.joined(separator: " / ")
            let suffix = leaks.restrictedProviders.isEmpty ? " · 没有设定需提示的 AI" : ""
            return "\(sources) 命中\(region.title)\(suffix)" + (leaks.didTimeOut ? " · 本轮超时" : "")
        }
        if !leaks.networkAvailable { return "等待网络连接" }
        if leaks.didTimeOut { return "检测超时，结果待确认" }
        if LeakSource.allCases.allSatisfy({ leaks.results[$0]?.matches(region) == false }) {
            return "本次检测未命中\(region.title)"
        }
        return leaks.isChecking ? "等待检测结果" : "结果待确认"
    }

    private func petBinding<Value>(_ key: KeyPath<PetSettings, Value>,
                                   update: @escaping (Value) -> PetSetting) -> Binding<Value> {
        Binding(get: { settings.pets[keyPath: key] }, set: { change(update($0)) })
    }
}

final class SettingsWindow: NSWindowController {
    let state: SettingsState

    init(pets: PetSettings, leaks: LeakMonitor, internet: InternetReachability, killSwitch: KillSwitchController, change: @escaping (PetSetting) -> Void,
         openAccessibility: @escaping () -> Void) {
        let state = SettingsState(pets: pets)
        self.state = state
        let window = NSWindow(contentViewController: NSHostingController(rootView:
            PreferencesView(settings: state, leaks: leaks, internet: internet, killSwitch: killSwitch, change: change, openAccessibility: openAccessibility)
        ))
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let versionLabel = version.map { " · v\($0)" } ?? ""
        window.title = "PYP 设置\(versionLabel) · Made by ApexT"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.contentMinSize = NSSize(width: 630, height: 535)
        window.setContentSize(NSSize(width: 670, height: 620))
        window.center()
        window.isReleasedWhenClosed = false
        super.init(window: window)
    }

    required init?(coder: NSCoder) { nil }

    func present() {
        showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}
