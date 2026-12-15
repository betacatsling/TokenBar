import Foundation
import Darwin

/// pi CLI: `$PI_CODING_AGENT_DIR/sessions/**/*.jsonl`.
public struct PiCollector: Collector {
    private static let memo = CollectorMemo<CollectorMemoKey, [UsageBucket]>()

    public let cli: CLIKind = .pi
    public let origin: Origin = .local

    public init() {}

    public var root: String {
        let env = ProcessInfo.processInfo.environment
        return env["PI_CODING_AGENT_DIR"].flatMap { $0.isEmpty ? nil : $0 }
            ?? home + "/.pi/agent"
    }

    public func discoverPaths() -> [String] {
        FSWalk.files(under: root + "/sessions", ext: "jsonl")
    }

    public func collect(cache: ScanCache) -> [UsageBucket] {
        let sessions = root + "/sessions"
        let canonical = FileStatInfo.canonicalPath(sessions)
        let retained = cache.retainedPaths(under: sessions)
            + (canonical == sessions ? [] : cache.retainedPaths(under: canonical))
        let paths = Set(discoverPaths() + retained).sorted()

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

        var seen = Set<String>()
        var buckets: [UsageBucket] = []
        for path in paths {
            for ev in cache.events(for: path, compute: { Self.scanEvents(path: path) }) {
                guard seen.insert(ev.rid).inserted else { continue }
                buckets.append(ev.bucket(origin: origin, cli: .pi))
            }
        }
        let result = mergeBuckets(buckets)
        Self.memo.set(result, for: memoKey)
        return result
    }

    public static func scanEvents(path: String) -> [UsageEventRecord] {
        var events: [UsageEventRecord] = []
        var sessionModel: String?
        var sessionProvider: String?

        LineReader.forEachLine(path: path) { line in
            autoreleasepool {
                if line.containsBytes(Needles.usage) {
                    guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                          let message = obj["message"] as? [String: Any],
                          let usage = message["usage"] as? [String: Any]
                    else { return }

                    let counts = TokenCounts(
                        input: intValue(usage["input"]),
                        output: intValue(usage["output"]),
                        cacheRead: intValue(usage["cacheRead"]),
                        cacheWrite: intValue(usage["cacheWrite"]),
                        cacheWrite1h: intValue(usage["cacheWrite1h"])
                    )
                    guard counts.total > 0 else { return }

                    let model = (message["responseModel"] as? String)
                        ?? (message["modelId"] as? String)
                        ?? (message["model"] as? String)
                        ?? sessionModel
                        ?? "unknown"
                    let tsStr = obj["timestamp"] as? String ?? ""
                    let stamp = DayFormatter.dayAndHour(fromISO: tsStr) ?? DayFormatter.nowDayAndHour()

                    let sig = "\(counts.input)/\(counts.output)/\(counts.cacheRead)/\(counts.cacheWrite)/\(counts.cacheWrite1h)"
                    let rid: String
                    if let r = message["responseId"] as? String, !r.isEmpty {
                        rid = "r:\(r)"
                    } else if let e = obj["id"] as? String, !e.isEmpty {
                        rid = "e:\(e):\(sig)"
                    } else {
                        rid = "s:\(model):\(tsStr):\(sig)"
                    }

                    var event = UsageEventRecord(rid: rid, model: model, day: stamp.day,
                                                 tokens: counts, hour: stamp.hour)
                    event.applyMetadata([message, usage, obj])
                    event.provider = event.provider ?? sessionProvider
                    if let cost = usage["cost"] as? [String: Any],
                       !isJSONBool(cost["total"]),
                       let total = cost["total"] as? NSNumber, total.doubleValue.isFinite, total.doubleValue > 0,
                       [cost["currency"], usage["currency"], message["currency"], obj["currency"]]
                        .compactMap({ $0 as? String }).allSatisfy({ $0.uppercased() == "USD" }) {
                        event.reportedCostUSD = total.doubleValue
                        event.costSource = "client-reported-estimate"
                    }
                    events.append(event)
                } else if line.containsBytes(Needles.modelChange),
                          let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                          let m = obj["modelId"] as? String, !m.isEmpty {
                    sessionModel = m
                    sessionProvider = obj["provider"] as? String
                }
            }
        }

        return events
    }
}
