import AppKit
import ApplicationServices

final class DesktopActivity {
    enum ClaudeConnection {
        case waitingForApp, waitingForWindow, idle, working, waitingForAnswer, waitingForPermission

        var title: String {
            switch self {
            case .waitingForApp: "连接状态 · 等待 Claude Desktop 启动"
            case .waitingForWindow: "连接状态 · 等待 Claude 窗口就绪"
            case .idle: "连接状态 · 已连接"
            case .working: "连接状态 · 正在生成"
            case .waitingForAnswer: "连接状态 · 等待你回答"
            case .waitingForPermission: "连接状态 · 等待你授权"
            }
        }
    }

    private struct Target {
        let pid: pid_t
        let provider: Provider
        let unifiedChatGPT: Bool
        let isActive: Bool
    }

    private let queue = DispatchQueue(label: "pyp.desktop-accessibility", qos: .utility)
    // Accessed only on the accessibility queue. Electron builds the web tree asynchronously.
    private var requestedAccessibility: Set<pid_t> = []
    private var active: [Provider: Activity] = [:]
    private var misses: [Provider: Int] = [:]
    private var lastActivityReport: [Provider: Date] = [:]
    private var activePrompts: [Provider: Activity] = [:]
    private var promptMisses: [Provider: Int] = [:]
    private var lastPromptReport: Date = .distantPast
    private var observedOutputs: [Provider: String] = [:]
    private var shownOutputs: [Provider: String] = [:]
    private var claudeQuotas: [UsageWindow: UsageReading] = [:]
    private var reportedClaudeQuota: UsageReading?
    private var reportedClaudeReadings: [UsageReading] = []
    private var scanning = false
    private var generation = 0
    private(set) var claudeConnection: ClaudeConnection = .waitingForApp
    var onEvent: ((PetEvent) -> Void)?

    static var isTrusted: Bool { AXIsProcessTrusted() }

    static func requestPermission() {
        guard !isTrusted else { return }
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    /// A grant made for another build or copy of PYP shows as enabled in System Settings but does not
    /// match this binary. Removing PYP's entry lets macOS ask again for the copy that is running now.
    @discardableResult
    static func resetPermission() -> Bool {
        guard let identifier = Bundle.main.bundleIdentifier else { return false }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
        process.arguments = ["reset", "Accessibility", identifier]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            return false
        }
        guard process.terminationStatus == 0 else { return false }
        requestPermission()
        return true
    }

    /// Something is generating or waiting for the user, so changes are expected soon.
    var isBusy: Bool { !active.isEmpty || !activePrompts.isEmpty }

