import Foundation

final class CodexActivity {
    private struct Cursor {
        var offset: UInt64 = 0
        var pending = Data()
        var discardPartialLine = false
        var active = false
        var tools: [(id: String, activity: Activity)] = []
        var lastActivity: Activity?
        var deferredActivity: Activity?
        var output: String?
        /// A question or approval waiting for the user. It is tracked apart from work because it can outlive the
        /// tool call that opened it (async questions return at once) and even the turn itself.
        var prompt: Activity?
        var promptCall: String?
        var promptEndsWithCall = true
    }

    private let queue = DispatchQueue(label: "pyp.codex-rollouts", qos: .utility)
    private let directory: URL
    private var timer: DispatchSourceTimer?
    private var cursors: [URL: Cursor] = [:]
    private var reportedPrompts: [String: Activity] = [:]
    private var quota: [UsageReading] = []
    private var quotaUpdatedAt = Date.distantPast
    private var reportedQuota: UsageReading?
    private var reportedReadings: [UsageReading] = []
    private var restoredQuota = false
    private let timestamp = ISO8601DateFormatter()
    private let wholeSecondTimestamp = ISO8601DateFormatter()
    private static let readLimit: UInt64 = 2 * 1024 * 1024
    private static let quotaMarker = Data("rate_limits".utf8)
    var onEvent: ((PetEvent) -> Void)?

