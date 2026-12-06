import AppKit
import Darwin

/// Decides which AI clients are currently connected, i.e. have a running client process on this Mac.
/// Desktop clients are matched by their app bundle. Codex also counts when a `codex` CLI or app-server process runs.
enum ConnectionMonitor {
    /// The last `codex` process found. Checking that one process is much cheaper than listing every process.
    private static var codexPID: pid_t?

    static func connectedProviders() -> Set<Provider> {
        let apps = NSWorkspace.shared.runningApplications
        var result = Set(apps.compactMap(DesktopActivity.provider(for:)))
        if apps.contains(where: { $0.bundleIdentifier == "com.openai.codex" }) || codexProcessRunning() {
            result.insert(.codex)
        }
        return result
    }

    private static func isCodex(_ name: String) -> Bool { name.lowercased().hasPrefix("codex") }

    private static func codexProcessRunning() -> Bool {
        if let pid = codexPID {
            var name = [CChar](repeating: 0, count: 64)
            if proc_name(pid, &name, UInt32(name.count)) > 0, isCodex(String(cString: name)) { return true }
            codexPID = nil
        }
        // One sysctl returns every process with its command name, instead of one system call per process.
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        var size = 0
        guard sysctl(&mib, 4, nil, &size, nil, 0) == 0, size > 0 else { return false }
        size += size / 8
        var processes = [kinfo_proc](repeating: kinfo_proc(), count: size / MemoryLayout<kinfo_proc>.stride)
        guard sysctl(&mib, 4, &processes, &size, nil, 0) == 0 else { return false }
        for process in processes.prefix(size / MemoryLayout<kinfo_proc>.stride) where process.kp_proc.p_pid > 0 {
            let name = withUnsafeBytes(of: process.kp_proc.p_comm) { bytes in
                String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
            }
            if isCodex(name) {
                codexPID = process.kp_proc.p_pid
                return true
            }
        }
        return false
    }
}
