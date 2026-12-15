import Foundation

/// Returns true only when a `JSONSerialization` value is a JSON boolean (`CFBoolean`),
/// never misclassifying integer `0` or `1` (`NSNumber`) as `Bool`.
@inline(__always)
public func isJSONBool(_ any: Any?) -> Bool {
    guard let num = any as? NSNumber else { return false }
    return CFGetTypeID(num) == CFBooleanGetTypeID()
}

/// Which machine the usage came from.
public enum Origin: String, Codable, CaseIterable, Hashable {
    case local
    case remote

    public func displayName(remoteHost: String) -> String {
        switch self {
        case .local: return "本机"
        case .remote: return remoteHost
        }
    }

    public var symbol: String {
        switch self {
        case .local: return "laptopcomputer"
        case .remote: return "server.rack"
        }
    }
}

/// Which CLI produced the usage.
public enum CLIKind: String, Codable, CaseIterable, Hashable {
    case claudeCode = "claude-code"
    case codex
    case devin
    case pi
    case gemini
    case opencode
    case magpie
    case antigravity

    public var displayName: String {
        switch self {
        case .claudeCode: return "Claude Code"
        case .codex: return "Codex CLI"
        case .devin: return "Devin CLI"
        case .pi: return "pi"
        case .gemini: return "Gemini CLI"
        case .opencode: return "OpenCode"
        case .magpie: return "Magpie"
        case .antigravity: return "Antigravity"
        }
    }

    /// Stable ordering for the UI.
    public var sortIndex: Int {
        switch self {
        case .claudeCode: return 0
        case .codex: return 1
        case .devin: return 2
        case .pi: return 3
        case .gemini: return 4
        case .opencode: return 5
        case .magpie: return 6
        case .antigravity: return 7
        }
    }

    /// Canonical stacking / legend order.
    public static var ordered: [CLIKind] { allCases.sorted { $0.sortIndex < $1.sortIndex } }
}

/// One time slot of the trend chart (a calendar day or local clock hour), split by CLI.
public struct DayStack: Codable, Equatable, Identifiable {
    public let day: String
    public let parts: [CLIKind: Int]

    public var id: String { day }
    public var total: Int { parts.values.reduce(0, +) }

    public init(day: String, parts: [CLIKind: Int]) {
        self.day = day
        self.parts = parts
    }
}

/// The token buckets every provider reports in some form.
public struct TokenCounts: Codable, Hashable {
    public var input: Int = 0
    public var output: Int = 0
    public var cacheRead: Int = 0
    public var cacheWrite: Int = 0
    public var cacheWrite1h: Int = 0

    enum CodingKeys: String, CodingKey { case input, output, cacheRead, cacheWrite, cacheWrite1h }

    public init(input: Int = 0, output: Int = 0, cacheRead: Int = 0,
                cacheWrite: Int = 0, cacheWrite1h: Int = 0) {
        self.input = input; self.output = output; self.cacheRead = cacheRead
        self.cacheWrite = cacheWrite; self.cacheWrite1h = cacheWrite1h
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        input = try c.decodeIfPresent(Int.self, forKey: .input) ?? 0
        output = try c.decodeIfPresent(Int.self, forKey: .output) ?? 0
        cacheRead = try c.decodeIfPresent(Int.self, forKey: .cacheRead) ?? 0
        cacheWrite = try c.decodeIfPresent(Int.self, forKey: .cacheWrite) ?? 0
        cacheWrite1h = try c.decodeIfPresent(Int.self, forKey: .cacheWrite1h) ?? 0
    }

    /// Billable + cached total. Cache reads are real tokens the model processed,
    /// so they count toward the headline number.
    public var total: Int { input + output + cacheRead + cacheWrite + cacheWrite1h }

    public static let zero = TokenCounts()

    public static func + (a: TokenCounts, b: TokenCounts) -> TokenCounts {
        TokenCounts(input: a.input + b.input,
                    output: a.output + b.output,
                    cacheRead: a.cacheRead + b.cacheRead,
                    cacheWrite: a.cacheWrite + b.cacheWrite,
                    cacheWrite1h: a.cacheWrite1h + b.cacheWrite1h)
    }

    public static func += (a: inout TokenCounts, b: TokenCounts) { a = a + b }

