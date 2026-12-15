import Foundation

/// Gemini input includes cache hits; thoughts are additional output tokens.
public struct GeminiCollector: Collector {
    private static let memo = CollectorMemo<CollectorMemoKey, [UsageBucket]>()

    public let cli: CLIKind = .gemini

    public init() {}

    public var root: String {
        let configured = ProcessInfo.processInfo.environment["GEMINI_CLI_HOME"].flatMap { $0.isEmpty ? nil : $0 }
            ?? home + "/.gemini"
        return URL(fileURLWithPath: configured).resolvingSymlinksInPath().path
    }

    public func discoverPaths() -> [String] {
        FSWalk.files(under: root + "/tmp", ext: "json").filter {
            URL(fileURLWithPath: $0).lastPathComponent.hasPrefix("session-")
                && URL(fileURLWithPath: $0).deletingLastPathComponent().lastPathComponent == "chats"
        }.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
    }

    public func collect(cache: ScanCache) -> [UsageBucket] {
        let paths = Set(discoverPaths()).union(cache.retainedPaths(under: root + "/tmp")).sorted()
        for path in paths {
            cache.ensureEventsFresh(for: path) { Self.scanEvents(path: path) }
        }
        let memoKey = CollectorMemoKey(cacheID: cache.identity, generation: cache.generation,
                                       paths: paths, extra: "")
        if let hit = Self.memo.get(for: memoKey) { return hit }

        var events: [UsageEventRecord] = []
        for path in paths {
            events += cache.events(for: path) { Self.scanEvents(path: path) }
        }
        let result = additionalBuckets(events, cli: cli)
        Self.memo.set(result, for: memoKey)
        return result
    }

    public static func scanEvents(path: String) -> [UsageEventRecord] {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let messages = obj["messages"] as? [Any] else { return [] }
        let session = obj["sessionId"] as? String ?? URL(fileURLWithPath: path).lastPathComponent
        return messages.enumerated().compactMap { index, message in
            guard let message = message as? [String: Any], message["type"] as? String == "gemini",
                  let usage = message["tokens"] as? [String: Any],
                  let stamp = message["timestamp"] as? String,
                  let dayHour = DayFormatter.dayAndHour(fromISO: stamp) else { return nil }
            let input = max(0, intValue(usage["input"]))
            let cached = min(input, max(0, intValue(usage["cached"])))
            let counts = TokenCounts(input: input - cached,
                                     output: max(0, intValue(usage["output"])) + max(0, intValue(usage["thoughts"])),
                                     cacheRead: cached)
            guard counts.total > 0 else { return nil }
            let id = message["id"] as? String
            let rid = id.flatMap { $0.isEmpty ? nil : $0 }.map {
                UUID(uuidString: $0) != nil ? "gemini:\($0)" : "gemini:\(session):\($0)"
            } ?? "gemini:\(session):\(index):\(stamp)"
            var event = UsageEventRecord(rid: rid, model: message["model"] as? String ?? "unknown",
                                         day: dayHour.day, tokens: counts, hour: dayHour.hour)
            event.provider = "google"
            return event
        }
    }
}