    /// Scans running clients. Clients whose pets are all hidden are skipped: nothing would show their state.
    func scan(skipping hidden: Set<Provider> = []) {
        guard Self.isTrusted else {
            clear()
            return
        }
        guard !scanning else { return }
        let targets = NSWorkspace.shared.runningApplications.compactMap(Self.target(for:)).filter { target in
            !hidden.contains(target.provider) || (target.unifiedChatGPT && !hidden.contains(.codex))
        }
        let generation = self.generation
        scanning = true
        queue.async { [weak self] in
            guard let self else { return }
            self.requestedAccessibility.formIntersection(targets.map(\.pid))
            let observations = targets.map { ($0.provider, self.observe($0)) }
            let backgroundPrompts = Set(targets.compactMap { target -> Provider? in
                guard !target.isActive else { return nil }
                if target.unifiedChatGPT { return .codex }
                return target.provider == .claude ? .claude : nil
            })
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.scanning = false
                guard generation == self.generation else { return }
                self.apply(observations, backgroundPrompts: backgroundPrompts)
            }
        }
    }

    func clear() {
        generation += 1
        for provider in active.keys {
            publish(.cancelled, for: provider)
        }
        active.removeAll()
        for provider in activePrompts.keys { publishPrompt(.promptDismissed, for: provider) }
        activePrompts.removeAll()
        promptMisses.removeAll()
        misses.removeAll()
        lastActivityReport.removeAll()
        observedOutputs.removeAll()
        for provider in Array(shownOutputs.keys) { publishOutput(nil, for: provider) }
        claudeQuotas.removeAll()
        publishClaudeQuota()
        claudeConnection = .waitingForApp
    }

    static func provider(for app: NSRunningApplication) -> Provider? {
        target(for: app)?.provider
    }

    private static func target(for app: NSRunningApplication) -> Target? {
        let identifier = app.bundleIdentifier ?? ""
        let provider: Provider
        switch identifier {
        case "com.openai.chat", "com.openai.codex": provider = .chatgpt
        case "com.anthropic.claudefordesktop": provider = .claude
        case "com.google.GeminiMacOS": provider = .gemini
        default:
            guard app.localizedName?.caseInsensitiveCompare("DeepSeek") == .orderedSame,
                  app.activationPolicy == .regular else { return nil }
            provider = .deepseek
        }
        return Target(pid: app.processIdentifier, provider: provider, unifiedChatGPT: identifier == "com.openai.codex",
                      isActive: app.isActive)
    }

    // nil means there is currently no readable or applicable window.
    private struct Observation {
        let activity: Activity?
        var readings: [UsageReading] = []
        var output: String? = nil
        var prompts: [Provider: Activity] = [:]
        var applicable = true
    }

    private func observe(_ target: Target) -> Observation? {
        let app = AXUIElementCreateApplication(target.pid)
        AXUIElementSetMessagingTimeout(app, 0.16)
        let useMainWindow = target.provider == .claude || target.unifiedChatGPT
        if useMainWindow && !requestedAccessibility.contains(target.pid) {
            let result = AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            if result == .success || result == .attributeUnsupported { requestedAccessibility.insert(target.pid) }
        }
        let windows = Self.windows(of: app, includeUnlisted: useMainWindow)
        var observation: Observation?
        for window in windows.prefix(3) {
            guard let result = Self.observeWindow(window, target: target) else { continue }
            if let previous = observation {
                observation = Observation(activity: previous.activity ?? result.activity,
                                          readings: previous.readings + result.readings,
                                          output: previous.output ?? result.output,
                                          prompts: previous.prompts.merging(result.prompts) { focused, _ in focused },
                                          applicable: previous.applicable || result.applicable)
            } else {
                observation = result
            }
        }
        return observation
    }

    private static func windows(of app: AXUIElement, includeUnlisted: Bool) -> [AXUIElement] {
        let listed = value(kAXWindowsAttribute, on: app) as? [AXUIElement] ?? []
        let focused = window(kAXFocusedWindowAttribute, of: app)
        if !includeUnlisted {
            guard let focused, let index = listed.firstIndex(where: { CFEqual($0, focused) }) else { return listed }
            var ordered = listed
            ordered.insert(ordered.remove(at: index), at: 0)
            return ordered
        }

        // Electron can omit the main window from AXWindows when the client is in the background.
        let main = window(kAXMainWindowAttribute, of: app)
        var ordered: [AXUIElement] = []
        for candidate in [focused, main].compactMap({ $0 }) + listed
            where !ordered.contains(where: { CFEqual($0, candidate) }) {
            ordered.append(candidate)
        }
        return ordered
    }

    private static func window(_ attribute: String, of app: AXUIElement) -> AXUIElement? {
        guard let reference = value(attribute, on: app), CFGetTypeID(reference) == AXUIElementGetTypeID() else { return nil }
        return (reference as! AXUIElement)
    }

    private static func observeWindow(_ window: AXUIElement, target: Target) -> Observation? {
        let isClaude = target.provider == .claude
        let requireChatMode = target.unifiedChatGPT
        var elements: [(node: AXUIElement, parent: Int?)] = [(window, nil)]
        var offset = 0
        let scanComposer = isClaude || requireChatMode
        let deadline = ProcessInfo.processInfo.systemUptime + (scanComposer ? 0.42 : 0.32)
        let nodeLimit = scanComposer ? 1800 : 480
        let now = Date()
        var readings: [UsageReading] = []
        var output: String?
        var chatMode = !requireChatMode
        var hasWebContent = false
        var stop = false
        var activity: Activity = .writing
        var hasQuestion = false
        var hasPermission = false
        var claudePrompt = ClaudePromptControls()
        var codexCard = CodexQuestionCard()
        while offset < elements.count && offset < nodeLimit && ProcessInfo.processInfo.systemUptime < deadline {
            let index = offset
            let (element, _) = elements[index]
            offset += 1
            let node = AXAttributes(element)
            let role = node[kAXRoleAttribute] as? String
            let claudeDialog = isClaude && isDialog(role: role, subrole: node[kAXSubroleAttribute] as? String)
            if claudeDialog { claudePrompt.observeDialog(at: index) }
            if isClaude, role == kAXStaticTextRole,
               let label = node[kAXValueAttribute] as? String {
                let normalized = normalize(label)
                hasQuestion = hasQuestion || ClaudePromptControls.answerStatus.contains(normalized)
                hasPermission = hasPermission || ClaudePromptControls.permissionStatus.contains(normalized)
                claudePrompt.observe(normalized, isButton: false, at: index, parent: { elements[$0].parent })
            }
            if role == kAXStaticTextRole, requireChatMode, !hasQuestion,
               let label = node[kAXValueAttribute] as? String {
                let normalized = normalize(label)
                hasQuestion = waitingForAnswerLabels.contains(normalized)
                    || codexCard.observe(label: normalized, role: .text, at: index, parent: { elements[$0].parent })
            }
            if requireChatMode, !hasQuestion, role == kAXTextAreaRole || role == kAXTextFieldRole,
               let placeholder = node[kAXPlaceholderValueAttribute] as? String {
                hasQuestion = codexCard.observe(label: normalize(placeholder), role: .text, at: index, parent: { elements[$0].parent })
            }
            if [kAXStaticTextRole, kAXTextAreaRole, kAXTextFieldRole, kAXImageRole, "AXLink"].contains(role ?? "") { continue }

            if role == "AXHeading" || role == "AXDialog" || claudeDialog || (isClaude && role == "AXRadioGroup") {
                for key in [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute] {
                    guard let label = node[key] as? String else { continue }
                    let normalized = normalize(label)
                    hasQuestion = hasQuestion || questionLabels.contains(normalized)
                    if requireChatMode && !hasQuestion {
                        hasQuestion = codexCard.observe(label: normalized, role: .text, at: index, parent: { elements[$0].parent })
                    }
                    hasPermission = hasPermission || permissionLabels.contains(normalized)
                        || normalized.hasSuffix(" needs your permission to continue")
                    if isClaude {
                        hasQuestion = hasQuestion || ClaudePromptControls.answerStatus.contains(normalized)
                        hasPermission = hasPermission || ClaudePromptControls.permissionStatus.contains(normalized)
                        claudePrompt.observe(normalized, isButton: false, at: index, parent: { elements[$0].parent })
                    }
                    if role == "AXHeading", let excerpt = assistantExcerpt(label, provider: target.provider) {
                        output = excerpt
                        break
                    }
                }
            }
            if [kAXButtonRole, kAXRadioButtonRole, kAXTabGroupRole, kAXCheckBoxRole, kAXProgressIndicatorRole, kAXLevelIndicatorRole, kAXPopUpButtonRole, "AXStatus", "AXTab"].contains(role ?? "") {
                let identifier = node[kAXIdentifierAttribute] as? String ?? ""
                let title = node[kAXTitleAttribute] as? String ?? ""
                let description = node[kAXDescriptionAttribute] as? String ?? ""
                let help = role == kAXButtonRole && title.isEmpty && description.isEmpty
                    ? (node[kAXHelpAttribute] as? String ?? "") : ""
                let rawLabels = [identifier, title, description, help]
                let labels = rawLabels.map(normalize)

                if role == kAXButtonRole || role == "AXStatus" {
                    hasQuestion = hasQuestion || labels.contains(where: questionLabels.contains)
                    hasPermission = hasPermission || (labels.contains(where: permissionLabels.contains)
                        && node[kAXEnabledAttribute] as? Bool != false)
                }
                if requireChatMode, !hasQuestion, role == kAXButtonRole,
                   labels.contains(where: CodexQuestionCard.skipLabels.contains),
                   node[kAXEnabledAttribute] as? Bool != false {
                    hasQuestion = codexCard.observe(label: "skip", role: .button, at: index, parent: { elements[$0].parent })
                }
                if isClaude && [kAXButtonRole, kAXRadioButtonRole, kAXCheckBoxRole, "AXStatus"].contains(role ?? "") {
                    for label in labels where !label.isEmpty {
                        if role == "AXStatus" {
                            hasQuestion = hasQuestion || ClaudePromptControls.answerStatus.contains(label)
                            hasPermission = hasPermission || ClaudePromptControls.permissionStatus.contains(label)
                        }
                        claudePrompt.observe(label, isButton: role == kAXButtonRole, at: index,
                                             parent: { elements[$0].parent }, enabled: {
                            node[kAXEnabledAttribute] as? Bool != false
                        })
                    }
                }

                if isClaude && role == kAXPopUpButtonRole {
                    if let usage = rawLabels.lazy.compactMap({ ClaudeUsage.read(caption: $0, now: now) }).first {
                        readings.insert(usage, at: 0)
                    }
                } else if isClaude && [kAXLevelIndicatorRole, kAXProgressIndicatorRole].contains(role ?? ""),
                          let used = node[kAXValueAttribute] as? Double,
                          let usage = ClaudeUsage.read(indicator: rawLabels, value: used, now: now) {
                    readings.append(usage)
                }

                if requireChatMode && !chatMode && labels.contains(where: chatModeLabels.contains) {
                    chatMode = (node[kAXSelectedAttribute] as? Bool == true)
                        || (node[kAXValueAttribute] as? Bool == true)
                }
                if role == kAXButtonRole && labels.contains(where: { stopLabels.contains($0) || (isClaude && claudeStopLabels.contains($0)) }),
                   node[kAXEnabledAttribute] as? Bool != false {
                    stop = true
                }
                if role == kAXProgressIndicatorRole || role == "AXStatus" {
                    if labels.contains(where: searchLabels.contains) { activity = .browsing }
                    if labels.contains(where: terminalLabels.contains) { activity = .terminal }
                }
            }
            if let children = node[kAXChildrenAttribute] as? [AXUIElement] {
                if role == "AXWebArea" && !children.isEmpty { hasWebContent = true }
                if elements.count < nodeLimit {
                    elements.append(contentsOf: children.suffix(min(100, nodeLimit - elements.count)).map { ($0, index) })
                }
            }
        }
        hasQuestion = hasQuestion || claudePrompt.activity == .asking
        hasPermission = hasPermission || claudePrompt.activity == .permission
        guard !isClaude || hasWebContent || hasPermission || hasQuestion else { return nil }
        let prompt: Activity? = hasPermission ? .permission : (hasQuestion ? .asking : nil)
        let provider = requireChatMode && !chatMode ? Provider.codex : target.provider
        let isWorking = stop || activity != .writing
        return Observation(activity: chatMode && isWorking ? activity : nil, readings: readings, output: chatMode ? output : nil,
                           prompts: prompt.map { [provider: $0] } ?? [:], applicable: chatMode)
    }

    static func assistantExcerpt(_ label: String, provider: Provider) -> String? {
        let name = provider.title
        let prefixes = ["\(name) responded:", "\(name) said:", "\(name) 回复：", "\(name) 的回复："]
        guard let prefix = prefixes.first(where: { label.lowercased().hasPrefix($0.lowercased()) }) else { return nil }
        return PetDetails.excerpt(String(label.dropFirst(prefix.count)))
    }

    private static let chatModeLabels: Set<String> = ["chat", "chatgpt", "chat mode", "chat tab", "mode chat", "聊天", "对话"]
    private static let stopLabels: Set<String> = [
        "stop", "stop button", "stop generation", "stop generation button", "stop generating", "stop response",
        "stop streaming", "stop generating response", "stopgenerationbutton", "stopresponsebutton",
        "stop responding", "stop claude", "stop gemini", "stop current response", "interrupt generation",
        "停止", "停止生成", "停止回复", "停止回答", "停止作答", "停止回覆", "停止產生", "生成を停止",
    ]
    private static let claudeStopLabels: Set<String> = [
        "stop task", "stop turn", "stop current task", "interrupt claude", "停止任务", "中止任务",
    ]
    private static let searchLabels: Set<String> = [
        "searching the web", "browsing the web", "searching", "正在搜索", "正在搜索网页", "正在浏览网页",
    ]
    private static let terminalLabels: Set<String> = [
        "running command", "running terminal command", "executing command", "正在执行命令", "正在运行命令",
    ]
    private static let waitingForAnswerLabels: Set<String> = [
        "waiting for your answer", "正在等待你的回答", "等待你的回答", "等待您回答", "回答を待っています",
    ]
    private static let questionLabels = waitingForAnswerLabels.union([
        "submit answer", "submit answers", "next question", "previous question",
        "提交答案", "下一题", "上一题", "下一個問題", "上一個問題",
    ])
    private static let permissionLabels: Set<String> = [
        "allow once", "allow this conversation", "allow for this chat", "allow for this task", "allow for this session",
        "approve and run", "approve changes", "allow all edits",
        "仅允许一次", "仅此一次", "允許一次", "允许一次", "允许本次对话", "允许本次会话",
        "允许此对话", "允許此對話", "在此会话中允许", "批准并运行", "授予权限", "一度だけ許可", "この会話を許可",
    ]

    private static func normalize(_ input: String) -> String {
        input.lowercased().split(whereSeparator: { $0.isWhitespace || "_-.:。！：".contains($0) }).joined(separator: " ")
    }

    private static func isDialog(role: String?, subrole: String?) -> Bool {
        if role == "AXDialog" || role == "AXSheet" { return true }
        guard role == kAXGroupRole || role == kAXWindowRole, let subrole else { return false }
        return ["AXApplicationDialog", "AXApplicationAlertDialog", "AXDialog", "AXSystemDialog"].contains(subrole)
    }

    /// The attributes the scan reads from almost every element, fetched in one IPC round trip instead of one each.
    /// Each round trip also costs the observed client CPU, so this lowers the load on both sides.
    private struct AXAttributes {
        private static let batched = [kAXRoleAttribute, kAXSubroleAttribute, kAXChildrenAttribute, kAXValueAttribute,
                                      kAXTitleAttribute, kAXDescriptionAttribute, kAXIdentifierAttribute,
                                      kAXPlaceholderValueAttribute, kAXEnabledAttribute]
        private static let batchedSet = Set(batched)
        private let element: AXUIElement
        private var values: [String: CFTypeRef] = [:]
        private var batchSucceeded = false

        init(_ element: AXUIElement) {
            self.element = element
            var result: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(element, Self.batched as CFArray,
                                                         AXCopyMultipleAttributeOptions(rawValue: 0), &result) == .success,
                  let array = result as? [CFTypeRef], array.count == Self.batched.count else { return }
            batchSucceeded = true
            for (name, value) in zip(Self.batched, array) {
                // Missing attributes come back as AXValues that wrap an error.
                if CFGetTypeID(value) == AXValueGetTypeID(), AXValueGetType(value as! AXValue) == .axError { continue }
                values[name] = value
            }
        }

        subscript(attribute: String) -> CFTypeRef? {
            if batchSucceeded && Self.batchedSet.contains(attribute) { return values[attribute] }
            return DesktopActivity.value(attribute, on: element)
        }
    }

    fileprivate static func value(_ attribute: String, on element: AXUIElement) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &result) == .success else { return nil }
        return result
    }

    private func apply(_ observations: [(Provider, Observation?)], backgroundPrompts: Set<Provider>) {
        let now = Date()
        var observedUsage: Set<UsageWindow> = []
        for (provider, result) in observations where provider == .claude {
            for reading in result?.readings ?? [] where observedUsage.insert(reading.window).inserted {
                claudeQuotas[reading.window] = reading
            }
        }
        claudeQuotas = claudeQuotas.filter { $0.value.isCurrent(at: now) }
        publishClaudeQuota()
        applyPrompts(observations.compactMap(\.1), at: now, backgroundPrompts: backgroundPrompts)
        for provider in Provider.allCases where provider != .codex {
            let readable = observations.filter { $0.0 == provider }.compactMap(\.1).filter(\.applicable)
            let output = readable.compactMap(\.output).first
            let previous = observedOutputs[provider]
            observedOutputs[provider] = output
            if let activity = readable.compactMap(\.activity).first {
                misses[provider] = nil
                if output != previous {
                    publishOutput(output, for: provider)
                } else if active[provider] == nil {
                    publishOutput(nil, for: provider)
                }
                if active[provider] != activity || now.timeIntervalSince(lastActivityReport[provider] ?? .distantPast) >= 30 {
                    active[provider] = activity
                    lastActivityReport[provider] = now
                    publish(activity, for: provider)
                }
            } else if activePrompts[provider] != nil {
                misses[provider] = nil
            } else if active[provider] != nil {
                let consecutive = (misses[provider] ?? 0) + 1
                misses[provider] = consecutive
                if consecutive >= 2 {
                    active[provider] = nil
                    misses[provider] = nil
                    publish(readable.isEmpty ? .cancelled : .completed, for: provider)
                }
            }
            if active[provider] == nil, output != previous || readable.isEmpty {
                publishOutput(output, for: provider)
            }
        }
        if activePrompts[.claude] == .permission {
            claudeConnection = .waitingForPermission
        } else if activePrompts[.claude] == .asking {
            claudeConnection = .waitingForAnswer
        } else if active[.claude] != nil {
            claudeConnection = .working
        } else if let claude = observations.first(where: { $0.0 == .claude }) {
            claudeConnection = claude.1 == nil ? .waitingForWindow : .idle
        } else {
            claudeConnection = .waitingForApp
        }
    }

    private func applyPrompts(_ observations: [Observation], at now: Date, backgroundPrompts: Set<Provider>) {
        let refresh = now.timeIntervalSince(lastPromptReport) >= 30
        if refresh { lastPromptReport = now }
        for provider in Provider.allCases {
            if let prompt = observations.lazy.compactMap({ $0.prompts[provider] }).first {
                promptMisses[provider] = nil
                if activePrompts[provider] != prompt || refresh { publishPrompt(prompt, for: provider) }
                activePrompts[provider] = prompt
            } else if let prompt = activePrompts[provider] {
                // A background snapshot can omit the composer even while the prompt is still open.
                if backgroundPrompts.contains(provider) {
                    promptMisses[provider] = nil
                    if refresh { publishPrompt(prompt, for: provider) }
                    continue
                }
                if promptMisses[provider] == nil {
                    promptMisses[provider] = 1
                } else {
                    promptMisses[provider] = nil
                    activePrompts[provider] = nil
                    publishPrompt(.promptDismissed, for: provider)
                }
            }
        }
    }

    private func publishPrompt(_ activity: Activity, for provider: Provider) {
        onEvent?(PetEvent(provider: provider, session: "desktop-prompt", activity: activity, remaining: nil, quotaResetsAt: nil))
    }

    private func publish(_ activity: Activity, for provider: Provider) {
        onEvent?(PetEvent(provider: provider, session: "desktop", activity: activity, remaining: nil, quotaResetsAt: nil))
    }

    private func publishOutput(_ output: String?, for provider: Provider) {
        guard shownOutputs[provider] != output else { return }
        shownOutputs[provider] = output
        onEvent?(PetEvent(provider: provider, session: "desktop", activity: .output,
                          remaining: nil, quotaResetsAt: nil, output: output))
    }

    private func publishClaudeQuota() {
        let reading = claudeQuotas[.fiveHours] ?? claudeQuotas[.weekly]
        let readings = [claudeQuotas[.fiveHours], claudeQuotas[.weekly]].compactMap { $0 }
        guard reading != reportedClaudeQuota || readings != reportedClaudeReadings else { return }
        reportedClaudeQuota = reading
        reportedClaudeReadings = readings
        onEvent?(PetEvent(provider: .claude, session: "desktop-usage", activity: .quota,
                          remaining: reading?.remaining, quotaResetsAt: reading?.resetsAt,
                          quotaWindow: reading?.window, readings: readings))
    }
}

