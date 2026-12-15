import Foundation
import SQLite3

public struct OpenCodeCollector: Collector {
    private static let memo = CollectorMemo<CollectorMemoKey, [UsageBucket]>()

    public let cli: CLIKind = .opencode

    public init() {}

    public var root: String {
        let data = ProcessInfo.processInfo.environment["XDG_DATA_HOME"].flatMap { $0.isEmpty ? nil : $0 }
            ?? home + "/.local/share"
        return URL(fileURLWithPath: data + "/opencode").resolvingSymlinksInPath().path
    }
    public var dbPath: String { root + "/opencode.db" }

    public func discoverPaths() -> [String] {
        let legacy = FSWalk.files(under: root + "/storage/message", ext: "json").map {
            URL(fileURLWithPath: $0).resolvingSymlinksInPath().path
        }
        return legacy + (FileStatInfo.exists(at: dbPath) ? [dbPath] : [])
    }

    public func collect(cache: ScanCache) -> [UsageBucket] {
        let db = dbPath
        let paths = Set(discoverPaths()).union(cache.retainedPaths(under: root)).sorted(by: { a, b in
            if a == db { return b != db }
            if b == db { return false }
            return a < b
        })

        for path in paths {
            let sidecars = path == db ? [path + "-wal", path + "-journal"] : []
            cache.ensureEventsFresh(for: path, sidecars: sidecars) {
                path == db ? try Self.readDatabase(path: path) : Self.scanLegacy(path: path)
            }
        }

        let memoKey = CollectorMemoKey(cacheID: cache.identity, generation: cache.generation,
                                       paths: paths, extra: db)
        if let hit = Self.memo.get(for: memoKey) { return hit }

        var events: [UsageEventRecord] = []
        for path in paths {
            let sidecars = path == db ? [path + "-wal", path + "-journal"] : []
            events += cache.events(for: path, sidecars: sidecars) {
                path == db ? try Self.readDatabase(path: path) : Self.scanLegacy(path: path)
            }
        }
        let result = additionalBuckets(events, cli: cli)
        Self.memo.set(result, for: memoKey)
        return result
    }

    public static func scanLegacy(path: String) -> [UsageEventRecord] {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let event = event(obj, fallbackID: URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent)
        else { return [] }
        return [event]
    }

    public static func scanDatabase(path: String) -> [UsageEventRecord] {
        (try? readDatabase(path: path)) ?? []
    }

    private static func readDatabase(path: String) throws -> [UsageEventRecord] {
        return try SQLiteReader.withReadOnlyDatabase(at: path, busyTimeoutMs: 1000) { db in
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT id, data FROM message ORDER BY id", -1, &stmt, nil) == SQLITE_OK,
                  let stmt else { throw SQLiteReader.ReadError.queryFailed(sqlite3_errcode(db)) }
            defer { sqlite3_finalize(stmt) }
            var events: [UsageEventRecord] = []
            while try SQLiteReader.next(stmt) {
                autoreleasepool {
                    guard let blob = SQLiteReader.columnText(stmt, 1),
                          let data = blob.data(using: .utf8),
                          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
                    let id = SQLiteReader.columnText(stmt, 0)
                    if let event = event(obj, fallbackID: id) { events.append(event) }
                }
            }
            return events
        }
    }

    public static func event(_ obj: [String: Any], fallbackID: String? = nil) -> UsageEventRecord? {
        guard obj["role"] as? String == "assistant",
              let usage = obj["tokens"] as? [String: Any],
              let id = (obj["id"] as? String) ?? fallbackID, !id.isEmpty,
              let time = obj["time"] as? [String: Any],
              !isJSONBool(time["created"]),
              let stamp = (time["created"] as? NSNumber)?.doubleValue, stamp.isFinite, stamp > 0 else { return nil }
        let modelObject = obj["model"] as? [String: Any]
        let model = obj["modelID"] as? String ?? modelObject?["modelID"] as? String ?? "unknown"
        let provider = obj["providerID"] as? String ?? modelObject?["providerID"] as? String
        let cache = usage["cache"] as? [String: Any] ?? [:]
        let input = max(0, intValue(usage["input"]))
        let read = max(0, intValue(cache["read"]))
        let write = max(0, intValue(cache["write"]))
        let oneHour = max(0, intValue(cache["write1h"]))
        var output = max(0, intValue(usage["output"]))
        let total = intValue(usage["total"])
        if total > 0 {
            output = max(0, total - input - read - write - oneHour)
        } else if provider?.lowercased().contains("openai") != true {
            output += max(0, intValue(usage["reasoning"]))
        }
        let counts = TokenCounts(input: input, output: output, cacheRead: read,
                                 cacheWrite: write, cacheWrite1h: oneHour)
        guard counts.total > 0 else { return nil }
        let dayHour = DayFormatter.dayAndHour(fromUnixSeconds: stamp / 1000)
        var event = UsageEventRecord(rid: "opencode:\(id)", model: model,
                                     day: dayHour.day, tokens: counts, hour: dayHour.hour)
        event.provider = provider
        if !isJSONBool(obj["cost"]),
           let cost = (obj["cost"] as? NSNumber)?.doubleValue, cost.isFinite,
           cost > 0 || (cost == 0 && (model.lowercased().hasSuffix("-free") || model.lowercased().hasSuffix(":free"))) {
            event.reportedCostUSD = cost
            event.costSource = "reported"
        }
        return event
    }
}