    init() {
        let environment = ProcessInfo.processInfo.environment
        let home = environment["CODEX_HOME"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex", isDirectory: true)
        directory = home.appendingPathComponent("sessions", isDirectory: true)
        timestamp.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    }

    func start() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .seconds(1), leeway: .milliseconds(160))
        timer.setEventHandler { [weak self] in self?.scan() }
        self.timer = timer
        timer.resume()
    }

    private func scan() {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]
        guard let files = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: Array(keys),
                                                         options: [.skipsHiddenFiles]) else { return }
        let now = Date()
        var seen = Set<URL>()
        var olderQuotaFiles: [(file: URL, modified: Date, size: UInt64)] = []
        for case let file as URL in files {
            guard file.pathExtension == "jsonl", file.lastPathComponent.hasPrefix("rollout-"),
                  let attributes = try? file.resourceValues(forKeys: keys), attributes.isRegularFile == true,
                  let modified = attributes.contentModificationDate, let bytes = attributes.fileSize, bytes > 0 else { continue }
            let size = UInt64(bytes)
            if now.timeIntervalSince(modified) >= 15 * 60 {
                if !restoredQuota && now.timeIntervalSince(modified) < 7 * 24 * 60 * 60 {
                    olderQuotaFiles.append((file, modified, size))
                }
                continue
            }
            seen.insert(file)
            let previous = cursors[file]
            if var cursor = previous, cursor.offset == size {
                if let deferred = cursor.deferredActivity {
                    cursor.deferredActivity = nil
                    cursors[file] = cursor
                    emit(deferred, session: file.lastPathComponent)
                }
                continue
            }
            guard let handle = try? FileHandle(forReadingFrom: file) else { continue }
            defer { try? handle.close() }
            var cursor = previous ?? Cursor()
            if cursor.offset > size { cursor = Cursor() }
            let readLimit = Self.readLimit
            if size - cursor.offset > readLimit {
                cursor.offset = size - readLimit
                cursor.pending.removeAll()
                cursor.discardPartialLine = true
            }
            guard (try? handle.seek(toOffset: cursor.offset)) != nil,
                  let chunk = try? handle.read(upToCount: Int(size - cursor.offset)), !chunk.isEmpty else { continue }
            cursor.offset += UInt64(chunk.count)
            cursor.pending.append(chunk)
            var latest: Activity?
            var latestTool: Activity?
            if let lastEnd = cursor.pending.lastIndex(of: 10) {
                let completeLines = cursor.pending.prefix(through: lastEnd)
                cursor.pending = Data(cursor.pending.suffix(from: lastEnd + 1))
                for line in completeLines.split(separator: 10) {
                    if cursor.discardPartialLine {
                        cursor.discardPartialLine = false
                        continue
                    }
                    if let activity = consume(Data(line), cursor: &cursor, now: now, modified: modified) {
                        if latest == .completed || latest == .cancelled { latestTool = nil }
                        latest = activity
                        switch activity {
                        case .coding, .browsing, .terminal: latestTool = activity
                        case .cancelled: latestTool = nil
                        default: break
                        }
                    }
                }
            }
            if cursor.pending.count > Int(readLimit) {
                cursor.pending.removeAll()
                cursor.discardPartialLine = true
            }
            if let next = latest {
                cursor.deferredActivity = nil
                if (next == .writing || next == .completed), let latestTool,
                   previous != nil || now.timeIntervalSince(modified) < 2 {
                    // Keep a tool pose visible for one poll even if its turn has already completed.
                    latest = latestTool
                    cursor.deferredActivity = next
                }
            } else if let deferred = cursor.deferredActivity {
                latest = deferred
                cursor.deferredActivity = nil
            }
            cursors[file] = cursor
            if let latest { emit(latest, session: file.lastPathComponent) }
            reportPrompt(cursor.prompt, session: file.lastPathComponent)
            if cursor.output != previous?.output {
                emit(.output, session: file.lastPathComponent, output: cursor.output)
            }
        }
        for (file, cursor) in cursors where !seen.contains(file) {
            if cursor.active { emit(.cancelled, session: file.lastPathComponent) }
            else if cursor.deferredActivity == .completed { emit(.completed, session: file.lastPathComponent) }
        }
        cursors = cursors.filter { seen.contains($0.key) }
        if !restoredQuota {
            restoredQuota = true
            for entry in olderQuotaFiles.sorted(by: { $0.modified > $1.modified }).prefix(12) {
                if entry.modified < quotaUpdatedAt { break }
                restoreQuota(from: entry.file, size: entry.size, modified: entry.modified)
            }
        }
        updateQuota(at: now)
    }

    private struct Record: Decodable {
        let timestamp: String?
        let type: String
        let payload: Payload
    }

    private struct Payload: Decodable {
        let type: String?
        let name: String?
        let role: String?
        let call_id: String?
        let namespace: String?
        let input: String?
        let arguments: String?
        let item: Item?
        let rate_limits: CodexQuotaSnapshot?
    }

    private struct Item: Decodable {
        let type: String?
        let kind: String?
        let questions: [Ignored]?
    }

    private struct Ignored: Decodable {
        init(from decoder: Decoder) throws {}
    }

    private struct TextRecord: Decodable {
        struct Payload: Decodable {
            struct Part: Decodable {
                let type: String?
                let text: String?
            }

            let content: [Part]?
            let message: String?
            let last_agent_message: String?
        }

        let payload: Payload
    }

    private func restoreQuota(from file: URL, size: UInt64, modified: Date) {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return }
        defer { try? handle.close() }
        let start = size > Self.readLimit ? size - Self.readLimit : 0
        guard (try? handle.seek(toOffset: start)) != nil,
              let contents = try? handle.read(upToCount: Int(size - start)),
              let end = contents.lastIndex(of: 10) else { return }
        let lines = contents.prefix(through: end).split(separator: 10)
        for line in lines.dropFirst(start == 0 ? 0 : 1) where line.range(of: Self.quotaMarker) != nil {
            if let record = try? JSONDecoder().decode(Record.self, from: Data(line)) {
                captureQuota(record, at: recordDate(record, fallback: modified))
            }
        }
    }

    private func recordDate(_ record: Record, fallback: Date) -> Date {
        record.timestamp.flatMap { timestamp.date(from: $0) ?? wholeSecondTimestamp.date(from: $0) } ?? fallback
    }

    private func captureQuota(_ record: Record, at date: Date) {
        guard record.type == "event_msg", record.payload.type == "token_count", date >= quotaUpdatedAt,
              let readings = record.payload.rate_limits?.readings, !readings.isEmpty else { return }
        quota = readings.map { reading in
            let reset = reading.resetsAt ?? date.timeIntervalSince1970 + Double(reading.window.rawValue * 60)
            return UsageReading(window: reading.window, remaining: reading.remaining, resetsAt: reset)
        }
        quotaUpdatedAt = date
    }

    private func consume(_ data: Data, cursor: inout Cursor, now: Date, modified: Date) -> Activity? {
        guard let record = try? JSONDecoder().decode(Record.self, from: data), let type = record.payload.type else { return nil }
        let payload = record.payload
        let date = recordDate(record, fallback: modified)
        captureQuota(record, at: date)
        guard now.timeIntervalSince(date) < 15 * 60 else { return nil }
        updatePrompt(record, data: data, cursor: &cursor)
        var activity: Activity?
        switch (record.type, type) {
        case ("event_msg", "task_started"), ("event_msg", "turn_started"):
            cursor.active = true
            cursor.tools.removeAll()
            cursor.output = nil
            activity = .writing
        case ("event_msg", "task_complete"), ("event_msg", "turn_completed"):
            cursor.active = false
            cursor.tools.removeAll()
            if let output = Self.assistantOutput(data) { cursor.output = output }
            activity = .completed
        case ("event_msg", "turn_aborted"), ("event_msg", "task_aborted"):
            cursor.active = false
            cursor.tools.removeAll()
            activity = .cancelled
        case ("event_msg", "web_search_begin") where cursor.active:
            activity = .browsing
        case ("response_item", "web_search_call") where cursor.active:
            activity = .browsing
        case ("event_msg", "item_started"), ("event_msg", "item_completed"):
            guard cursor.active else { break }
            if payload.item?.type == "CommandExecution" {
                if type == "item_started" || !cursor.tools.isEmpty {
                    activity = .terminal
                } else if cursor.lastActivity == .terminal {
                    activity = .writing
                }
            }
            if payload.item?.type == "Extension", payload.item?.kind == "web.search" { activity = .browsing }
        case ("response_item", "function_call"), ("response_item", "custom_tool_call"):
            guard cursor.active, let name = payload.name,
                  let toolActivity = Self.activity(for: name, namespace: payload.namespace,
                                                   input: payload.input ?? payload.arguments) else { break }
            if let id = payload.call_id {
                cursor.tools.removeAll { $0.id == id }
                cursor.tools.append((id, toolActivity))
            }
            activity = toolActivity
        case ("response_item", "function_call_output"), ("response_item", "custom_tool_call_output"):
            guard cursor.active else { break }
            if let id = payload.call_id { cursor.tools.removeAll { $0.id == id } }
            activity = cursor.tools.last?.activity ?? .writing
        case ("response_item", "message") where cursor.active && payload.role == "assistant":
            if let output = Self.assistantOutput(data) { cursor.output = output }
            if cursor.tools.isEmpty { activity = .writing }
        case ("event_msg", "agent_message") where cursor.active:
            if let output = Self.assistantOutput(data) { cursor.output = output }
            if cursor.tools.isEmpty { activity = .writing }
        default:
            break
        }
        if let activity, activity != cursor.lastActivity || activity == .completed || activity == .cancelled {
            cursor.lastActivity = activity
            return activity
        }
        return nil
    }

    private static func assistantOutput(_ data: Data) -> String? {
        guard let payload = (try? JSONDecoder().decode(TextRecord.self, from: data))?.payload else { return nil }
        let output = payload.content?.filter { $0.type == "output_text" }.compactMap(\.text).joined(separator: " ")
        return (payload.last_agent_message ?? payload.message ?? output).flatMap(PetDetails.excerpt)
    }

    /// Tool names without namespace or the `_async` suffix, e.g. `request_user_input_async` → `request_user_input`.
    private static func baseName(_ name: String) -> String {
        let name = name.lowercased().split(separator: ".").last?.description ?? ""
        return name.hasSuffix("_async") ? String(name.dropLast(6)) : name
    }

    private static let questionTools: Set<String> = ["request_user_input", "ask_user", "ask_user_question"]
    private static let permissionTools: Set<String> = ["request_permissions", "request_permission", "request_approval"]
    private static let escalationMarkers = ["require_escalated", "with_escalated_permissions\":true",
                                            "with_escalated_permissions\": true", "with_escalated_permissions: true",
                                            "with_escalated_permissions:true"]

    /// Prompts are reported on their own session so that the next tool call, an async tool's immediate
    /// return or the end of the turn cannot replace them before the user answers.
    private func updatePrompt(_ record: Record, data: Data, cursor: inout Cursor) {
        let payload = record.payload
        switch (record.type, payload.type ?? "") {
        case ("event_msg", "task_started"), ("event_msg", "turn_started"), ("event_msg", "user_message"),
             ("event_msg", "turn_aborted"), ("event_msg", "task_aborted"):
            cursor.prompt = nil
        case ("response_item", "message") where payload.role == "user":
            cursor.prompt = nil
        case ("event_msg", "item_completed") where payload.item?.type == "UserMessage":
            cursor.prompt = nil
        case ("event_msg", "task_complete"), ("event_msg", "turn_completed"):
            // An approval belongs to the running turn. A question can still be answered after the turn ends.
            if cursor.prompt == .permission { cursor.prompt = nil }
        case ("event_msg", "item_started"), ("event_msg", "item_completed"):
            if payload.item?.type == "AgentMessage", payload.item?.questions?.isEmpty == false {
                openPrompt(.asking, call: nil, endsWithCall: false, cursor: &cursor)
            } else if cursor.prompt == .permission, !cursor.promptEndsWithCall,
                      payload.item?.type == "CommandExecution" {
                // The escalated command ran, so the approval was answered.
                cursor.prompt = nil
            }
        case ("event_msg", "exec_approval_request"), ("event_msg", "apply_patch_approval_request"),
             ("event_msg", "request_permissions"):
            openPrompt(.permission, call: payload.call_id, endsWithCall: true, cursor: &cursor)
        case ("event_msg", "request_user_input"):
            openPrompt(.asking, call: payload.call_id, endsWithCall: true, cursor: &cursor)
        case ("response_item", "function_call"), ("response_item", "custom_tool_call"):
            guard let name = payload.name else { break }
            let base = Self.baseName(name)
            let isAsync = name.lowercased().hasSuffix("_async")
            let input = payload.input ?? payload.arguments ?? ""
            if Self.questionTools.contains(base) {
                openPrompt(.asking, call: payload.call_id, endsWithCall: !isAsync, cursor: &cursor)
            } else if Self.permissionTools.contains(base) {
                openPrompt(.permission, call: payload.call_id, endsWithCall: !isAsync, cursor: &cursor)
            } else if Self.escalationMarkers.contains(where: input.contains) {
                // Codex asks for approval before it runs a command outside the sandbox.
                openPrompt(.permission, call: payload.call_id, endsWithCall: false, cursor: &cursor)
            }
        case ("response_item", "function_call_output"), ("response_item", "custom_tool_call_output"):
            guard let call = payload.call_id, call == cursor.promptCall else { break }
            // Async tools return at once and leave the prompt open. Blocking tools return with the answer.
            if cursor.promptEndsWithCall || cursor.prompt == .permission { cursor.prompt = nil }
        default:
            break
        }
    }

    private func openPrompt(_ prompt: Activity, call: String?, endsWithCall: Bool, cursor: inout Cursor) {
        // A pending approval outranks a question: the turn cannot continue without it.
        if cursor.prompt == .permission && prompt == .asking { return }
        cursor.prompt = prompt
        cursor.promptCall = call ?? cursor.promptCall
        cursor.promptEndsWithCall = endsWithCall
    }

    private func reportPrompt(_ prompt: Activity?, session: String) {
        guard reportedPrompts[session] != prompt else { return }
        reportedPrompts[session] = prompt
        emit(prompt ?? .promptDismissed, session: session + "#prompt")
    }

    /// The work pose for a tool call. Prompt tools return nil: their pose comes from `updatePrompt`.
    private static func activity(for name: String, namespace: String?, input: String?) -> Activity? {
        let base = baseName(name)
        if questionTools.contains(base) || permissionTools.contains(base) { return nil }
        let name = name.lowercased().split(separator: ".").last?.description ?? ""
        let tool = (namespace?.lowercased() ?? "") + "." + name
        if ["browser", "web_search", "web__", "web.run", "search_web", "search_service"].contains(where: tool.contains) {
            return .browsing
        }
        if tool.contains("cua_repl"), let input,
           ["cua.getTab(", "cua.getBrowser(", "cua.createBrowserTab(", ".playwright", ".dom_cua"].contains(where: input.contains) {
            return .browsing
        }
        if ["exec_command", "write_stdin", "shell", "bash", "terminal"].contains(name) { return .terminal }
        if ["wait", "sleep", "wait_agent", "wait_for"].contains(base) || tool == "clock.sleep" { return .waiting }
        if base == "send_message_to_user" { return .writing }
        if name == "exec", let input {
            if input.contains("tools.web__run(") { return .browsing }
            if input.contains("tools.exec_command(") || input.contains("tools.write_stdin(") { return .terminal }
        }
        if name.contains("document") || name.contains("write_page") { return .writing }
        return .coding
    }

    private func updateQuota(at now: Date) {
        let current = quota.filter { $0.isCurrent(at: now) }
        let reading = CodexQuotaSnapshot.preferred(readings: current, at: now)
        guard reading != reportedQuota || current != reportedReadings else { return }
        reportedQuota = reading
        reportedReadings = current
        emit(.quota, session: "codex-quota", quota: reading, readings: current)
    }

    private func emit(_ activity: Activity, session: String, quota: UsageReading? = nil,
                      readings: [UsageReading] = [], output: String? = nil) {
        let event = PetEvent(provider: .codex, session: session, activity: activity,
                             remaining: quota?.remaining, quotaResetsAt: quota?.resetsAt, quotaWindow: quota?.window,
                             readings: readings, output: output)
        DispatchQueue.main.async { [weak self] in self?.onEvent?(event) }
    }
}