struct ClaudePromptControls {
    static let answerStatus: Set<String> = ["claude needs your input to continue", "claude 需要你回答才能继续"]
    static let permissionStatus: Set<String> = ["claude wants to use your browser", "claude wants to use your computer",
                                                "claude 想要使用你的浏览器", "claude 想要使用你的电脑"]

    private enum Control: Hashable { case choice, submit, allow, deny, confirm, cancel }
    private static let choices: Set<String> = ["something else", "type an answer to send", "select an option to send",
                                               "其他", "其他选项", "其它", "その他"]
    private static let submits: Set<String> = ["submit", "skip", "next", "submit answer", "submit answers",
                                               "提交", "跳过", "下一步", "提交答案", "送信", "スキップ", "次へ"]
    private static let approvals: Set<String> = ["allow", "always allow", "approve", "允许", "始终允许", "批准", "許可"]
    private static let denials: Set<String> = ["deny", "decline", "don’t allow", "don't allow", "do not allow",
                                               "拒绝", "不允许", "不允許", "許可しない"]
    private static let confirms: Set<String> = ["confirm", "确认", "確定", "確認"]
    private static let cancels: Set<String> = ["cancel", "取消", "キャンセル"]
    private var controlsByGroup: [Int: Set<Control>] = [:]
    private var dialogs: Set<Int> = []
    private(set) var activity: Activity?

