import Foundation
import Darwin
import SQLite3

/// Native Swift collector for Antigravity conversation SQLite databases and
/// T3 Code native-session attribution / Codex fallback cache.
///
/// Replaces the legacy Python subprocess (`remote_collect.py --sessions-only`)
/// and persists per-DB parsed metadata incrementally inside `ScanCache`'s SQLite
/// store instead of rewriting a multi-megabyte `agy-session-cache.json`.
public enum SessionUsageCollector {
    private static let cacheLock = NSLock()
    private static var cachedT3ThreadsSig: String?
    private static var cachedT3Threads: [String: Set<String>] = [:]
    private struct SessionKey: Equatable {
        let cache: UUID
        let signature: String
        let routing: [String: Set<String>]
        let covered: Set<String>
    }
    private static var cachedSessionKey: SessionKey?
    private static var cachedSessionResult: (buckets: [UsageBucket], issues: [String]) = ([], [])

    private static let t3CacheVersionRegex = try! NSRegularExpression(
        pattern: #"^usage-scan-cache-v(\d+)\.json$"#,
        options: []
    )

    public static var t3DataHome: String {
        let root = ProcessInfo.processInfo.environment["T3_HOME"].flatMap { $0.isEmpty ? nil : $0 }
            ?? NSHomeDirectory() + "/.t3"
        return root + "/userdata"
    }

    public static var geminiHome: String {
        ProcessInfo.processInfo.environment["GEMINI_CLI_HOME"].flatMap { $0.isEmpty ? nil : $0 }
            ?? NSHomeDirectory() + "/.gemini"
    }

    public static func invalidateMemo() {
        cacheLock.lock()
        cachedT3ThreadsSig = nil
        cachedT3Threads = [:]
        cachedSessionKey = nil
        cachedSessionResult = ([], [])
        cacheLock.unlock()
    }

    /// Reads strong native session IDs referenced by T3 Code (`codex` & `antigravity`).
    public static func t3SessionIDs(dataHome: String = t3DataHome) -> [String: Set<String>] {
        let dbPath = dataHome + "/statev2.sqlite"
        let sig = ScanCache.signature(of: [dbPath, dbPath + "-wal"])
        cacheLock.lock()
        if cachedT3ThreadsSig == sig {
            let hit = cachedT3Threads
            cacheLock.unlock()
            return hit
        }
        cacheLock.unlock()

        guard let result = try? readT3SessionIDs(dbPath: dbPath) else { return [:] }
        cacheLock.lock()
        cachedT3ThreadsSig = sig
        cachedT3Threads = result
        cacheLock.unlock()
        return result
    }

    /// T3 can launch each Codex instance with a separate CODEX_HOME. Discover
    /// logs even before its usage cache is built. A shared home is not proof
    /// of T3 attribution, which still requires a strong native thread ID.
    static func t3CodexHomes(dataHome: String = t3DataHome, userHome: String = NSHomeDirectory()) -> [String] {
        let settings = URL(fileURLWithPath: dataHome).appendingPathComponent("settings.json")
        guard let data = try? Data(contentsOf: settings),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let instances = root["providerInstances"] as? [String: Any] else { return [] }
        return instances.keys.sorted().compactMap { key in
            guard let instance = instances[key] as? [String: Any],
                  instance["driver"] as? String == "codex",
                  let config = instance["config"] as? [String: Any],
                  let path = config["homePath"] as? String, !path.contains("\0") else { return nil }
            if path.hasPrefix("~/") { return userHome + path.dropFirst() }
            return path.hasPrefix("/") ? path : nil
        }
    }

    public static func t3CodexIDs(dataHome: String = t3DataHome) -> Set<String> {
        t3SessionIDs(dataHome: dataHome)["codex"] ?? []
    }

