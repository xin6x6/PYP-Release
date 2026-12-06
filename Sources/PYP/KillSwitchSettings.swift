import AppKit
import KillSwitchCore
import SwiftUI
import UniformTypeIdentifiers

struct KillSwitchSettings: View {
    @ObservedObject var controller: KillSwitchController
    @State private var port = ""
    @State private var website = ""
    @State private var process = ""
    @State private var validation: String?
    private let statusTimer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        Form {
            Section("配置文件") {
                HStack {
                    Button("打开配置文件…", action: controller.openConfiguration)
                    Button("重新读取") {
                        if controller.readConfiguration() { loadPort() }
                    }
                }
                Text(controller.configurationPath)
                    .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                if let error = controller.configurationError {
                    Text(error).foregroundStyle(.red).textSelection(.enabled)
                } else if controller.hasPendingChanges {
                    Text("文件已更新。关闭并重新开启 Kill Switch 后，运行中的规则才会更新。")
                        .foregroundStyle(.orange)
                } else {
                    Text("在 [domains] 下每行填写一个网址。外部编辑后保存，再点「重新读取」。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            Section("Shadowrocket") {
                LabeledContent("状态", value: controller.status)
                LabeledContent("本机 SOCKS5 端口") {
                    HStack {
                        TextField("填写代理共享端口", text: $port)
                            .frame(width: 155)
                            .onSubmit(savePort)
                        Button("保存", action: savePort)
                            .disabled(port == (controller.document?.port.map(String.init) ?? ""))
                    }
                    .disabled(controller.working)
                }
                Text("在 Shadowrocket 开启代理共享，使用无需认证的 SOCKS5 端口，并将全局路由设为「代理」。")
                    .font(.footnote).foregroundStyle(.secondary)
                HStack {
                    if controller.configured {
                        Button("关闭 Kill Switch", action: controller.disable)
                        if controller.needsRestart {
                            Button("启动系统代理", action: controller.retry)
                        }
                    } else {
                        Button("开启 Kill Switch") {
                            let savedPort = controller.document?.port.map(String.init) ?? ""
                            if port == savedPort || storePort() { controller.enable() }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    if controller.working { ProgressView().controlSize(.small) }
                }
                .disabled(!controller.extensionBundled || controller.working)
                if !controller.extensionBundled {
                    Text("此构建缺少已签名的 PYP 网络扩展。可以保存规则，安装带扩展的版本后再开启。")
                        .foregroundStyle(.orange)
                }
                if let error = controller.errorMessage {
                    Text(error).foregroundStyle(.red).textSelection(.enabled)
                }
            }
            Section("保护的网址") {
                entries(controller.document?.domains ?? [], section: .domains)
                HStack {
                    TextField("例如 chatgpt.com", text: $website).onSubmit(addDomain)
                    Button("添加网址", action: addDomain).disabled(website.isEmpty)
                }
                Text("使用域名匹配（含子域名）。网址中的路径不影响匹配范围。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            .disabled(controller.working)
            Section("保护的软件进程") {
                entries(controller.document?.processes ?? [], section: .processes)
                HStack {
                    TextField("签名标识或可执行文件的绝对路径", text: $process).onSubmit(addProcess)
                    Button("添加进程", action: addProcess).disabled(process.isEmpty)
                    Button("选择应用…", action: chooseApp)
                }
                Text("选择 .app 会同时保护应用包内的网络辅助进程。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            .disabled(controller.working)
            if let validation { Text(validation).foregroundStyle(.red) }
            Text(controller.configured ?
                 "启用后请重新启动受保护的浏览器或应用，以关闭旧连接。" :
                 "网址规则依赖 macOS 提供的连接信息。建议同时添加浏览器或桌面客户端以覆盖仅有 IP 地址的连接。")
                .font(.footnote).foregroundStyle(.secondary)
        }
        .formStyle(.grouped)
        .onAppear { loadPort() }
        .onChange(of: controller.document?.port) { _ in loadPort() }
        .onReceive(statusTimer) { _ in controller.refreshStatus() }
    }

    private func entries(_ values: [String], section: KillSwitchFile.Section) -> some View {
        ForEach(values, id: \.self) { value in
            LabeledContent {
                Button {
                    controller.editConfiguration { try $0.removing(value, from: section) }
                    validation = nil
                } label: {
                    Image(systemName: "minus.circle")
                }
                .accessibilityLabel("移除 \(value)")
                .buttonStyle(.borderless)
            } label: {
                Text(value).textSelection(.enabled)
            }
        }
    }

    private func addDomain() {
        guard let value = KillSwitchRules.domain(website) else {
            validation = "请输入有效的 HTTP/HTTPS 网址或域名。"
            return
        }
        guard controller.editConfiguration({ try $0.adding(value, to: .domains) }) else { return }
        website = ""
        validation = nil
    }

    private func addProcess() {
        guard let value = KillSwitchRules.process(process),
              !value.localizedCaseInsensitiveContains("com.liguangming.Shadowrocket"),
              !value.localizedCaseInsensitiveContains("/Shadowrocket.app") else {
            validation = "请输入应用签名标识或绝对路径。Shadowrocket 是代理上游。"
            return
        }
        let rule = value.hasPrefix("/") ? URL(fileURLWithPath: value).resolvingSymlinksInPath().path : value
        guard controller.editConfiguration({ try $0.adding(rule, to: .processes) }) else { return }
        process = ""
        validation = nil
    }

    private func loadPort() {
        port = controller.document?.port.map(String.init) ?? ""
    }

    private func savePort() { _ = storePort() }

    private func storePort() -> Bool {
        guard controller.editConfiguration({ try $0.settingPort(port) }) else { return false }
        loadPort()
        return true
    }

    private func chooseApp() {
        let picker = NSOpenPanel()
        picker.allowedContentTypes = [.application]
        picker.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        picker.canChooseDirectories = false
        picker.canChooseFiles = true
        picker.allowsMultipleSelection = false
        guard let window = NSApp.keyWindow else { return }
        picker.beginSheetModal(for: window) { response in
            guard response == .OK, let url = picker.url else { return }
            process = url.resolvingSymlinksInPath().path
            addProcess()
        }
    }
}