    mutating func observeDialog(at index: Int) { dialogs.insert(index) }

    mutating func observe(_ label: String, isButton: Bool, at index: Int, parent: (Int) -> Int?,
                          enabled: () -> Bool = { true }) {
        guard activity != .permission else { return }
        let control: Control
        if Self.choices.contains(label) || label.hasPrefix("choose one of ") || label.hasPrefix("choose one or more of ") {
            control = .choice
        } else if isButton, Self.submits.contains(label) {
            control = .submit
        } else if isButton, ["allow once ", "allow for this task ", "always allow for this website ",
                             "allow all for this website ", "allow and switch to auto "].contains(where: (label + " ").hasPrefix) {
            if enabled() { activity = .permission }
            return
        } else if isButton, Self.approvals.contains(label), enabled() {
            control = .allow
        } else if isButton, Self.denials.contains(label), enabled() {
            control = .deny
        } else if isButton, Self.confirms.contains(label), enabled() {
            control = .confirm
        } else if isButton, Self.cancels.contains(label) {
            control = .cancel
        } else {
            return
        }
        var ancestor = index
        for _ in 0..<5 {
            guard let group = parent(ancestor) else { break }
            ancestor = group
            controlsByGroup[group, default: []].insert(control)
            let controls = controlsByGroup[group, default: []]
            if controls.contains(.allow) && (controls.contains(.deny) || dialogs.contains(group) && controls.contains(.cancel)) {
                activity = .permission
                return
            }
            if controls.isSuperset(of: [.choice, .submit]) || dialogs.contains(group) && controls.isSuperset(of: [.confirm, .cancel]) {
                activity = .asking
            }
        }
    }
}

struct CodexQuestionCard {
    enum Role { case text, button }
    private enum Control: Hashable { case heading, reply, skip }

    static let skipLabels: Set<String> = ["skip", "跳过", "跳過", "スキップ"]
    private static let headings: Set<String> = ["question", "问题", "問題", "質問"]
    private static let replies: Set<String> = ["or write your own response", "或自行撰写回复", "或自行撰寫回覆"]
    private var controlsByGroup: [Int: Set<Control>] = [:]

    mutating func observe(label: String, role: Role, at index: Int, parent: (Int) -> Int?) -> Bool {
        let control: Control
        switch role {
        case .button where Self.skipLabels.contains(label): control = .skip
        case .text where Self.headings.contains(label): control = .heading
        case .text where Self.replies.contains(label): control = .reply
        default: return false
        }
        var ancestor = index
        for _ in 0..<5 {
            guard let group = parent(ancestor) else { break }
            ancestor = group
            controlsByGroup[group, default: []].insert(control)
            let controls = controlsByGroup[group, default: []]
            if controls.contains(.skip) && (controls.contains(.heading) || controls.contains(.reply)) { return true }
        }
        return false
    }
}
