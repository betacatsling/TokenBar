import Foundation
import SQLite3

/// Completeness is separate from price coverage. A model can be priced while
/// entire tools or deleted histories remain outside the observed ledger.
public struct CoverageReport {
    public var issues: [String] = []
    public var retainedLogs: Int = 0
    public var missingCodexLogs: Int = 0

    public init(issues: [String] = [], retainedLogs: Int = 0, missingCodexLogs: Int = 0) {
        self.issues = issues
        self.retainedLogs = retainedLogs
        self.missingCodexLogs = missingCodexLogs
    }

    public static func inspect(cache: ScanCache) -> CoverageReport {
        let home = NSHomeDirectory()
        let env = ProcessInfo.processInfo.environment
        let codexHomes = CodexCollector.configuredHomes
        let claude = env["CLAUDE_CONFIG_DIR"] ?? home + "/.claude"
        let pi = env["PI_CODING_AGENT_DIR"] ?? home + "/.pi/agent"
        let gemini = env["GEMINI_CLI_HOME"] ?? home + "/.gemini"
        let xdg = env["XDG_DATA_HOME"] ?? home + "/.local/share"
        let magpie = MagpieCollector().root
        let configured = CodexCollector.roots(for: codexHomes) + [claude + "/projects",
                     pi + "/sessions", gemini + "/tmp", xdg + "/opencode", xdg + "/devin/cli", magpie]
        let roots = Array(Set(configured + configured.map(FileStatInfo.canonicalPath)))
        var report = CoverageReport(retainedLogs: cache.missingPathCount(under: roots))
        report.missingCodexLogs = codexHomes.reduce(0) { $0 + missingRollouts(in: $1 + "/state_5.sqlite") }
        if report.missingCodexLogs > 0 {
            report.issues.append("Codex 有 \(report.missingCodexLogs) 个历史会话缺少日志，历史总量不完整")
        }
        if report.retainedLogs > 0 {
            report.issues.append("已保留 \(report.retainedLogs) 份消失日志的已采集用量")
        }
        var unsupported: [String] = []
        if FileStatInfo.exists(at: home + "/.cursor/projects") { unsupported.append("Cursor") }
        if !unsupported.isEmpty { report.issues.append(unsupported.joined(separator: "、") + " 的账单用量尚未接入") }
        return report
    }

    private static let rolloutsLock = NSLock()
    private static var rolloutIndexes: [String: (signature: String, paths: [String])] = [:]

    public static func missingRollouts(in path: String) -> Int {
        guard FileStatInfo.exists(at: path) else { return 0 }
        let sig = ScanCache.signature(of: [path, path + "-wal"])
        rolloutsLock.lock()
        let index = rolloutIndexes[path]
        let cached = index?.signature == sig ? index?.paths : nil
        rolloutsLock.unlock()

        // The index can stay unchanged while logs disappear or are restored.
        let paths: [String]
        if let cached {
            paths = cached
        } else {
            guard let rows = try? SQLiteReader.withReadOnlyDatabase(at: path, busyTimeoutMs: 500, { db in
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, "SELECT rollout_path FROM threads", -1, &stmt, nil) == SQLITE_OK,
                      let stmt else { throw SQLiteReader.ReadError.queryFailed(sqlite3_errcode(db)) }
                defer { sqlite3_finalize(stmt) }
                var rows: [String] = []
                while try SQLiteReader.next(stmt) {
                    if let path = SQLiteReader.columnText(stmt, 0), !path.isEmpty { rows.append(path) }
                }
                return rows
            }) else { return 0 }
            rolloutsLock.lock()
            rolloutIndexes[path] = (sig, rows)
            rolloutsLock.unlock()
            paths = rows
        }
        return paths.reduce(0) { $0 + (FileStatInfo.exists(at: $1) ? 0 : 1) }
    }
}
