import Foundation
import CryptoKit

public struct MagpieScanDiagnostics: Codable, Equatable {
    public var ambiguousMirrors: Int = 0
    public var joinedMirrors: Int = 0
    public var malformedRecords: Int = 0
    public var duplicateRecords: Int = 0
    public var standaloneCalls: Int = 0

    public init(ambiguousMirrors: Int = 0, joinedMirrors: Int = 0,
                malformedRecords: Int = 0, duplicateRecords: Int = 0,
                standaloneCalls: Int = 0) {
        self.ambiguousMirrors = ambiguousMirrors
        self.joinedMirrors = joinedMirrors
        self.malformedRecords = malformedRecords
        self.duplicateRecords = duplicateRecords
        self.standaloneCalls = standaloneCalls
    }
}

public struct MagpieScanResult {
    public var events: [UsageEventRecord]
    public var diagnostics: MagpieScanDiagnostics

    public init(events: [UsageEventRecord], diagnostics: MagpieScanDiagnostics) {
        self.events = events
        self.diagnostics = diagnostics
    }
}

/// Gateway logs are mirrors by default. Only explicit `agent=magpie` classifier
/// calls are counted standalone.
public struct MagpieCollector: Collector {
    private static let diagLock = NSLock()
    private static var diagCacheKey: String?
    private static var diagCacheValue = MagpieScanDiagnostics()
    private static let memo = CollectorMemo<CollectorMemoKey, [UsageBucket]>()

    public let cli: CLIKind = .magpie

    public init() {}

    public var root: String {
        let configured = ProcessInfo.processInfo.environment["MAGPIE_CONFIG_DIR"].flatMap { $0.isEmpty ? nil : $0 }
            ?? home + "/.config/magpie"
        return URL(fileURLWithPath: configured).resolvingSymlinksInPath().path
    }
    public var path: String { root + "/usage.jsonl" }

    public func discoverPaths() -> [String] {
        FileStatInfo.exists(at: path) ? [path] : []
    }

    public func collect(cache: ScanCache) -> [UsageBucket] { collect(cache: cache, excluding: []) }

    public func scanDiagnostics(cache: ScanCache? = nil, excluding: Set<String> = []) -> MagpieScanDiagnostics {
        let key = ScanCache.signature(of: [path]) + "|" + excluding.sorted().joined(separator: ",")
        Self.diagLock.lock()
        if Self.diagCacheKey == key {
            let hit = Self.diagCacheValue
            Self.diagLock.unlock()
            if excluding.isEmpty { cache?.storeMagpieDiagnostics(hit, for: path) }
            return hit
        }
        Self.diagLock.unlock()

        if excluding.isEmpty, let cached = cache?.cachedMagpieDiagnosticsIfUnchanged(for: path) {
            Self.diagLock.lock()
            Self.diagCacheKey = key
            Self.diagCacheValue = cached
            Self.diagLock.unlock()
            return cached
        }

        let stats = Self.scan(path: path, excluding: excluding).diagnostics
        if excluding.isEmpty {
            cache?.storeMagpieDiagnostics(stats, for: path)
        }
        Self.diagLock.lock()
        Self.diagCacheKey = key
        Self.diagCacheValue = stats
        Self.diagLock.unlock()
        return stats
    }

    public func collect(cache: ScanCache, excluding: Set<String>) -> [UsageBucket] {
        let paths = Set(discoverPaths()).union(cache.retainedPaths(under: root)).sorted()
        for file in paths {
            cache.ensureEventsFresh(for: file) { Self.scanEvents(path: file) }
        }

        let exclKey = excluding.sorted().joined(separator: ",")
        let memoKey = CollectorMemoKey(cacheID: cache.identity, generation: cache.generation,
                                       paths: paths, extra: exclKey)
        if let hit = Self.memo.get(for: memoKey) { return hit }

        var events: [UsageEventRecord] = []
        for file in paths {
            events += cache.events(for: file) { Self.scanEvents(path: file) }
        }
        let filtered = events.filter { event in
            let identities = event.rid.dropFirst("magpie:".count).split(separator: "\u{1}")
            return !identities.contains { Self.matches(String($0), excluding: excluding) }
        }
        let result = additionalBuckets(filtered, cli: cli)
        Self.memo.set(result, for: memoKey)
        return result
    }

    public static func matches(_ id: String, excluding: Set<String>) -> Bool {
        excluding.contains(id) || excluding.contains("r:" + id)
            || excluding.contains("request:" + id) || excluding.contains("response:" + id)
            || excluding.contains("magpie:" + id)
    }

    public static func scanEvents(path: String) -> [UsageEventRecord] {
        let result = scan(path: path)
        let key = ScanCache.signature(of: [path]) + "|"
        diagLock.lock()
        diagCacheKey = key
        diagCacheValue = result.diagnostics
        diagLock.unlock()
        return result.events
    }

    public static func scan(path: String, excluding: Set<String> = []) -> MagpieScanResult {
        var events: [UsageEventRecord] = []
        var stats = MagpieScanDiagnostics()
        var seen = Set<String>()
        LineReader.forEachLine(path: path) { line in
            autoreleasepool {
                guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else {
                    stats.malformedRecords += 1
                    return
                }
                let ids = ["response_id", "responseId", "request_id", "requestId"]
                    .compactMap { obj[$0] as? String }.filter { !$0.isEmpty }
                let agent = (obj["agent"] as? String ?? "").lowercased()
                if ids.contains(where: { matches($0, excluding: excluding) }) {
                    stats.joinedMirrors += 1
                    return
                }
                guard agent == "magpie",
                      let stamp = obj["t"] as? String, let dayHour = DayFormatter.dayAndHour(fromISO: stamp),
                      let model = (obj["served"] as? String) ?? (obj["model"] as? String), !model.isEmpty,
                      let provider = obj["provider"] as? String, !provider.isEmpty else {
                    stats.ambiguousMirrors += 1
                    return
                }
                let id: String
                if let first = ids.first {
                    id = first
                } else {
                    guard let canonical = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) else { return }
                    id = "fingerprint:" + SHA256.hash(data: canonical).hexString
                }
                guard seen.insert(id).inserted else { stats.duplicateRecords += 1; return }
                let counts = TokenCounts(input: max(0, intValue(obj["in"])), output: max(0, intValue(obj["out"])),
                                         cacheRead: max(0, intValue(obj["cache_read"])),
                                         cacheWrite: max(0, intValue(obj["cache_write"])),
                                         cacheWrite1h: max(0, intValue(obj["cache_write_1h"])))
                guard counts.total > 0 else { return }
                var event = UsageEventRecord(rid: "magpie:" + ([id] + ids.dropFirst()).joined(separator: "\u{1}"),
                                             model: model, day: dayHour.day, tokens: counts, hour: dayHour.hour)
                event.provider = provider
                events.append(event)
                stats.standaloneCalls += 1
            }
        }
        return MagpieScanResult(events: events, diagnostics: stats)
    }
}
