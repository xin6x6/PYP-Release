import Foundation

enum Provider: String, CaseIterable {
    case codex, chatgpt, claude, gemini, deepseek

    var title: String {
        switch self {
        case .codex: "Codex"
        case .chatgpt: "ChatGPT"
        case .claude: "Claude"
        case .gemini: "Gemini"
        case .deepseek: "DeepSeek"
        }
    }
}

enum Pose: String, CaseIterable {
    case standing, coding, browsing, waiting, terminal, writing, tired, seated
    case exhausted, offline, lifted, walking, climbing, hanging
    case asking, permission

    var isInChair: Bool { self == .seated || self == .exhausted }

    var title: String {
        switch self {
        case .standing: "站立"
        case .coding: "写代码"
        case .browsing: "浏览网页"
        case .waiting: "等终端回复"
        case .terminal: "操作终端"
        case .writing: "输出文字"
        case .tired: "站着打瞌睡"
        case .seated: "坐下休息"
        case .exhausted: "额度用光"
        case .offline: "断网"
        case .lifted: "被拎起来"
        case .walking: "走路"
        case .climbing: "侧边攀爬"
        case .hanging: "顶部倒挂"
        case .asking: "等待你回答"
        case .permission: "等待你授权"
        }
    }

    static func finished(remaining: Double?) -> Pose {
        guard let remaining else { return .standing }
        switch remaining {
        case ...0: return .exhausted
        case ..<25: return .seated
        case ..<60: return .tired
        default: return .standing
        }
    }
}

enum Activity: String {
    case coding, browsing, terminal, waiting, writing, asking, permission, completed, cancelled, promptDismissed, quota, output

    var needsUser: Bool { self == .asking || self == .permission }

    var pose: Pose? {
        switch self {
        case .coding: .coding
        case .browsing: .browsing
        case .terminal: .terminal
        case .waiting: .waiting
        case .writing: .writing
        case .asking: .asking
        case .permission: .permission
        case .completed, .cancelled, .promptDismissed, .quota, .output: nil
        }
    }
}

struct PetEvent {
    let provider: Provider
    let session: String
    let activity: Activity
    let remaining: Double?
    let quotaResetsAt: TimeInterval?
    var quotaWindow: UsageWindow? = nil
    /// Every current usage window (5 hours and weekly) carried by a `.quota` event.
    var readings: [UsageReading] = []
    var output: String? = nil
}

struct PetDetails: Equatable {
    let status: String
    let output: String?

    static func excerpt(_ text: String) -> String? {
        let compact = text.prefix(600).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !compact.isEmpty else { return nil }
        return compact.count > 220 ? String(compact.prefix(219)) + "…" : compact
    }
}

struct ProviderState {
    private struct Work {
        let activity: Activity
        let started: Date
        let seen: Date
    }

    private var active: [String: Work] = [:]
    private var outputs: [String: (text: String, seen: Date)] = [:]
    private var lastOutcome: (activity: Activity, session: String, seen: Date)?
    private var quota: (remaining: Double, reset: Date?)?
    var manualQuota: Double?
    private(set) var lastActivity = Date()

    mutating func receive(_ event: PetEvent, now: Date) {
        if event.activity == .output {
            outputs = outputs.filter { now.timeIntervalSince($0.value.seen) < 15 * 60 }
            outputs[event.session] = event.output.map { ($0, now) }
            return
        }
        if let remaining = event.remaining {
            quota = (remaining, event.quotaResetsAt.map(Date.init(timeIntervalSince1970:)))
        }
        if event.activity == .quota {
            if event.remaining == nil { quota = nil }
            return
        }
        lastActivity = now
        if event.activity.pose != nil {
            let previous = active[event.session]
            let started = previous?.activity == event.activity ? (previous?.started ?? now) : now
            active[event.session] = Work(activity: event.activity, started: started, seen: now)
        } else {
            active.removeValue(forKey: event.session)
            if event.activity != .promptDismissed {
                lastOutcome = (event.activity, event.session, now)
            }
        }
    }

    func details(at now: Date) -> PetDetails {
        if let (session, work) = currentWork(at: now) {
            let pose = workPose(work, at: now)
            if work.activity.needsUser {
                let output = outputs[session]?.text ?? active.filter { !$0.value.activity.needsUser }
                    .max { $0.value.seen < $1.value.seen }.flatMap { outputs[$0.key]?.text }
                return PetDetails(status: pose.title, output: output)
            }
            return PetDetails(status: "正在\(pose.title)", output: outputs[session]?.text)
        }
        let recent = outputs.values.filter { now.timeIntervalSince($0.seen) < 15 * 60 }
        if let lastOutcome, now.timeIntervalSince(lastOutcome.seen) < 15 * 60 {
            return PetDetails(status: lastOutcome.activity == .completed ? "任务已完成" : "任务已停止",
                              output: outputs[lastOutcome.session].flatMap { now.timeIntervalSince($0.seen) < 15 * 60 ? $0.text : nil })
        }
        return PetDetails(status: "空闲", output: recent.max { $0.seen < $1.seen }?.text)
    }

    mutating func clearDetails() {
        outputs.removeAll()
        lastOutcome = nil
    }

    private func currentWork(at now: Date) -> (key: String, value: Work)? {
        active.filter { now.timeIntervalSince($0.value.seen) < 45 * 60 }.max {
            let (first, second) = ($0.value, $1.value)
            if first.activity.needsUser != second.activity.needsUser { return second.activity.needsUser }
            return first.started < second.started
        }
    }

    private func workPose(_ work: Work, at now: Date) -> Pose {
        if work.activity == .terminal && now.timeIntervalSince(work.started) > 1.1 { return .waiting }
        return work.activity.pose ?? .standing
    }

    mutating func pose(at now: Date) -> Pose {
        active = active.filter { now.timeIntervalSince($0.value.seen) < 45 * 60 }
        if let work = currentWork(at: now)?.value { return workPose(work, at: now) }
        if let reset = quota?.reset, now >= reset { quota = nil }
        return .finished(remaining: manualQuota ?? quota?.remaining)
    }

    mutating func touch(_ now: Date) {
        lastActivity = now
    }
}
