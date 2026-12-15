import Foundation
import CryptoKit
import Darwin

/// Scan the CLI and T3 provider homes together so copies and forks share one ledger.
public struct CodexCollector: Collector {
    private static let memo = CollectorMemo<CollectorMemoKey, (buckets: [UsageBucket], coveredIDs: Set<String>)>()

    public let cli: CLIKind = .codex
    public let origin: Origin = .local

    public init() {}

    static var configuredHomes: [String] {
        let env = ProcessInfo.processInfo.environment
        let base = env["CODEX_HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? NSHomeDirectory() + "/.codex"
        var seen = Set<String>()
        return ([base] + SessionUsageCollector.t3CodexHomes()).filter {
            seen.insert(FileStatInfo.canonicalPath($0)).inserted
        }
    }

    static func roots(for homes: [String]) -> [String] {
        homes.flatMap { [$0 + "/sessions", $0 + "/archived_sessions"] }
    }

    public var roots: [String] {
        Self.roots(for: Self.configuredHomes)
    }

    private struct RolloutCandidate {
        var path: String
        var isArchived: Bool
        var mtime: Double
        var size: UInt64
    }

    public struct SessionMeta {
        public var ownId: String
        public var forkedFromId: String?
        public var isSubagent: Bool

        public init(ownId: String, forkedFromId: String?, isSubagent: Bool) {
            self.ownId = ownId
            self.forkedFromId = forkedFromId
            self.isSubagent = isSubagent
        }
    }

    public static func rolloutFiles(roots: [String]) -> [String] {
        var best: [String: RolloutCandidate] = [:]
        for root in roots {
            for path in FSWalk.files(under: root, ext: "jsonl") {
                let name = (path as NSString).lastPathComponent
                guard name.hasPrefix("rollout-") else { continue }
                let st = FileStatInfo.read(at: path)
                let candidate = RolloutCandidate(
                    path: path,
                    isArchived: (root as NSString).lastPathComponent == "archived_sessions",
                    mtime: st?.mtime ?? 0,
                    size: st?.size ?? 0
                )
                if let existing = best[name] {
                    let better = candidate.mtime > existing.mtime
                        || (candidate.mtime == existing.mtime
                            && (candidate.size > existing.size
                                || (candidate.size == existing.size && !candidate.isArchived)))
                    if better { best[name] = candidate }
                } else {
                    best[name] = candidate
                }
            }
        }
        return best.keys.sorted().compactMap { best[$0]?.path }
    }

    public func discoverPaths() -> [String] {
        Self.rolloutFiles(roots: roots)
    }

    public func collect(cache: ScanCache) -> [UsageBucket] {
        collectSessions(cache: cache, t3IDs: SessionUsageCollector.t3CodexIDs()).buckets
    }

    public func collectSessions(cache: ScanCache, t3IDs: Set<String>) -> (buckets: [UsageBucket], coveredIDs: Set<String>) {
        let roots = self.roots
        let live = Self.rolloutFiles(roots: roots)
        var names = Set(live.map { ($0 as NSString).lastPathComponent })
        var paths = live
        for root in roots {
            let canonical = FileStatInfo.canonicalPath(root)
            for path in cache.retainedPaths(under: root) + (canonical == root ? [] : cache.retainedPaths(under: canonical)) {
                if names.insert((path as NSString).lastPathComponent).inserted { paths.append(path) }
            }
        }

        // Fast idle check: verify every path is an unchanged cache hit before doing any file opens or merging.
        var allUnchanged = true
        var unchangedStates: [String: CodexScanState] = [:]
        unchangedStates.reserveCapacity(paths.count)
        for path in paths {
            if let st = cache.cachedCodexStateIfUnchanged(for: path) {
                unchangedStates[path] = st
            } else {
                allUnchanged = false
            }
        }

        let memoExtra = "\(origin.rawValue)|live:\(live.count)|t3:\(t3IDs.sorted().joined(separator: ","))"
        if allUnchanged {
            let key = CollectorMemoKey(cacheID: cache.identity, generation: cache.generation,
                                       paths: paths, extra: memoExtra)
            if let hit = Self.memo.get(for: key) {
                return hit
            }
        }

        var out: [UsageBucket] = []
        var coveredIDs: Set<String> = []
        // Rank live logs by modification time, then size. If all copies have
        // disappeared, prefer the largest retained log for the same native ID.
        typealias Candidate = (mtime: Int64, size: UInt64, path: String)
        var winners: [String: Candidate] = [:]
        var superseded = Set<String>()
        var histories: [String: Set<String>] = [:]
        var outcomes: [String: ResumableOutcome] = [:]
        var metas: [String: SessionMeta] = [:]

        // Pass 1: index every parent's replay identities without re-opening unchanged files.
        for path in paths {
            let retained = unchangedStates[path] ?? cache.retainedState(for: path)
            let meta: SessionMeta?
            if let cached = unchangedStates[path], cached.sawSessionMeta {
                meta = SessionMeta(ownId: cached.sessionId, forkedFromId: cached.forkedFromId, isSubagent: cached.isSubagent)
            } else {
                meta = Self.probeMeta(path: path) ?? retained.map {
                    SessionMeta(ownId: $0.sessionId, forkedFromId: $0.forkedFromId, isSubagent: $0.isSubagent)
                }
            }
            metas[path] = meta
            if let id = meta?.ownId.lowercased(), !id.isEmpty {
                let stat = FileStatInfo.read(at: path)
                let candidate: Candidate = (stat?.mtimeNs ?? .min, stat?.size ?? cache.retainedFileSize(for: path), path)
                if let previous = winners[id] {
                    if candidate > previous {
                        superseded.insert(previous.path)
                    } else {
                        superseded.insert(path)
                        continue
                    }
                }
                winners[id] = candidate
            }
        }
        for path in paths where !superseded.contains(path) {
            let retained = unchangedStates[path] ?? cache.retainedState(for: path)
            let meta = metas[path]
            let isFork = meta?.forkedFromId != nil && meta?.isSubagent == false
            let depHash = isFork ? retained?.parentDependencyHash : nil
            let outcome = cache.resumable(for: path, dependencyHash: depHash) { point in
                Self.scan(path: path, origin: origin, resume: point,
                          dependencyHash: depHash,
                          replayIdentities: isFork ? (retained?.replaySourceIdentities ?? []) : nil)
            }
            outcomes[path] = outcome
            if let state = outcome.state, !state.sessionId.isEmpty {
                histories[state.sessionId.lowercased(), default: []].formUnion(state.replayIdentities)
            }
        }

        // Pass 2: evaluate forks against parent replay identities using a clean SHA-256 hex key.
        for path in paths where !superseded.contains(path) {
            let rows: [UsageBucket]
            if let meta = metas[path], !meta.isSubagent, let parent = meta.forkedFromId,
               FileStatInfo.exists(at: path) {
                let identities = histories[parent.lowercased()] ?? []
                let depHash = Self.dependencyDigest(for: identities)
                let outcome = cache.resumable(for: path, dependencyHash: depHash) { point in
                    Self.scan(path: path, origin: origin, resume: point,
                              dependencyHash: depHash, replayIdentities: identities)
                }
                rows = outcome.buckets
            } else {
                rows = outcomes[path]?.buckets ?? []
            }
            let id = (outcomes[path]?.state?.sessionId ?? metas[path]?.ownId ?? "").lowercased()
            if !id.isEmpty, !rows.isEmpty { coveredIDs.insert(id) }
            out += t3IDs.contains(id) ? rows.map { row in
                var result = row
                result.viaT3 = true
                return result
            } : rows
        }

        let result = (mergeBuckets(out), coveredIDs)
        let finalKey = CollectorMemoKey(cacheID: cache.identity, generation: cache.generation,
                                        paths: paths, extra: memoExtra)
        Self.memo.set(result, for: finalKey)
        return result
    }

    static func dependencyDigest(for identities: Set<String>) -> String {
        let joined = identities.sorted().joined(separator: "\n")
        return SHA256.hash(data: Data(joined.utf8)).hexString
    }

    public static func probeMeta(path: String) -> SessionMeta? {
        var found: SessionMeta?
        var read = 0
        LineReader.forEachLineWhile(path: path) { line in
            read += line.count + 1
            if line.containsBytes(Needles.sessionMeta),
               let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
               obj["type"] as? String == "session_meta",
               let payload = obj["payload"] as? [String: Any] {
                found = sessionMeta(from: payload)
                return false
            }
            return read < (256 << 10)
        }
        return found
    }

    public static func sessionMeta(from payload: [String: Any]) -> SessionMeta {
        let source = payload["source"] as? [String: Any]
        let subagent = source?["subagent"] as? [String: Any]
        let spawn = subagent?["thread_spawn"] as? [String: Any]
        let threadSource = payload["thread_source"] as? String
        return SessionMeta(
            ownId: (payload["id"] as? String) ?? (payload["session_id"] as? String) ?? "",
            forkedFromId: (payload["forked_from_id"] as? String)
                ?? (spawn?["parent_thread_id"] as? String),
            isSubagent: subagent != nil
                || threadSource == "subagent" || threadSource == "guardian_review"
        )
    }

    public static func scan(path: String, origin: Origin, resume: ResumePoint,
                            baseline: CodexUsageVec? = nil,
                            dependencyHash: String? = nil,
                            replayIdentities: Set<String>? = nil) -> ResumedBuckets? {
        let resumeOK = resume.startOffset == 0
            || (resume.state != nil
                && (resume.state!.baselineUsed ?? .zero) == (baseline ?? .zero)
                && resume.state!.parentDependencyHash == dependencyHash)
        var state: CodexScanState
        if resumeOK, let resumed = resume.state, resume.startOffset > 0 {
            state = resumed
        } else {
            state = CodexScanState()
            if replayIdentities != nil {
                state.parentDependencyHash = dependencyHash
            } else {
                state.applyBaseline(baseline)
                state.parentDependencyHash = dependencyHash
            }
        }
        state.replaySourceIdentities = replayIdentities ?? []
        let startOffset = resumeOK ? resume.startOffset : 0
        var acc: [BucketKey: TokenCounts] = [:]

        func handle(_ line: Data) {
            guard line.containsAnyBytes(Needles.codexRelevant) else { return }
            autoreleasepool {
                guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                      let payload = obj["payload"] as? [String: Any] else { return }
                reduce(obj: obj, payload: payload, state: &state, origin: origin, acc: &acc, replayIdentities: replayIdentities ?? [])
            }
        }

        guard let result = LineScanner.scan(path: path, from: startOffset, handle) else {
            return nil
        }

        if let tail = result.tail, !tail.isEmpty,
           tail.containsAnyBytes(Needles.codexRelevant) {
            var tailState = state
            var tailAcc: [BucketKey: TokenCounts] = [:]
            autoreleasepool {
                guard let obj = try? JSONSerialization.jsonObject(with: tail) as? [String: Any],
                      let payload = obj["payload"] as? [String: Any] else { return }
                reduce(obj: obj, payload: payload, state: &tailState, origin: origin, acc: &tailAcc, replayIdentities: replayIdentities ?? [])
            }
            let tailBuckets = tailAcc.map { bucket($0.key, $0.value) }
            let guardInfo = ScanCache.guardWindow(for: path, endingAt: result.resumeOffset)
            return ResumedBuckets(
                buckets: acc.map { bucket($0.key, $0.value) },
                tailBuckets: tailBuckets,
                position: ScanPosition(resumeOffset: result.resumeOffset,
                                       guardLength: guardInfo.length,
                                       guardHash: guardInfo.hash),
                state: state
            )
        }

        let guardInfo = ScanCache.guardWindow(for: path, endingAt: result.resumeOffset)
        return ResumedBuckets(
            buckets: acc.map { bucket($0.key, $0.value) },
            tailBuckets: [],
            position: ScanPosition(resumeOffset: result.resumeOffset,
                                   guardLength: guardInfo.length,
                                   guardHash: guardInfo.hash),
            state: state
        )
    }

    private static func reduce(obj: [String: Any],
                               payload: [String: Any],
                               state: inout CodexScanState,
                               origin: Origin,
                               acc: inout [BucketKey: TokenCounts],
                               replayIdentities: Set<String> = []) {
        switch obj["type"] as? String {
        case "session_meta":
            guard !state.sawSessionMeta else { return }
            state.sawSessionMeta = true
            let meta = sessionMeta(from: payload)
            state.sessionId = meta.ownId
            state.forkedFromId = meta.forkedFromId
            state.isSubagent = meta.isSubagent
            applyMetadata(payload, state: &state)
            return

        case "turn_context":
            state.pendingModernUsage = nil
            state.pendingModernTimestamp = nil
            state.pendingModernResponseID = nil
            if let model = payload["model"] as? String, !model.isEmpty { state.model = model }
            state.serviceTier = nil
            state.speed = nil
            applyMetadata(payload, state: &state)
            return

        default:
            break
        }

        let info: [String: Any]
        let delta: CodexUsageVec
        if obj["type"] as? String == "token_usage_record" {
            info = payload
            guard let usage = usageVec(payload["usage"]), usage.total > 0,
                  let responseID = payload["response_id"] as? String,
                  !responseID.isEmpty else { return }
            guard state.modernResponseIDs.insert(responseID).inserted else { return }
            let identity = "response:" + responseID
            state.replayIdentities.insert(identity)
            let threadTotal = usageVec(payload["thread_token_usage"])
            state.pendingModernAdvance = threadTotal?.advanced(from: state.modernThreadTotal ?? .zero, by: usage) == true
            state.modernThreadTotal = threadTotal
            state.pendingModernUsage = usage
            state.pendingModernTimestamp = eventTime(obj)
            state.pendingModernResponseID = responseID
            if state.legacyResponseIDs.contains(responseID) { return }
            if replayIdentities.contains(identity) { return }
            if let thread = payload["thread_id"] as? String,
               !state.sessionId.isEmpty, thread != state.sessionId { return }
            delta = usage.clamped()
        } else {
            guard payload["type"] as? String == "token_count",
                  let legacy = payload["info"] as? [String: Any] else { return }
            info = legacy
            let reportedTotal = usageVec(info["total_token_usage"])
            var total = reportedTotal
            let last = usageVec(info["last_token_usage"])
            if total == nil, let l = last, l.total > 0 {
                total = state.peak + l
            }
            guard let t = total else { return }
            let response = (payload["response_id"] as? String) ?? (info["response_id"] as? String)
            if let response, !response.isEmpty { state.replayIdentities.insert("response:" + response) }
            if let response, !response.isEmpty,
               !state.legacyResponseIDs.insert(response).inserted { return }
            let identity = legacyIdentity(obj: obj, total: reportedTotal, last: last)
            if let identity, !state.replayIdentities.insert(identity).inserted { return }
            let priorPeak = state.peak
            let legacyDelta = CodexLineage.advance(&state, total: t, last: last)
            if let response, state.modernResponseIDs.contains(response) { return }
            if let response, replayIdentities.contains("response:" + response) { return }
            let correlated: Bool
            if let response {
                correlated = response == state.pendingModernResponseID
            } else if let last, state.pendingModernAdvance,
                      reportedTotal?.advanced(from: priorPeak, by: last) == true {
                // A delayed legacy mirror can arrive seconds later. Both streams
                // must independently advance by the exact same usage vector.
                correlated = true
            } else if let now = eventTime(obj), let then = state.pendingModernTimestamp {
                correlated = now >= then && now - then <= 2
            } else { correlated = false }
            if let pending = state.pendingModernUsage, last == pending, correlated {
                state.pendingModernUsage = nil
                return
            }
            if let last, last.total > 0 { state.pendingModernUsage = nil }
            if let identity, replayIdentities.contains(identity) { return }
            guard let d = legacyDelta else { return }
            delta = d
        }

        let counts = TokenCounts(
            input: delta.input - delta.cached,
            output: delta.output,
            cacheRead: delta.cached,
            cacheWrite: 0
        )
        guard counts.total > 0 else { return }

        let model = (payload["model"] as? String)
            ?? (info["model"] as? String)
            ?? (info["model_name"] as? String)
            ?? (state.model.isEmpty ? "unknown" : state.model)

        let stamp = DayFormatter.dayAndHour(fromISO: obj["timestamp"] as? String ?? "")
            ?? DayFormatter.nowDayAndHour()
        let key = BucketKey(origin: origin, cli: .codex, model: model,
                            day: stamp.day,
                            isSidechain: false,
                            provider: metadataString([payload, info], ["model_provider", "provider"]) ?? state.provider,
                            pricingTier: metadataString([payload, info], ["pricing_tier", "pricingTier"]) ?? state.pricingTier,
                            serviceTier: metadataString([payload, info, payload["usage"] as? [String: Any] ?? [:]], ["service_tier", "serviceTier"]) ?? state.serviceTier,
                            speed: metadataString([payload, info], ["speed"]) ?? state.speed,
                            inferenceGeo: metadataString([payload, info], ["inference_geo", "inferenceGeo"]) ?? state.inferenceGeo,
                            hour: stamp.hour)
        acc[key, default: .zero] += counts
    }

    public static func usageVec(_ raw: Any?) -> CodexUsageVec? {
        guard let u = raw as? [String: Any] else { return nil }
        if u["input_tokens"] != nil || u["output_tokens"] != nil {
            return CodexUsageVec(
                input: intValue(u["input_tokens"]),
                cached: max(intValue(u["cached_input_tokens"]),
                            intValue(u["cache_read_input_tokens"])),
                output: intValue(u["output_tokens"]),
                reasoning: intValue(u["reasoning_output_tokens"]))
        }
        if u["total_tokens"] != nil {
            return CodexUsageVec(input: intValue(u["total_tokens"]))
        }
        return nil
    }

    private static func eventTime(_ obj: [String: Any]) -> Double? {
        guard let timestamp = obj["timestamp"] as? String else { return nil }
        return ISO8601Parser.date(from: timestamp)?.timeIntervalSince1970
    }

    private static func metadataString(_ sources: [[String: Any]], _ keys: [String]) -> String? {
        for source in sources {
            for key in keys {
                if let value = source[key] as? String, !value.isEmpty { return value }
            }
        }
        return nil
    }

    private static func applyMetadata(_ payload: [String: Any], state: inout CodexScanState) {
        state.provider = metadataString([payload], ["model_provider", "provider"]) ?? state.provider
        state.pricingTier = metadataString([payload], ["pricing_tier", "pricingTier"]) ?? state.pricingTier
        state.serviceTier = metadataString([payload], ["service_tier", "serviceTier"]) ?? state.serviceTier
        state.speed = metadataString([payload], ["speed"]) ?? state.speed
        state.inferenceGeo = metadataString([payload], ["inference_geo", "inferenceGeo"]) ?? state.inferenceGeo
    }

    private static func bucket(_ key: BucketKey, _ counts: TokenCounts) -> UsageBucket {
        UsageBucket(origin: key.origin, cli: .codex, model: key.model, day: key.day,
                    tokens: counts, isSidechain: key.isSidechain, provider: key.provider,
                    pricingTier: key.pricingTier, serviceTier: key.serviceTier,
                    speed: key.speed, inferenceGeo: key.inferenceGeo, hour: key.hour)
    }

    public static func legacyIdentity(obj: [String: Any], total: CodexUsageVec?,
                                      last: CodexUsageVec?) -> String? {
        guard let timestamp = obj["timestamp"] as? String, !timestamp.isEmpty else { return nil }
        func vec(_ v: CodexUsageVec) -> String { "\(v.input),\(v.cached),\(v.output),\(v.reasoning)" }
        let payload = obj["payload"] as? [String: Any] ?? [:]
        let info = payload["info"] as? [String: Any] ?? [:]
        let response = metadataString([payload, info], ["response_id"]) ?? ""
        return "legacy:" + timestamp + ":" + (total.map(vec) ?? "nil") + ":" + (last.map(vec) ?? "nil") + ":" + response
    }
}
