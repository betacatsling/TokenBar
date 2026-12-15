import Foundation
import SQLite3

/// Devin CLI SQLite session collector (`~/.local/share/devin/cli/sessions.db`).
public struct DevinCollector: Collector {
    public let cli: CLIKind = .devin
    public let origin: Origin = .local

    public init() {}

    public var dbPath: String {
        let env = ProcessInfo.processInfo.environment
        if let xdg = env["XDG_DATA_HOME"], !xdg.isEmpty {
            return xdg + "/devin/cli/sessions.db"
        }
        return home + "/.local/share/devin/cli/sessions.db"
    }

    public func discoverPaths() -> [String] {
        FileStatInfo.exists(at: dbPath) ? [dbPath] : []
    }

    public func collect(cache: ScanCache) -> [UsageBucket] {
        let dbPath = self.dbPath
        return cache.buckets(for: dbPath, sidecars: Self.sidecarPaths(for: dbPath)) { _ in
            try Self.readDatabase(dbPath: dbPath, origin: origin)
        }
    }

    public static func sidecarPaths(for dbPath: String) -> [String] {
        [dbPath + "-wal", dbPath + "-journal"]
    }

    public static func canonicalModel(_ name: String) -> String {
        name.lowercased().hasPrefix("swe-2-") ? "swe-2" : name
    }

    public static func scan(dbPath: String, origin: Origin) -> [UsageBucket] {
        (try? readDatabase(dbPath: dbPath, origin: origin)) ?? []
    }

    private static func readDatabase(dbPath: String, origin: Origin) throws -> [UsageBucket] {
        let sql = """
            SELECT s.model, m.chat_message, m.created_at, m.session_id
            FROM message_nodes m
            JOIN sessions s ON s.id = m.session_id
            ORDER BY m.row_id
            """
        return try SQLiteReader.withReadOnlyDatabase(at: dbPath, busyTimeoutMs: 1000) { db in
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw SQLiteReader.ReadError.queryFailed(sqlite3_errcode(db)) }
            defer { sqlite3_finalize(stmt) }

            var buckets: [UsageBucket] = []
            var seen = Set<String>()

            while try SQLiteReader.next(stmt) {
                autoreleasepool {
                    let sessionModel = SQLiteReader.columnText(stmt, 0) ?? ""
                    guard let json = SQLiteReader.columnText(stmt, 1),
                          let data = json.data(using: .utf8),
                          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                    else { return }

                    guard (obj["role"] as? String ?? "assistant") == "assistant",
                          let metadata = obj["metadata"] as? [String: Any]
                    else { return }

                    let metrics = metadata["metrics"] as? [String: Any]
                    var counts = TokenCounts(
                        input: intValue(metrics?["input_tokens"]),
                        output: intValue(metrics?["output_tokens"]),
                        cacheRead: intValue(metrics?["cache_read_tokens"]),
                        cacheWrite: intValue(metrics?["cache_creation_tokens"]),
                        cacheWrite1h: intValue(metrics?["cache_creation_1h_tokens"])
                    )
                    let numTokens = intValue(metadata["num_tokens"])
                    if counts.total == 0, numTokens > 0 {
                        counts = TokenCounts(output: numTokens)
                    }
                    guard counts.total > 0 else { return }

                    let requestID = (metadata["request_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                    let messageID = (obj["message_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                    if let dedupID = requestID ?? messageID {
                        let session = SQLiteReader.columnText(stmt, 3) ?? ""
                        guard seen.insert("\(session)\u{1}\(dedupID)").inserted else { return }
                    }

                    let served = (metadata["generation_model"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                        ?? (sessionModel.isEmpty || sessionModel == "adaptive" ? "unknown" : sessionModel)
                    let model = Self.canonicalModel(served)

                    let stamp = (metadata["created_at"] as? String)
                        .flatMap { DayFormatter.dayAndHour(fromISO: $0) }
                        ?? DayFormatter.dayAndHour(fromUnixSeconds: sqlite3_column_double(stmt, 2))

                    var event = UsageEventRecord(rid: requestID ?? messageID ?? UUID().uuidString,
                                                 model: model, day: stamp.day, tokens: counts, hour: stamp.hour)
                    event.applyMetadata([metrics ?? [:], metadata])
                    buckets.append(event.bucket(origin: origin, cli: .devin))
                }
            }
            return mergeBuckets(buckets)
        }
    }
}
