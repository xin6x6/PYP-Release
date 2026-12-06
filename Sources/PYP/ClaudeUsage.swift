import Foundation

enum ClaudeUsage {
    private static let caption = #/(?i)^Usage:\s*(\d+(?:[.,]\d+)?)%\s+of\s+(?:the\s+)?(5[- ]hour|weekly)(?:\s+(?:usage\s+)?limit)?(?:,|$)/#

    static func read(caption text: String, now: Date) -> UsageReading? {
        guard let match = text.prefixMatch(of: caption),
              let used = Double(match.1.replacingOccurrences(of: ",", with: ".")), (0...100).contains(used) else { return nil }
        let window: UsageWindow = match.2.lowercased().hasPrefix("5") ? .fiveHours : .weekly
        return UsageReading(window: window, remaining: 100 - used,
                            resetsAt: reset(in: text, at: now) ?? refreshDeadline(at: now))
    }

    static func read(indicator labels: [String], value: Double, now: Date) -> UsageReading? {
        guard (0...100).contains(value) else { return nil }
        let names = Set(labels.map { $0.lowercased() })
        let window: UsageWindow
        if !names.isDisjoint(with: ["5-hour limit", "current session", "5-hour session", "当前会话", "5 小时额度"]) {
            window = .fiveHours
        } else if !names.isDisjoint(with: ["weekly · all models", "all models", "weekly limit", "所有模型", "周额度"]) {
            window = .weekly
        } else {
            return nil
        }
        let deadline = labels.compactMap { reset(in: $0, at: now) }.first ?? refreshDeadline(at: now)
        return UsageReading(window: window, remaining: 100 - value, resetsAt: deadline)
    }

    private static func refreshDeadline(at now: Date) -> TimeInterval {
        // The control can disappear when the user switches away from Code. Avoid keeping an unverified reading indefinitely.
        floor(now.timeIntervalSince1970 / 60) * 60 + 30 * 60
    }

    private static func reset(in text: String, at now: Date) -> TimeInterval? {
        guard let match = text.firstMatch(of: #/(?i)resets at\s+(\d{1,2}):(\d{2})(?:\s*([AP]M))?\s*$/#),
              var hour = Int(match.1), let minute = Int(match.2), (0...59).contains(minute) else { return nil }
        if let marker = match.3 {
            guard (1...12).contains(hour) else { return nil }
            hour = hour % 12 + (marker.uppercased() == "PM" ? 12 : 0)
        } else if !(0...23).contains(hour) {
            return nil
        }
        let calendar = Calendar.current
        if let today = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: now),
           today <= now && now.timeIntervalSince(today) < 90 {
            return today.timeIntervalSince1970
        }
        return calendar.nextDate(after: now, matching: DateComponents(hour: hour, minute: minute),
                                 matchingPolicy: .nextTime)?.timeIntervalSince1970
    }
}
