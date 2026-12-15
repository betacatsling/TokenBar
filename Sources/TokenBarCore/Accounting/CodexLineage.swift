import Foundation

/// The four cumulative counters Codex reports per `token_count` event.
///
/// `cached` is a subset of `input` and `reasoning` a subset of `output`, so the
/// session-cumulative scalar is `input + output` — never the field sum.
public struct CodexUsageVec: Codable, Hashable {
    public var input: Int = 0
    public var cached: Int = 0
    public var output: Int = 0
    public var reasoning: Int = 0

    public init(input: Int = 0, cached: Int = 0, output: Int = 0, reasoning: Int = 0) {
        self.input = input; self.cached = cached; self.output = output; self.reasoning = reasoning
    }

    public static let zero = CodexUsageVec()

    /// Cumulative scalar: input + output. The subsets must not be added again.
    public var total: Int { input + output }

    public func componentMax(_ o: CodexUsageVec) -> CodexUsageVec {
        CodexUsageVec(input: max(input, o.input), cached: max(cached, o.cached),
                      output: max(output, o.output), reasoning: max(reasoning, o.reasoning))
    }

    public static func + (a: CodexUsageVec, b: CodexUsageVec) -> CodexUsageVec {
        CodexUsageVec(input: a.input + b.input, cached: a.cached + b.cached,
                      output: a.output + b.output, reasoning: a.reasoning + b.reasoning)
    }

    public static func - (a: CodexUsageVec, b: CodexUsageVec) -> CodexUsageVec {
        CodexUsageVec(input: a.input - b.input, cached: a.cached - b.cached,
                      output: a.output - b.output, reasoning: a.reasoning - b.reasoning)
    }

    /// Compare the complete increment, independent of either stream's offset.
    public func advanced(from prior: CodexUsageVec, by usage: CodexUsageVec) -> Bool {
        guard prior != .zero, prior == prior.clamped(), self == clamped() else { return false }
        return self - prior == usage
    }

    /// Clamp negative components to 0 and subsets to their parents.
    public func clamped() -> CodexUsageVec {
        let i = max(0, input), o = max(0, output)
        return CodexUsageVec(input: i, cached: min(max(0, cached), i),
                             output: o, reasoning: min(max(0, reasoning), o))
    }

    /// Bound `total` to `cap` by trimming billable components (input first, then output).
    public func bounded(to cap: Int) -> CodexUsageVec {
        if self != clamped() { return clamped().bounded(to: max(0, cap)) }
        guard total > cap else { return self }
        var d = self
        var excess = total - cap
        let i = min(excess, d.input)
        d.input -= i
        d.cached = min(d.cached, d.input)
        excess -= i
        if excess > 0 {
            let o = min(excess, d.output)
            d.output -= o
            d.reasoning = min(d.reasoning, d.output)
        }
        return d
    }
}

/// Rolling state carried across lines — and across resumable scans — of one
/// Codex rollout.
public struct CodexScanState: Codable, Hashable {
    public var model: String = ""
    public var provider: String? = nil
    public var pricingTier: String? = nil
    public var serviceTier: String? = nil
    public var speed: String? = nil
    public var inferenceGeo: String? = nil

    public var sawSessionMeta: Bool = false
    public var sessionId: String = ""
    public var forkedFromId: String? = nil
    public var isSubagent: Bool = false

    public var modernResponseIDs: Set<String> = []
    public var legacyResponseIDs: Set<String> = []
    public var pendingModernUsage: CodexUsageVec? = nil
    public var modernThreadTotal: CodexUsageVec? = nil
    public var pendingModernAdvance: Bool = false
    public var pendingModernTimestamp: Double? = nil
    public var pendingModernResponseID: String? = nil

    public var replayIdentities: Set<String> = []
    public var replaySourceIdentities: Set<String> = []

    public var peak: CodexUsageVec = .zero
    public var peakTotal: Int = 0
    public var prevTotal: Int? = nil
    public var maxTotal: CodexUsageVec = .zero

    /// Explicit cumulative snapshot boundary (used only when priming watermarks directly).
    public var baselineUsed: CodexUsageVec? = nil

    /// Typed SHA-256 hex digest of the parent replay-identity set used to compute
    /// a forked rollout's cached result (replaces the old `CodexUsageVec` hash-packing hack).
    public var parentDependencyHash: String? = nil