    /// Element-wise max. Claude Code writes progressive streaming snapshots of
    /// the same `message.id`; taking the max of each field recovers the final
    /// value without double counting. See ClaudeCodeCollector.
    public func maxed(with other: TokenCounts) -> TokenCounts {
        TokenCounts(input: Swift.max(input, other.input),
                    output: Swift.max(output, other.output),
                    cacheRead: Swift.max(cacheRead, other.cacheRead),
                    cacheWrite: Swift.max(cacheWrite, other.cacheWrite),
                    cacheWrite1h: Swift.max(cacheWrite1h, other.cacheWrite1h))
    }
}

/// One usage-bearing record, kept at per-call granularity for cross-file
/// deduplication.
public struct UsageEventRecord: Codable, Hashable {
    public var rid: String
    public var model: String
    /// Local calendar day, `yyyy-MM-dd`.
    public var day: String
    public var isSidechain: Bool = false
    public var tokens: TokenCounts
    public var provider: String? = nil
    public var reportedCostUSD: Double? = nil
    public var costSource: String? = nil
    public var pricingTier: String? = nil
    public var serviceTier: String? = nil
    public var speed: String? = nil
    public var inferenceGeo: String? = nil
    /// Local clock hour `0...23`, used for the rolling 24-hour trend chart.
    public var hour: Int? = nil

    public init(rid: String, model: String, day: String, isSidechain: Bool = false,
                tokens: TokenCounts, provider: String? = nil, reportedCostUSD: Double? = nil,
                costSource: String? = nil, pricingTier: String? = nil, serviceTier: String? = nil,
                speed: String? = nil, inferenceGeo: String? = nil, hour: Int? = nil) {
        self.rid = rid
        self.model = model
        self.day = day
        self.isSidechain = isSidechain
        self.tokens = tokens
        self.provider = provider
        self.reportedCostUSD = reportedCostUSD
        self.costSource = costSource
        self.pricingTier = pricingTier
        self.serviceTier = serviceTier
        self.speed = speed
        self.inferenceGeo = inferenceGeo
        self.hour = hour
    }

    public func bucket(origin: Origin, cli: CLIKind) -> UsageBucket {
        UsageBucket(origin: origin, cli: cli, model: model, day: day, tokens: tokens,
                    isSidechain: isSidechain, provider: provider, reportedCostUSD: reportedCostUSD,
                    costSource: costSource, pricingTier: pricingTier, serviceTier: serviceTier,
                    speed: speed, inferenceGeo: inferenceGeo, hour: hour)
    }

    public func mergingSnapshot(with other: UsageEventRecord) -> UsageEventRecord {
        var result = self
        result.tokens = tokens.maxed(with: other.tokens)
        result.hour = hour ?? other.hour
        result.provider = other.provider ?? provider
        result.pricingTier = other.pricingTier ?? pricingTier
        result.serviceTier = other.serviceTier ?? serviceTier
        result.speed = other.speed ?? speed
        result.inferenceGeo = other.inferenceGeo ?? inferenceGeo
        result.costSource = other.costSource ?? costSource
        if let cost = other.reportedCostUSD { result.reportedCostUSD = Swift.max(reportedCostUSD ?? 0, cost) }
        return result
    }

    /// Reads only usage metadata, never configuration or credentials.
    public mutating func applyMetadata(_ sources: [[String: Any]]) {
        func string(_ keys: [String]) -> String? {
            for source in sources {
                for key in keys {
                    if let s = source[key] as? String, !s.isEmpty { return s }
                }
            }
            return nil
        }
        provider = string(["provider", "providerId", "provider_id"])
        pricingTier = string(["pricingTier", "pricing_tier"])
            ?? (model.lowercased().contains("[1m]") ? "long-context" : nil)
        serviceTier = string(["serviceTier", "service_tier"])
        speed = string(["speed"])
        inferenceGeo = string(["inferenceGeo", "inference_geo"])
        costSource = string(["costSource", "cost_source"])
        let currency = string(["currency", "costCurrency", "cost_currency"])
        guard currency == nil || currency?.uppercased() == "USD" else { return }
        for source in sources {
            if let raw = source["reportedCostUSD"] ?? source["costUSD"] ?? source["cost_usd"],
               !isJSONBool(raw),
               let cost = raw as? NSNumber,
               cost.doubleValue.isFinite, cost.doubleValue >= 0 {
                reportedCostUSD = cost.doubleValue
                costSource = "client-reported-estimate"
                break
            }
        }
    }
}

