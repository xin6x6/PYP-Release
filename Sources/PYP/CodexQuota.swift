import Foundation

enum UsageWindow: Int {
    case fiveHours = 300
    case weekly = 10_080

    var title: String {
        switch self {
        case .fiveHours: "5 小时额度"
        case .weekly: "周额度"
        }
    }
}

struct UsageReading: Equatable {
    let window: UsageWindow
    let remaining: Double
    let resetsAt: TimeInterval?

    func isCurrent(at date: Date) -> Bool {
        (resetsAt ?? .infinity) > date.timeIntervalSince1970
    }
}

struct CodexQuotaSnapshot: Decodable {
    struct Window: Decodable {
        let used_percent: Double?
        let window_minutes: Int?
        let resets_at: TimeInterval?

        func reading(legacyWindow: UsageWindow) -> UsageReading? {
            let window = if let minutes = window_minutes {
                UsageWindow(rawValue: minutes)
            } else {
                Optional(legacyWindow)
            }
            guard let window, let used = used_percent, (0...100).contains(used),
                  resets_at?.isFinite != false else { return nil }
            return UsageReading(window: window, remaining: 100 - used, resetsAt: resets_at)
        }
    }

    let limit_id: String?
    let primary: Window?
    let secondary: Window?

    var readings: [UsageReading] {
        guard limit_id == nil || limit_id == "codex" else { return [] }
        return [primary?.reading(legacyWindow: .fiveHours), secondary?.reading(legacyWindow: .weekly)].compactMap { $0 }
    }

    static func preferred(readings: [UsageReading], at date: Date) -> UsageReading? {
        let current = readings.filter { $0.isCurrent(at: date) }
        return current.first(where: { $0.window == .fiveHours }) ?? current.first(where: { $0.window == .weekly })
    }
}