    private static func readT3SessionIDs(dbPath: String) throws -> [String: Set<String>] {
        guard FileStatInfo.exists(at: dbPath) else { return [:] }
        let query = """
            SELECT driver, payload_json
            FROM orchestration_v2_projection_provider_threads
            WHERE driver IN ('codex', 'antigravity')
            """
        return try SQLiteReader.withReadOnlyDatabase(at: dbPath, busyTimeoutMs: 200) { db in
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw SQLiteReader.ReadError.queryFailed(sqlite3_errcode(db)) }
            defer { sqlite3_finalize(stmt) }
            var matches: [String: Set<String>] = [:]
            while try SQLiteReader.next(stmt) {
                autoreleasepool {
                    guard let driver = SQLiteReader.columnText(stmt, 0),
                          let text = SQLiteReader.columnText(stmt, 1),
                          let data = text.data(using: .utf8),
                          let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                          let reference = payload["nativeThreadRef"] as? [String: Any],
                          reference["strength"] as? String == "strong",
                          let nativeId = reference["nativeId"] as? String, !nativeId.isEmpty else { return }
                    matches[driver, default: []].insert(nativeId.lowercased())
                }
            }
            return matches
        }
    }

    /// Discovers compatible `usage-scan-cache-v<N>.json` files (v17+), newest version first.
    static func discoverT3CacheFiles(in directory: String) -> [(version: Int, path: String)] {
        guard let items = try? FileManager.default.contentsOfDirectory(atPath: directory) else { return [] }
        var found: [(version: Int, path: String)] = []
        for name in items {
            let range = NSRange(name.startIndex..<name.endIndex, in: name)
            guard let match = t3CacheVersionRegex.firstMatch(in: name, options: [], range: range),
                  let versionRange = Range(match.range(at: 1), in: name),
                  let version = Int(name[versionRange]),
                  version >= 17 else { continue }
            found.append((version, directory + "/" + name))
        }
        return found.sorted { $0.version > $1.version }
    }

    /// Discovers Antigravity conversation directories with their T3-routing flag.
    static func conversationRoots(geminiHome: String, t3DataHome: String) -> [(root: String, routed: Bool)] {
        var roots: [(String, Bool)] = []
        for name in ["antigravity", "antigravity-cli", "antigravity-ide"] {
            roots.append((geminiHome + "/\(name)/conversations", false))
        }
        let providersRoot = t3DataHome + "/providers/antigravity"
        if let entries = try? FileManager.default.contentsOfDirectory(atPath: providersRoot) {
            let sortedEntries = entries.sorted()
            for child in ["antigravity-acp", "antigravity-cli", "antigravity"] {
                for entry in sortedEntries {
                    let candidate = "\(providersRoot)/\(entry)/\(child)/conversations"
                    var isDir: ObjCBool = false
                    if FileManager.default.fileExists(atPath: candidate, isDirectory: &isDir), isDir.boolValue {
                        roots.append((candidate, true))
                    }
                }
            }
        }
        return roots
    }

    /// Collects local Antigravity sessions and T3 Codex fallback usage natively in Swift.
    public static func collect(
        cache: ScanCache,
        coveredCodexIDs: Set<String>,
        geminiHome: String = Self.geminiHome,
        t3DataHome: String = Self.t3DataHome
    ) -> (buckets: [UsageBucket], issues: [String]) {
        let roots = conversationRoots(geminiHome: geminiHome, t3DataHome: t3DataHome)
        let t3CacheFiles = discoverT3CacheFiles(in: t3DataHome)

        // Stat signature of every file involved; when unchanged, skip cross-DB merge & T3 JSON scan.
        var sigPaths: [String] = [
            t3DataHome + "/statev2.sqlite",
            t3DataHome + "/statev2.sqlite-wal",
        ]
        sigPaths += t3CacheFiles.map(\.path)
        var discoveredDBs: [(root: String, routed: Bool, files: [String])] = []
        var allDBPaths: [String] = []
        for (root, routed) in roots.reversed() {
            guard let items = try? FileManager.default.contentsOfDirectory(atPath: root) else { continue }
            let dbs = items.filter { $0.hasSuffix(".db") }.sorted().map { root + "/" + $0 }
            if !dbs.isEmpty {
                discoveredDBs.append((root, routed, dbs))
                for db in dbs {
                    allDBPaths.append(db)
                    allDBPaths.append(db + "-wal")
                }
            }
        }
        sigPaths += allDBPaths.sorted()
        let t3IDs = t3SessionIDs(dataHome: t3DataHome)
        let memoKey = SessionKey(cache: cache.sessionIdentity, signature: ScanCache.signature(of: sigPaths),
                                 routing: t3IDs, covered: coveredCodexIDs)

        cacheLock.lock()
        if cachedSessionKey == memoKey {
            let hit = cachedSessionResult
            cacheLock.unlock()
            return hit
        }
        cacheLock.unlock()

        let (agyBuckets, agyIssues) = collectAntigravity(
            cache: cache,
            discoveredDBs: discoveredDBs,
            t3AntigravityIDs: t3IDs["antigravity"] ?? []
        )
        let t3CodexBuckets = collectT3CodexCache(
            t3CodexIDs: t3IDs["codex"] ?? [],
            nativeIDs: coveredCodexIDs,
            t3CacheFiles: t3CacheFiles
        )
        let result = (mergeBuckets(agyBuckets + t3CodexBuckets), agyIssues)

        cacheLock.lock()
        cachedSessionKey = agyIssues.isEmpty ? memoKey : nil
        cachedSessionResult = result
        cacheLock.unlock()
        return result
    }

    // MARK: - Antigravity cross-DB union-find deduplication

    private final class AgyGroup {
        var keys: Set<AntigravityRecordKey>
        var counts: TokenCounts
        var seconds: Int64
        var baseSeconds: Int64
        var modelName: String
        var modelID: Int64
        var viaT3: Bool
        var active: Bool = true

        init(counts: TokenCounts, seconds: Int64, baseSeconds: Int64,
             modelName: String, modelID: Int64, viaT3: Bool) {
            self.keys = []
            self.counts = counts
            self.seconds = seconds
            self.baseSeconds = baseSeconds
            self.modelName = modelName
            self.modelID = modelID
            self.viaT3 = viaT3
        }
    }

    private static func minNonZero(_ a: Int64, _ b: Int64) -> Int64 {
        if a > 0 && b > 0 { return min(a, b) }
        return a > 0 ? a : (b > 0 ? b : 0)
    }

    private static func canonicalPath(_ path: String) -> String {
        path.withCString { pointer -> String in
            guard let resolved = realpath(pointer, nil) else { return path }
            defer { free(resolved) }
            return String(cString: resolved)
        }
    }

    private static func collectAntigravity(
        cache: ScanCache,
        discoveredDBs: [(root: String, routed: Bool, files: [String])],
        t3AntigravityIDs: Set<String>
    ) -> (buckets: [UsageBucket], issues: [String]) {
        var visited = Set<String>()
        var identities: [AntigravityRecordKey: AgyGroup] = [:]
        var groups: [AgyGroup] = []
        var modelsByID: [Int64: Set<String>] = [:]
        var unreadable = 0

        for (_, routed, files) in discoveredDBs {
            for path in files {
                let canonical = canonicalPath(path)
                guard visited.insert(canonical).inserted else { continue }
                let sessionName = ((path as NSString).lastPathComponent as NSString).deletingPathExtension.lowercased()
                let viaT3 = routed || t3AntigravityIDs.contains(sessionName)

                let events: [AntigravityDBRecord]
                do {
                    events = try cache.antigravityRecords(for: canonical) {
                        try AntigravityProto.readDatabase(at: path)
                    }
                } catch {
                    unreadable += 1
                    continue
                }

                let hasSteps = events.contains { $0.table == "steps" }
                for record in events {
                    if !record.modelName.isEmpty && record.modelID != 0 {
                        modelsByID[record.modelID, default: []].insert(record.modelName)
                    }
                    if record.keys.count == 1 && hasSteps && record.table == "gen_metadata" {
                        continue
                    }

                    var matchedOrder: [AgyGroup] = []
                    var matchedIDs = Set<ObjectIdentifier>()
                    for key in record.keys {
                        if let existing = identities[key] {
                            let oid = ObjectIdentifier(existing)
                            if matchedIDs.insert(oid).inserted {
                                matchedOrder.append(existing)
                            }
                        }
                    }

                    let group: AgyGroup
                    if let first = matchedOrder.first {
                        group = first
                    } else {
                        group = AgyGroup(
                            counts: record.counts,
                            seconds: record.seconds,
                            baseSeconds: record.baseSeconds,
                            modelName: record.modelName,
                            modelID: record.modelID,
                            viaT3: viaT3
                        )
                        groups.append(group)
                    }

                    for other in matchedOrder.dropFirst() {
                        group.keys.formUnion(other.keys)
                        group.counts = group.counts.maxed(with: other.counts)
                        group.seconds = minNonZero(group.seconds, other.seconds)
                        if group.baseSeconds == 0 { group.baseSeconds = other.baseSeconds }
                        if group.modelName.isEmpty { group.modelName = other.modelName }
                        if group.modelID == 0 { group.modelID = other.modelID }
                        group.viaT3 = group.viaT3 || other.viaT3
                        other.active = false
                    }

                    group.keys.formUnion(record.keys)
                    group.counts = group.counts.maxed(with: record.counts)
                    group.seconds = minNonZero(group.seconds, record.seconds)
                    if group.baseSeconds == 0 { group.baseSeconds = record.baseSeconds }
                    if group.modelName.isEmpty { group.modelName = record.modelName }
                    if group.modelID == 0 { group.modelID = record.modelID }
                    group.viaT3 = group.viaT3 || viaT3

                    for key in group.keys {
                        identities[key] = group
                    }
                }
            }
        }

        cache.pruneAntigravityDBs(keeping: visited)

        var buckets: [UsageBucket] = []
        var undated = 0
        for group in groups where group.active {
            if group.seconds == 0 { undated += 1 }
            let ts = group.seconds != 0 ? group.seconds : group.baseSeconds
            guard let dh = DayFormatter.validDayAndHour(fromUnixSeconds: Double(ts)) else { continue }
            let observed = modelsByID[group.modelID] ?? []
            let model: String
            if !group.modelName.isEmpty {
                model = group.modelName
            } else if observed.count == 1, let only = observed.first {
                model = only
            } else {
                model = "antigravity-model-\(group.modelID)"
            }
            buckets.append(UsageBucket(
                origin: .local,
                cli: .antigravity,
                model: model,
                day: dh.day,
                tokens: group.counts,
                isSidechain: false,
                viaT3: group.viaT3 ? true : nil,
                hour: dh.hour
            ))
        }

        var diagnostics: [String] = []
        if unreadable > 0 {
            diagnostics.append("Antigravity 有 \(unreadable) 个会话数据库无法读取")
        }
        if undated > 0 {
            diagnostics.append("Antigravity 有 \(undated) 笔用量缺少生成时间，可用时按会话开始日归类")
        }
        return (mergeBuckets(buckets), diagnostics)
    }

    // MARK: - T3 Codex cache fallback (dynamic v17+ discovery)

    private struct T3CacheQuality: Comparable {
        var rowCount: Int
        var size: Int64
        var mtime: Double
        var path: String

        static func < (lhs: T3CacheQuality, rhs: T3CacheQuality) -> Bool {
            if lhs.rowCount != rhs.rowCount { return lhs.rowCount < rhs.rowCount }
            if lhs.size != rhs.size { return lhs.size < rhs.size }
            if lhs.mtime != rhs.mtime { return lhs.mtime < rhs.mtime }
            return lhs.path < rhs.path
        }
    }

    private struct T3ParsedRow {
        var timestampMs: Double
        var model: String
        var input: Int
        var cacheRead: Int
        var cacheWrite: Int
        var output: Int
        var requestID: String?
    }

    static func collectT3CodexCache(
        t3CodexIDs: Set<String>,
        nativeIDs: Set<String>,
        t3CacheFiles: [(version: Int, path: String)]
    ) -> [UsageBucket] {
        let missing = t3CodexIDs.subtracting(nativeIDs)
        guard !missing.isEmpty else { return [] }

        var sessions: [Any] = []
        var models: [Any] = []
        var files: [String: Any] = [:]

        for (expectedVersion, path) in t3CacheFiles {
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (obj["version"] as? NSNumber) == NSNumber(value: expectedVersion),
                  let s = obj["sessions"] as? [Any],
                  let m = obj["models"] as? [Any],
                  let f = obj["files"] as? [String: Any] else { continue }
            sessions = s
            models = m
            files = f
            break
        }
        guard !files.isEmpty else { return [] }

        func nonNegativeInt(_ any: Any) -> Int? {
            if isJSONBool(any) { return nil }
            guard let num = any as? NSNumber else { return nil }
            guard !["d", "f"].contains(String(cString: num.objCType)),
                  let value = Int(num.stringValue), value >= 0 else { return nil }
            return value
        }

        var best: [String: (quality: T3CacheQuality, rows: [T3ParsedRow])] = [:]
        var coveredRequests = Set<String>()

        for path in files.keys.sorted() {
            guard let file = files[path] as? [String: Any], file["p"] as? String == "codex" else { continue }
            var perSession: [String: [T3ParsedRow]] = [:]
            let rawRows = ((file["r"] as? [Any]) ?? []) + ((file["t"] as? [Any]) ?? [])
            for item in rawRows {
                guard let row = item as? [Any], row.count >= 12 else { continue }
                guard let modelIdx = nonNegativeInt(row[1]),
                      let sessionIdx = nonNegativeInt(row[2]),
                      let input = nonNegativeInt(row[3]),
                      let cacheRead = nonNegativeInt(row[4]),
                      let cacheWrite = nonNegativeInt(row[5]),
                      let output = nonNegativeInt(row[6]),
                      nonNegativeInt(row[7]) != nil else { continue }
                guard sessionIdx < sessions.count, modelIdx < models.count,
                      input <= Int.max - cacheRead, input + cacheRead <= Int.max - cacheWrite,
                      input + cacheRead + cacheWrite <= Int.max - output else { continue }
                guard let sessionName = sessions[sessionIdx] as? String, let model = models[modelIdx] as? String else { continue }
                let session = sessionName.lowercased()
                let request = (row[8] as? String).flatMap { $0.isEmpty ? nil : $0 }
                if nativeIDs.contains(session), let request {
                    coveredRequests.insert(request)
                }
                if missing.contains(session), !isJSONBool(row[0]), let tsNum = row[0] as? NSNumber {
                    perSession[session, default: []].append(T3ParsedRow(
                        timestampMs: tsNum.doubleValue,
                        model: model,
                        input: input,
                        cacheRead: cacheRead,
                        cacheWrite: cacheWrite,
                        output: output,
                        requestID: request
                    ))
                }
            }

            let fileSize = (file["s"] as? NSNumber)?.int64Value ?? 0
            let fileMtime = (file["m"] as? NSNumber)?.doubleValue ?? 0
            for (session, rows) in perSession {
                let quality = T3CacheQuality(rowCount: rows.count, size: fileSize, mtime: fileMtime, path: path)
                if let existing = best[session] {
                    if quality > existing.quality { best[session] = (quality, rows) }
                } else {
                    best[session] = (quality, rows)
                }
            }
        }

        var unique: [String: UsageBucket] = [:]
        for session in best.keys.sorted() {
            guard let entry = best[session] else { continue }
            for (index, row) in entry.rows.enumerated() {
                if let req = row.requestID, coveredRequests.contains(req) { continue }
                guard let dh = DayFormatter.validDayAndHour(fromUnixSeconds: row.timestampMs / 1000.0) else { continue }
                let counts = TokenCounts(input: row.input, output: row.output,
                                         cacheRead: row.cacheRead, cacheWrite: row.cacheWrite)
                guard counts.total > 0 else { continue }
                let key = row.requestID.map { "req:\($0)" } ?? "pos:\(session):\(index)"
                let bucket = UsageBucket(
                    origin: .local, cli: .codex, model: row.model, day: dh.day,
                    tokens: counts, isSidechain: false, viaT3: true, hour: dh.hour
                )
                if var prev = unique[key] {
                    prev.tokens = prev.tokens.maxed(with: bucket.tokens)
                    unique[key] = prev
                } else {
                    unique[key] = bucket
                }
            }
        }

        return mergeBuckets(Array(unique.values))
    }
}
