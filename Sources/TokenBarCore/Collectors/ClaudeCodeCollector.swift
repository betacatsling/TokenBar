import Foundation
import Darwin

/// Claude Code: `$CLAUDE_CONFIG_DIR/projects/**/*.jsonl`
/// (`$CLAUDE_CONFIG_DIR` defaults to `~/.claude`).
public struct ClaudeCodeCollector: Collector {
    private static let memo = CollectorMemo<CollectorMemoKey, [UsageBucket]>()

    public let cli: CLIKind = .claudeCode
    public let origin: Origin = .local

    public init() {}

    public var root: String {
        let env = ProcessInfo.processInfo.environment
        let base = env["CLAUDE_CONFIG_DIR"].flatMap { $0.isEmpty ? nil : $0 }
            ?? home + "/.claude"
        return base + "/projects"
    }

    public func discoverPaths() -> [String] {
        FSWalk.files(under: root, ext: "jsonl").filter { !Self.isWorkflowJournal($0) }
    }

    /// `.../<session>/subagents/**/journal.jsonl` — orchestration metadata,
    /// not a message transcript.
    public static func isWorkflowJournal(_ path: String) -> Bool {
        guard path.hasSuffix("/journal.jsonl") || path == "journal.jsonl" else { return false }
        var component = (path as NSString).deletingLastPathComponent
        while component.count > 1 {
            if (component as NSString).lastPathComponent == "subagents" { return true }
            component = (component as NSString).deletingLastPathComponent
        }
        return false
    }

    public func collect(cache: ScanCache) -> [UsageBucket] {
        let root = self.root
        let canonical = FileStatInfo.canonicalPath(root)
        let retained = cache.retainedPaths(under: root) + (canonical == root ? [] : cache.retainedPaths(under: canonical))
        let paths = Set(discoverPaths() + retained).filter { !Self.isWorkflowJournal($0) }.sorted()

        // Fast-path stat check: parse only changed files without copying cached event arrays.
        for path in paths {
            cache.ensureEventsFresh(for: path) { Self.scanEvents(path: path) }
        }

        let memoKey = CollectorMemoKey(
            cacheID: cache.identity,
            generation: cache.generation,
            paths: paths,
            extra: origin.rawValue
        )
        if let hit = Self.memo.get(for: memoKey) {
            return hit
        }

        var best: [String: UsageEventRecord] = [:]
        for path in paths {
            for ev in cache.events(for: path, compute: { Self.scanEvents(path: path) }) {
                if let existing = best[ev.rid] {
                    best[ev.rid] = existing.mergingSnapshot(with: ev)
                } else {
                    best[ev.rid] = ev
                }
            }
        }
        let result = mergeBuckets(best.values.map { $0.bucket(origin: origin, cli: .claudeCode) })
        Self.memo.set(result, for: memoKey)
        return result
    }

    public static func scanEvents(path: String) -> [UsageEventRecord] {
        var best: [String: UsageEventRecord] = [:]
        var order: [String] = []

        LineReader.forEachLine(path: path) { line in
            guard line.containsBytes(Needles.usage) else { return }
            autoreleasepool {
                guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                      obj["type"] as? String == "assistant",
                      let message = obj["message"] as? [String: Any],
                      let usage = message["usage"] as? [String: Any]
                else { return }

                let creation = usage["cache_creation"] as? [String: Any]
                let write1h = intValue(creation?["ephemeral_1h_input_tokens"] ?? usage["cache_creation_1h_input_tokens"])
                let counts = TokenCounts(
                    input: intValue(usage["input_tokens"]),
                    output: intValue(usage["output_tokens"]),
                    cacheRead: intValue(usage["cache_read_input_tokens"]),
                    cacheWrite: creation?["ephemeral_5m_input_tokens"] != nil
                        ? intValue(creation?["ephemeral_5m_input_tokens"])
                        : max(0, intValue(usage["cache_creation_input_tokens"]) - write1h),
                    cacheWrite1h: write1h
                )
                guard counts.total > 0 else { return }

                let model = (message["model"] as? String) ?? "unknown"
                guard model != "<synthetic>" else { return }

                let stamp = (obj["timestamp"] as? String).flatMap(DayFormatter.dayAndHour(fromISO:))
                    ?? DayFormatter.nowDayAndHour()
                let sidechain = (obj["isSidechain"] as? Bool) ?? false

                let key: String
                if let mid = message["id"] as? String {
                    if let rid = obj["requestId"] as? String, !rid.isEmpty {
                        key = "\(mid):\(rid)"
                    } else {
                        key = "message:\(mid)"
                    }
                } else {
                    key = "uuid:\((obj["uuid"] as? String) ?? UUID().uuidString)"
                }

                var event = UsageEventRecord(rid: key, model: model, day: stamp.day,
                                             isSidechain: sidechain, tokens: counts, hour: stamp.hour)
                event.applyMetadata([usage, message, obj])
                if let existing = best[key] {
                    best[key] = existing.mergingSnapshot(with: event)
                } else {
                    order.append(key)
                    best[key] = event
                }
            }
        }

        return order.compactMap { best[$0] }
    }
}
