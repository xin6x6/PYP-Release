import Foundation
import KillSwitchCore

struct KillSwitchFile {
    enum Section: String {
        case shadowrocket, domains, processes

        var header: String { "[\(rawValue)]" }
    }

    struct FormatError: LocalizedError {
        let line: Int
        let reason: String
        var errorDescription: String? { "配置文件第 \(line) 行：\(reason)" }
    }

    let url: URL

    func createIfMissing(domains: [String], processes: [String], port: String) throws {
        if FileManager.default.fileExists(atPath: url.path) { return }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let lines = ["# PYP Kill Switch · 保存后在设置中重新读取", "", Section.shadowrocket.header,
                     "port=\(port)", "", "# 每行一个域名或网址，域名规则包括子域名", Section.domains.header]
            + domains + ["", "# 每行一个签名标识或绝对路径", Section.processes.header] + processes + [""]
        do {
            try Data(lines.joined(separator: "\n").utf8).write(to: url, options: .withoutOverwriting)
        } catch let error as CocoaError where error.code == .fileWriteFileExists {
            // Another instance already created the file.
        }
    }

    func load() throws -> Document {
        try Document(text: String(contentsOf: url, encoding: .utf8))
    }

    func write(_ document: Document) throws {
        try Data(document.text.utf8).write(to: url, options: .atomic)
    }

    struct Document {
        let text: String
        let domains: [String]
        let processes: [String]
        let port: UInt16?

        private let lines: [String]
        private let headers: [Section: Int]
        private let contents: [Section: [Int: String]]

        init(text: String) throws {
            self.text = text
            let lines = text.replacingOccurrences(of: "\r\n", with: "\n")
                .components(separatedBy: "\n")
            var headers: [Section: Int] = [:]
            var contents: [Section: [Int: String]] = [:]
            var section: Section?
            var port: UInt16?
            for (index, raw) in lines.enumerated() {
                let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if line.isEmpty || line.hasPrefix("#") { continue }
                func invalid(_ message: String) -> FormatError { FormatError(line: index + 1, reason: message) }
                if line.hasPrefix("[") && line.hasSuffix("]") {
                    guard let next = Section(rawValue: String(line.dropFirst().dropLast())),
                          headers.updateValue(index, forKey: next) == nil else {
                        throw invalid("分组名称未知或重复。")
                    }
                    section = next
                    continue
                }
                guard let section else { throw invalid("请先填写分组名称。") }
                let value: String
                switch section {
                case .shadowrocket:
                    let pair = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                    guard pair.count == 2, pair[0].trimmingCharacters(in: .whitespaces) == "port",
                          contents[section]?.isEmpty != false else {
                        throw invalid("请填写一行 port=代理端口。")
                    }
                    value = pair[1].trimmingCharacters(in: .whitespaces)
                    if !value.isEmpty {
                        guard let number = UInt16(value), number > 0 else {
                            throw invalid("端口必须为 1–65535。")
                        }
                        port = number
                    }
                case .domains:
                    guard let domain = KillSwitchRules.domain(line) else { throw invalid("请输入有效的网址或域名。") }
                    value = domain
                case .processes:
                    guard let process = KillSwitchRules.process(line) else { throw invalid("请输入签名标识或绝对路径。") }
                    value = process.hasPrefix("/") ? URL(fileURLWithPath: process).resolvingSymlinksInPath().path : process
                }
                contents[section, default: [:]][index] = value
            }
            guard !headers.isEmpty else { throw FormatError(line: 1, reason: "缺少 [shadowrocket]、[domains] 或 [processes] 分组。") }
            self.lines = lines
            self.headers = headers
            self.contents = contents
            self.port = port
            domains = Self.uniqueValues(contents[.domains] ?? [:])
            processes = Self.uniqueValues(contents[.processes] ?? [:])
        }

        private static func uniqueValues(_ entries: [Int: String]) -> [String] {
            var seen: Set<String> = []
            return entries.sorted { $0.key < $1.key }.compactMap { seen.insert($0.value).inserted ? $0.value : nil }
        }

        func adding(_ value: String, to section: Section) throws -> Document {
            if contents[section]?.values.contains(value) == true { return self }
            return try inserting(value, into: section)
        }

        func removing(_ value: String, from section: Section) throws -> Document {
            let list = contents[section] ?? [:]
            return try replacing(lines.enumerated().compactMap { list[$0.offset] == value ? nil : $0.element })
        }

        func settingPort(_ port: String) throws -> Document {
            let entry = "port=\(port.trimmingCharacters(in: .whitespacesAndNewlines))"
            if let index = contents[.shadowrocket]?.keys.first {
                var updated = lines
                updated[index] = entry
                return try replacing(updated)
            }
            return try inserting(entry, into: .shadowrocket)
        }

        private func inserting(_ value: String, into section: Section) throws -> Document {
            var updated = lines
            if let header = headers[section] {
                let index = (contents[section]?.keys.max() ?? header) + 1
                updated.insert(value, at: index)
            } else {
                if updated.last != "" { updated.append("") }
                updated += [section.header, value, ""]
            }
            return try replacing(updated)
        }

        private func replacing(_ updated: [String]) throws -> Document {
            try Document(text: updated.joined(separator: "\n"))
        }
    }
}