    /// Prime watermarks only at an explicitly known snapshot boundary.
    public mutating func applyBaseline(_ baseline: CodexUsageVec?) {
        guard let baseline, baseline.total > 0 else { baselineUsed = nil; return }
        baselineUsed = baseline
        peak = baseline
        peakTotal = baseline.total
        maxTotal = baseline
    }

    enum CodingKeys: String, CodingKey {
        case model, provider, pricingTier, serviceTier, speed, inferenceGeo
        case sawSessionMeta, sessionId, forkedFromId, isSubagent, modernResponseIDs, legacyResponseIDs
        case modernThreadTotal, pendingModernAdvance
        case pendingModernUsage, pendingModernTimestamp, pendingModernResponseID
        case replayIdentities, replaySourceIdentities, peak, peakTotal, prevTotal, maxTotal
        case baselineUsed, parentDependencyHash
    }

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        model = try c.decodeIfPresent(String.self, forKey: .model) ?? ""
        provider = try c.decodeIfPresent(String.self, forKey: .provider)
        pricingTier = try c.decodeIfPresent(String.self, forKey: .pricingTier)
        serviceTier = try c.decodeIfPresent(String.self, forKey: .serviceTier)
        speed = try c.decodeIfPresent(String.self, forKey: .speed)
        inferenceGeo = try c.decodeIfPresent(String.self, forKey: .inferenceGeo)
        sawSessionMeta = try c.decodeIfPresent(Bool.self, forKey: .sawSessionMeta) ?? false
        sessionId = try c.decodeIfPresent(String.self, forKey: .sessionId) ?? ""
        forkedFromId = try c.decodeIfPresent(String.self, forKey: .forkedFromId)
        isSubagent = try c.decodeIfPresent(Bool.self, forKey: .isSubagent) ?? false
        modernResponseIDs = try c.decodeIfPresent(Set<String>.self, forKey: .modernResponseIDs) ?? []
        legacyResponseIDs = try c.decodeIfPresent(Set<String>.self, forKey: .legacyResponseIDs) ?? []
        pendingModernUsage = try c.decodeIfPresent(CodexUsageVec.self, forKey: .pendingModernUsage)
        modernThreadTotal = try c.decodeIfPresent(CodexUsageVec.self, forKey: .modernThreadTotal)
        pendingModernAdvance = try c.decodeIfPresent(Bool.self, forKey: .pendingModernAdvance) ?? false
        pendingModernTimestamp = try c.decodeIfPresent(Double.self, forKey: .pendingModernTimestamp)
        pendingModernResponseID = try c.decodeIfPresent(String.self, forKey: .pendingModernResponseID)
        replayIdentities = try c.decodeIfPresent(Set<String>.self, forKey: .replayIdentities) ?? []
        replaySourceIdentities = try c.decodeIfPresent(Set<String>.self, forKey: .replaySourceIdentities) ?? []
        peak = try c.decodeIfPresent(CodexUsageVec.self, forKey: .peak) ?? .zero
        peakTotal = try c.decodeIfPresent(Int.self, forKey: .peakTotal) ?? 0
        prevTotal = try c.decodeIfPresent(Int.self, forKey: .prevTotal)
        maxTotal = try c.decodeIfPresent(CodexUsageVec.self, forKey: .maxTotal) ?? .zero
        baselineUsed = try c.decodeIfPresent(CodexUsageVec.self, forKey: .baselineUsed)
        parentDependencyHash = try c.decodeIfPresent(String.self, forKey: .parentDependencyHash)
    }
}

/// Usage attribution for Codex `token_count` events.
public enum CodexLineage {
    public static func advance(_ state: inout CodexScanState,
                               total t: CodexUsageVec,
                               last l: CodexUsageVec?) -> CodexUsageVec? {
        guard t.total > 0 else { return nil }
        state.maxTotal = state.maxTotal.componentMax(t)

        guard let l, l.total > 0 else {
            state.peak = state.peak.componentMax(t)
            state.peakTotal = max(state.peakTotal, t.total)
            state.prevTotal = t.total
            return nil
        }

        if let prev = state.prevTotal, t.total < prev {
            if l.total == t.total {
                state.peak = .zero
                state.peakTotal = 0
            } else {
                return nil
            }
        }
        state.prevTotal = t.total

        if t.total > state.peakTotal {
            let advance = t.total - state.peakTotal
            let d = (l.total <= advance ? l : (t - state.peak))
                .clamped().bounded(to: advance)
            state.peakTotal = t.total
            state.peak = state.peak.componentMax(t)
            return d.total > 0 ? d : nil
        }

        state.peak = state.peak.componentMax(t)
        return nil
    }
}