/// One aggregated bucket: a (origin, cli, model, day, hour, ...) tuple with its tokens.
public struct UsageBucket: Codable, Hashable {
    public var origin: Origin
    public var cli: CLIKind
    public var model: String
    /// Local calendar day, `yyyy-MM-dd`.
    public var day: String
    public var tokens: TokenCounts
    /// Claude Code subagent (sidechain) traffic, tracked so the UI can exclude it.
    public var isSidechain: Bool = false
    public var provider: String? = nil
    public var reportedCostUSD: Double? = nil
    public var costSource: String? = nil
    public var pricingTier: String? = nil
    public var serviceTier: String? = nil
    public var speed: String? = nil
    public var inferenceGeo: String? = nil
    public var viaT3: Bool? = nil
    /// Local clock hour `0...23`, nil for legacy cached entries without hourly precision.
    public var hour: Int? = nil

    public init(origin: Origin, cli: CLIKind, model: String, day: String, tokens: TokenCounts,
                isSidechain: Bool = false, provider: String? = nil, reportedCostUSD: Double? = nil,
                costSource: String? = nil, pricingTier: String? = nil, serviceTier: String? = nil,
                speed: String? = nil, inferenceGeo: String? = nil, viaT3: Bool? = nil,
                hour: Int? = nil) {
        self.origin = origin
        self.cli = cli
        self.model = model
        self.day = day
        self.tokens = tokens
        self.isSidechain = isSidechain
        self.provider = provider
        self.reportedCostUSD = reportedCostUSD
        self.costSource = costSource
        self.pricingTier = pricingTier
        self.serviceTier = serviceTier
        self.speed = speed
        self.inferenceGeo = inferenceGeo
        self.viaT3 = viaT3
        self.hour = hour
    }

    public var groupKey: BucketKey {
        BucketKey(origin: origin, cli: cli, model: model, day: day, isSidechain: isSidechain,
                  provider: provider, pricingTier: pricingTier, serviceTier: serviceTier,
                  speed: speed, inferenceGeo: inferenceGeo, costSource: costSource, viaT3: viaT3,
                  hour: hour)
    }
}

public struct BucketKey: Codable, Hashable {
    public var origin: Origin
    public var cli: CLIKind
    public var model: String
    public var day: String
    public var isSidechain: Bool
    public var provider: String? = nil
    public var pricingTier: String? = nil
    public var serviceTier: String? = nil
    public var speed: String? = nil
    public var inferenceGeo: String? = nil
    public var costSource: String? = nil
    public var viaT3: Bool? = nil
    public var hour: Int? = nil

    public init(origin: Origin, cli: CLIKind, model: String, day: String, isSidechain: Bool,
                provider: String? = nil, pricingTier: String? = nil, serviceTier: String? = nil,
                speed: String? = nil, inferenceGeo: String? = nil, costSource: String? = nil,
                viaT3: Bool? = nil, hour: Int? = nil) {
        self.origin = origin
        self.cli = cli
        self.model = model
        self.day = day
        self.isSidechain = isSidechain
        self.provider = provider
        self.pricingTier = pricingTier
        self.serviceTier = serviceTier
        self.speed = speed
        self.inferenceGeo = inferenceGeo
        self.costSource = costSource
        self.viaT3 = viaT3
        self.hour = hour
    }
}

/// Merge buckets that share a key. Collectors and the remote decoder both feed
/// through this so totals never depend on emission granularity.
public func mergeBuckets(_ buckets: [UsageBucket]) -> [UsageBucket] {
    var acc: [BucketKey: UsageBucket] = [:]
    acc.reserveCapacity(buckets.count)
    for b in buckets {
        let key = b.groupKey
        if var existing = acc[key] {
            existing.tokens += b.tokens
            if let reported = b.reportedCostUSD {
                existing.reportedCostUSD = (existing.reportedCostUSD ?? 0) + reported
            }
            acc[key] = existing
        } else {
            acc[key] = b
        }
    }
    return Array(acc.values)
}
