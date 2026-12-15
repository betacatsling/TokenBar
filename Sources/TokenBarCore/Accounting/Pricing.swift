import Foundation

/// Per-million-token prices for one model.
public struct ModelPrice: Codable, Hashable {
    public var input: Double
    public var output: Double
    public var cacheRead: Double
    public var cacheWrite: Double
    public var isInferred: Bool = false
    public var cacheWrite1h: Double? = nil

    enum CodingKeys: String, CodingKey { case input, output, cacheRead, cacheWrite, isInferred, cacheWrite1h }

    public init(input: Double, output: Double, cacheRead: Double, cacheWrite: Double,
                isInferred: Bool = false, cacheWrite1h: Double? = nil) {
        self.input = input; self.output = output; self.cacheRead = cacheRead
        self.cacheWrite = cacheWrite; self.isInferred = isInferred; self.cacheWrite1h = cacheWrite1h
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        input = try c.decode(Double.self, forKey: .input)
        output = try c.decode(Double.self, forKey: .output)
        cacheRead = try c.decodeIfPresent(Double.self, forKey: .cacheRead) ?? input
        cacheWrite = try c.decodeIfPresent(Double.self, forKey: .cacheWrite) ?? input
        isInferred = try c.decodeIfPresent(Bool.self, forKey: .isInferred) ?? false
        cacheWrite1h = try c.decodeIfPresent(Double.self, forKey: .cacheWrite1h)
    }
}

/// Explicit USD/M overrides and catalog variants. Dates are inclusive ISO days.
public struct PriceOverride: Codable {
    public var model: String
    public var price: ModelPrice
    public var provider: String? = nil
    public var pricingTier: String? = nil
    public var serviceTier: String? = nil
    public var speed: String? = nil
    public var inferenceGeo: String? = nil
    public var effectiveFrom: String? = nil
    public var effectiveUntil: String? = nil
    public var currency: String? = nil

    public init(model: String, price: ModelPrice, provider: String? = nil,
                pricingTier: String? = nil, serviceTier: String? = nil,
                speed: String? = nil, inferenceGeo: String? = nil,
                effectiveFrom: String? = nil, effectiveUntil: String? = nil,
                currency: String? = nil) {
        self.model = model
        self.price = price
        self.provider = provider
        self.pricingTier = pricingTier
        self.serviceTier = serviceTier
        self.speed = speed
        self.inferenceGeo = inferenceGeo
        self.effectiveFrom = effectiveFrom
        self.effectiveUntil = effectiveUntil
        self.currency = currency
    }
}

/// Cost estimation.
public struct Pricing {
    private struct Dimensions: Hashable {
        var pricingTier: String?
        var serviceTier: String?
        var speed: String?
        var inferenceGeo: String?

        var isEmpty: Bool {
            pricingTier == nil && serviceTier == nil && speed == nil && inferenceGeo == nil
        }

        static func normalize(_ raw: String?) -> String? {
            guard let v = raw?.lowercased(),
                  !["", "standard", "default", "normal", "global"].contains(v) else { return nil }
            return v
        }

        init(pricingTier: String?, serviceTier: String?, speed: String?, inferenceGeo: String?) {
            self.pricingTier = Self.normalize(pricingTier)
            self.serviceTier = Self.normalize(serviceTier)
            self.speed = Self.normalize(speed)
            self.inferenceGeo = Self.normalize(inferenceGeo)
        }
    }

    private struct NormalizedOverride {
        var model: String
        var price: ModelPrice
        var provider: String?
        var dimensions: Dimensions
        var effectiveFrom: String?
        var effectiveUntil: String?
        var order: Int
    }

    private struct LookupKey: Hashable {
        var model: String
        var provider: String?
        var pricingTier: String?
        var serviceTier: String?
        var speed: String?
        var inferenceGeo: String?
        var day: String?
    }

    private var table: [String: ModelPrice]
    private var bareAliases: [String: ModelPrice]
    private var providerPrices: [String: ModelPrice]
    private var overridesByModel: [String: [NormalizedOverride]]
    public private(set) var issues: [String] = []

    private static let unpriceable: Set<String> = [
        "<synthetic>", "synthetic", "unknown", "gpt-unknown",
        "opus", "sonnet", "haiku", "fable",
    ]

    public init(table: [String: ModelPrice] = [:], providerPrices: [String: ModelPrice] = [:],
                overrides: [PriceOverride] = []) {
        let loweredTable = Dictionary(table.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { _, b in b })
        self.table = loweredTable
        self.providerPrices = Dictionary(providerPrices.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { _, b in b })

        // Pre-index unambiguous bare aliases (e.g. `provider/foo` -> `foo`) once in O(N)
        // instead of scanning the entire catalog on every unpriced model lookup.
        var candidateMap: [String: ModelPrice?] = [:]
        for (k, v) in loweredTable {
            guard let slash = k.lastIndex(of: "/") else { continue }
            let bare = String(k[k.index(after: slash)...])
            if let existing = candidateMap[bare] {
                if existing != v { candidateMap[bare] = .some(nil) }
            } else {
                candidateMap[bare] = .some(v)
            }
        }
        var aliases: [String: ModelPrice] = [:]
        aliases.reserveCapacity(candidateMap.count)
        for (bare, opt) in candidateMap {
            if let price = opt { aliases[bare] = price }
        }
        self.bareAliases = aliases

        // Pre-normalize and group overrides by lowercased model name for O(1) lookup.
        var byModel: [String: [NormalizedOverride]] = [:]
        for (index, rule) in overrides.enumerated() {
            let modelKey = rule.model.lowercased()
            let norm = NormalizedOverride(
                model: modelKey,
                price: rule.price,
                provider: rule.provider?.lowercased(),
                dimensions: Dimensions(pricingTier: rule.pricingTier, serviceTier: rule.serviceTier,
                                       speed: rule.speed, inferenceGeo: rule.inferenceGeo),
                effectiveFrom: rule.effectiveFrom,
                effectiveUntil: rule.effectiveUntil,
                order: index
            )
            byModel[modelKey, default: []].append(norm)
        }
        self.overridesByModel = byModel
    }

    private static let defaultCacheLock = NSLock()
    private static var defaultCacheSig: String?
    private static var defaultCacheValue: Pricing?
    private static let cachedCatalogTable: [String: ModelPrice] = {
        var table = loadCatalog()
        for (id, price) in inferred where table[id] == nil {
            table[id] = price
        }
        for (id, price) in builtIn where table[id] == nil {
            table[id.lowercased()] = price
        }
        return table
    }()
    private static let cachedCatalogVariants: [PriceOverride] = catalogVariants()

    /// Load current-equivalent catalog rates and optional dated USD overrides.
    public static func loadDefault(overridesURL: URL? = nil) -> Pricing {
        let path = NSHomeDirectory() + "/Library/Application Support/TokenBar/pricing-overrides.json"
        let url = overridesURL ?? URL(fileURLWithPath: path)
        let piRoot = ProcessInfo.processInfo.environment["PI_CODING_AGENT_DIR"] ?? NSHomeDirectory() + "/.pi/agent"
        let piStorePath = piRoot + "/models-store.json"

        if overridesURL == nil {
            let sig = ScanCache.signature(of: [url.path, piStorePath])
            defaultCacheLock.lock()
            if defaultCacheSig == sig, let cached = defaultCacheValue {
                defaultCacheLock.unlock()
                return cached
            }
            defaultCacheLock.unlock()

            let fresh = buildDefault(overridesURL: url)
            defaultCacheLock.lock()
            defaultCacheSig = sig
            defaultCacheValue = fresh
            defaultCacheLock.unlock()
            return fresh
        }
        return buildDefault(overridesURL: url)
    }

    private static func buildDefault(overridesURL url: URL) -> Pricing {
        var local: [PriceOverride] = []
        var issues: [String] = []
        if FileManager.default.fileExists(atPath: url.path) {
            do {
                local = try JSONDecoder().decode([PriceOverride].self, from: Data(contentsOf: url))
                local = local.filter { rule in
                    let dates = [rule.effectiveFrom, rule.effectiveUntil].compactMap { $0 }
                    let valid = !rule.model.isEmpty && (rule.currency == nil || rule.currency?.uppercased() == "USD")
                        && [rule.price.input, rule.price.output, rule.price.cacheRead, rule.price.cacheWrite,
                            rule.price.cacheWrite1h ?? 0].allSatisfy { $0.isFinite && $0 >= 0 }
                        && dates.allSatisfy { DayFormatter.parseDay($0) != nil }
                        && (rule.effectiveFrom == nil || rule.effectiveUntil == nil || rule.effectiveFrom! <= rule.effectiveUntil!)
                    if !valid { issues.append("Invalid pricing override for \(rule.model)") }
                    return valid
                }
            } catch { issues.append("Could not read pricing overrides: \(error.localizedDescription)") }
        }
        var pricing = Pricing(table: cachedCatalogTable, providerPrices: piStorePrices(), overrides: cachedCatalogVariants + local)
        pricing.issues = issues
        return pricing
    }

    private static func loadCatalog() -> [String: ModelPrice] {
        guard let url = catalogURL, let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [:] }

        var table: [String: ModelPrice] = [:]
        table.reserveCapacity(root.count)
        for (name, value) in root {
            guard let entry = value as? [String: Any] else { continue }
            let input = (entry["i"] as? NSNumber)?.doubleValue ?? 0
            let output = (entry["o"] as? NSNumber)?.doubleValue ?? 0
            guard entry["i"] is NSNumber, entry["o"] is NSNumber,
                  input.isFinite, output.isFinite, input >= 0, output >= 0 else { continue }
            table[name.lowercased()] = ModelPrice(
                input: input,
                output: output,
                cacheRead: (entry["r"] as? NSNumber)?.doubleValue ?? input,
                cacheWrite: (entry["w"] as? NSNumber)?.doubleValue ?? input,
                cacheWrite1h: (entry["w1h"] as? NSNumber)?.doubleValue
            )
        }
        return table
    }

    private static var catalogURL: URL? {
        BundledResource.url(named: "model_prices", ext: "json", devAnchor: #filePath)
    }

    private static func catalogVariants() -> [PriceOverride] {
        guard let url = catalogURL, let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        var rules: [PriceOverride] = []
        for (model, value) in root {
            guard let entry = value as? [String: Any], let variants = entry["v"] as? [[String: Any]] else { continue }
            for variant in variants {
                guard let i = variant["i"] as? Double, let o = variant["o"] as? Double else { continue }
                rules.append(PriceOverride(model: model,
                    price: ModelPrice(input: i, output: o, cacheRead: variant["r"] as? Double ?? i,
                                      cacheWrite: variant["w"] as? Double ?? i, cacheWrite1h: variant["w1h"] as? Double),
                    pricingTier: variant["pricingTier"] as? String, serviceTier: variant["serviceTier"] as? String,
                    speed: variant["speed"] as? String, inferenceGeo: variant["inferenceGeo"] as? String))
            }
        }
        return rules
    }

    private static func piStorePrices() -> [String: ModelPrice] {
        let rootPath = ProcessInfo.processInfo.environment["PI_CODING_AGENT_DIR"] ?? NSHomeDirectory() + "/.pi/agent"
        let path = rootPath + "/models-store.json"
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [:] }

        var table: [String: ModelPrice] = [:]
        for (providerID, value) in root {
            guard let provider = value as? [String: Any],
                  let models = provider["models"] as? [[String: Any]] else { continue }
            for model in models {
                guard let id = model["id"] as? String,
                      let cost = model["cost"] as? [String: Any],
                      cost["input"] is NSNumber, cost["output"] is NSNumber,
                      (cost["currency"] as? String ?? "USD").uppercased() == "USD" else { continue }
                let price = ModelPrice(
                    input: (cost["input"] as? NSNumber)?.doubleValue ?? 0,
                    output: (cost["output"] as? NSNumber)?.doubleValue ?? 0,
                    cacheRead: (cost["cacheRead"] as? NSNumber)?.doubleValue ?? (cost["input"] as? NSNumber)?.doubleValue ?? 0,
                    cacheWrite: (cost["cacheWrite"] as? NSNumber)?.doubleValue ?? (cost["input"] as? NSNumber)?.doubleValue ?? 0,
                    cacheWrite1h: (cost["cacheWrite1h"] as? NSNumber)?.doubleValue
                )
                guard price.input >= 0, price.output >= 0 else { continue }
                table["\(providerID)/\(id)".lowercased()] = price
            }
        }
        return table
    }

    // https://developers.openai.com/api/docs/models/gpt-6.3-astra
    // cacheWrite is the 30-minute rate. The separate 1h field is not a 12h write.
    private static let astra63 = ModelPrice(input: 8, output: 40, cacheRead: 0.4, cacheWrite: 10)

    public static let builtIn: [String: ModelPrice] = [
        "openai/gpt-6.3-astra": astra63,
        "claude-opus-5":   ModelPrice(input: 5, output: 25, cacheRead: 0.5, cacheWrite: 6.25, cacheWrite1h: 10),
        "claude-sonnet-5": ModelPrice(input: 2, output: 10, cacheRead: 0.2, cacheWrite: 2.5, cacheWrite1h: 4),
        "claude-haiku-4-5-20251001": ModelPrice(input: 1, output: 5, cacheRead: 0.1, cacheWrite: 1.25, cacheWrite1h: 2),
        "claude-fable-5-1": ModelPrice(input: 10, output: 50, cacheRead: 0.25, cacheWrite: 12.5, cacheWrite1h: 20),
    ]

    public static let inferred: [String: ModelPrice] = {
        let kimiK3 = ModelPrice(input: 3, output: 15, cacheRead: 0.3, cacheWrite: 0, isInferred: true)
        return ["swe-2": kimiK3, "swe-2-high": kimiK3, "swe-2-max": kimiK3]
    }()

    /// Prices for one model, or nil when no layer knows it.
    public func price(for model: String, provider: String? = nil, pricingTier: String? = nil,
                      serviceTier: String? = nil, speed: String? = nil, inferenceGeo: String? = nil,
                      day: String? = nil) -> ModelPrice? {
        var key = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let tier = pricingTier ?? (key.contains("[1m]") ? "long-context" : nil)
        if let bracket = key.firstIndex(of: "[") { key = String(key[key.startIndex..<bracket]) }
        guard !key.isEmpty else { return nil }

        let bare = key.lastIndex(of: "/").map { String(key[key.index(after: $0)...]) } ?? key
        guard !Self.unpriceable.contains(bare) else { return nil }
        let provider = provider?.lowercased()
        let dimensions = Dimensions(pricingTier: tier, serviceTier: serviceTier, speed: speed, inferenceGeo: inferenceGeo)
        let date = day ?? DayFormatter.today()

        // Candidate overrides match `key` or `provider/key`.
        var candidateRules: [NormalizedOverride] = overridesByModel[key] ?? []
        if let provider {
            let alternateKey = key.hasPrefix(provider + "/") ? bare : provider + "/" + key
            if let scopedRules = overridesByModel[alternateKey] {
                candidateRules += scopedRules
            }
        }
        var bestRule: NormalizedOverride?
        for rule in candidateRules {
            guard (rule.provider == nil || rule.provider == provider),
                  rule.dimensions == dimensions,
                  (rule.effectiveFrom == nil || rule.effectiveFrom! <= date),
                  (rule.effectiveUntil == nil || rule.effectiveUntil! >= date) else { continue }
            if let current = bestRule {
                let better: Bool
                if (rule.provider != nil) != (current.provider != nil) {
                    better = rule.provider != nil
                } else if rule.effectiveFrom != current.effectiveFrom {
                    better = (rule.effectiveFrom ?? "") > (current.effectiveFrom ?? "")
                } else {
                    better = rule.order > current.order
                }
                if better { bestRule = rule }
            } else {
                bestRule = rule
            }
        }

        var result: ModelPrice?
        var usesPiPrice = false
        if let rule = bestRule {
            result = rule.price
        } else if !dimensions.isEmpty {
            if key == "gpt-6.3-astra" || key == "openai/gpt-6.3-astra" {
                guard provider == nil || provider == "openai",
                      providerPrices["openai/gpt-6.3-astra"] == nil,
                      table["openai/gpt-6.3-astra"] == Self.astra63 else { return nil }
                return Self.astra63Variant(dimensions)
            }
            return officialClaudeVariant(key: key, provider: provider, dimensions: dimensions, day: date)
        } else if let provider {
            let scoped = key.hasPrefix(provider + "/") ? key : provider + "/" + key
            result = providerPrices[scoped] ?? table[scoped]
            usesPiPrice = providerPrices[scoped] != nil
            if result == nil, ["anthropic", "openai", "google", "devin"].contains(provider) {
                result = table[key] ?? table[bare]
            }
        } else {
            result = providerPrices[key] ?? table[key]
            usesPiPrice = providerPrices[key] != nil
            if result == nil, !key.contains("/") {
                result = bareAliases[key]
            }
        }

        if var price = result, price.cacheWrite1h == nil, bare.hasPrefix("claude-"), !usesPiPrice {
            price.cacheWrite1h = price.input * 2
            return price
        }
        return result
    }

    // Only explicit request metadata can identify a tier. A bucket can span many requests.
    private static func astra63Variant(_ dimensions: Dimensions) -> ModelPrice? {
        guard dimensions.inferenceGeo == nil else { return nil }
        let long: Bool
        switch dimensions.pricingTier {
        case nil: long = false
        case "above-272k", "long-context": long = true
        default: return nil
        }
        let factor: Double
        switch (dimensions.serviceTier, dimensions.speed) {
        case (nil, nil): factor = 1
        case ("batch", nil): factor = 0.5
        case (nil, "fast"), ("priority", nil), ("fast", nil),
             ("priority", "fast"), ("fast", "fast"): factor = 2
        default: return nil
        }
        let inputFactor = factor * (long ? 2 : 1)
        return ModelPrice(input: astra63.input * inputFactor,
                          output: astra63.output * factor * (long ? 1.5 : 1),
                          cacheRead: astra63.cacheRead * inputFactor,
                          cacheWrite: astra63.cacheWrite * inputFactor)
    }

    private func officialClaudeVariant(key: String, provider: String?, dimensions: Dimensions, day: String) -> ModelPrice? {
        guard provider == nil || provider == "anthropic",
              !key.contains("/") || key.hasPrefix("anthropic/") else { return nil }
        let bare = key.hasPrefix("anthropic/") ? String(key.dropFirst(10)) : key
        let modern: Set<String> = ["claude-opus-4-6", "claude-opus-4-7", "claude-opus-4-8",
            "claude-opus-5", "claude-opus-5-5", "claude-sonnet-4-6", "claude-sonnet-5",
            "claude-sonnet-5-5", "claude-fable-5", "claude-fable-5-1", "claude-mythos-5",
            "claude-mythos-5-1", "claude-mythos-preview"]
        let known = modern.union(["claude-opus-4", "claude-opus-4-1", "claude-opus-4-5",
            "claude-sonnet-4", "claude-sonnet-4-5", "claude-haiku-3-5", "claude-haiku-4-5"])
        let name = known.first { bare == $0 || (bare.hasPrefix($0 + "-")
            && bare.dropFirst($0.count + 1).count == 8 && bare.dropFirst($0.count + 1).allSatisfy(\.isNumber)) }
        guard let name,
              dimensions.pricingTier == nil || (dimensions.pricingTier == "long-context" && modern.contains(name)),
              dimensions.serviceTier == nil || ["batch", "batches"].contains(dimensions.serviceTier!),
              dimensions.speed == nil || dimensions.speed == "fast",
              dimensions.inferenceGeo == nil || (dimensions.inferenceGeo == "us" && modern.contains(name)),
              var price = price(for: key, provider: provider, day: day) else { return nil }
        let scoped = provider.map { key.hasPrefix($0 + "/") ? key : $0 + "/" + key } ?? key
        guard providerPrices[scoped] == nil else { return nil }
        var factor = 1.0
        if dimensions.speed == "fast" {
            guard dimensions.serviceTier == nil else { return nil }
            if ["claude-opus-5-5", "claude-opus-5", "claude-opus-4-8"].contains(name) { factor *= 2 }
            else if name != "claude-opus-4-6" { return nil }
        }
        if dimensions.serviceTier != nil { factor *= 0.5 }
        if dimensions.inferenceGeo == "us" { factor *= 1.1 }
        price.input *= factor; price.output *= factor
        price.cacheRead *= factor; price.cacheWrite *= factor
        price.cacheWrite1h = price.cacheWrite1h.map { $0 * factor }
        return price
    }

    private func computeCost(of tokens: TokenCounts, using p: ModelPrice) -> Double? {
        guard tokens.cacheWrite1h == 0 || p.cacheWrite1h != nil,
              [p.input, p.output, p.cacheRead, p.cacheWrite, p.cacheWrite1h ?? 0].allSatisfy({ $0.isFinite && $0 >= 0 }) else {
            return nil
        }
        let perMillion = 1_000_000.0
        return Double(tokens.input) / perMillion * p.input
            + Double(tokens.output) / perMillion * p.output
            + Double(tokens.cacheRead) / perMillion * p.cacheRead
            + Double(tokens.cacheWrite) / perMillion * p.cacheWrite
            + Double(tokens.cacheWrite1h) / perMillion * (p.cacheWrite1h ?? 0)
    }

    /// Cost in USD, or nil when the model is unpriced.
    public func cost(of tokens: TokenCounts, model: String, provider: String? = nil,
                     pricingTier: String? = nil, serviceTier: String? = nil, speed: String? = nil,
                     inferenceGeo: String? = nil, day: String? = nil) -> Double? {
        guard let p = price(for: model, provider: provider, pricingTier: pricingTier,
                            serviceTier: serviceTier, speed: speed, inferenceGeo: inferenceGeo, day: day) else {
            return nil
        }
        return computeCost(of: tokens, using: p)
    }

    /// Single-lookup, memoized batch estimation over buckets.
    public func estimate(_ buckets: [UsageBucket]) -> CostEstimate {
        var total = CostEstimate()
        forEachEstimate(in: buckets) { _, cost in total += cost }
        return total
    }

    func forEachEstimate(in buckets: [UsageBucket], _ body: (UsageBucket, CostEstimate) -> Void) {
        var lookupCache: [LookupKey: ModelPrice?] = [:]
        lookupCache.reserveCapacity(min(buckets.count, 64))

        for b in buckets {
            var est = CostEstimate()
            let total = b.tokens.total
            est.totalTokens += total
            if let reported = b.reportedCostUSD, reported.isFinite, reported >= 0 {
                est.reportedUSD += reported
                est.reportedTokens += total
            }
            let key = LookupKey(model: b.model, provider: b.provider, pricingTier: b.pricingTier,
                                serviceTier: b.serviceTier, speed: b.speed, inferenceGeo: b.inferenceGeo,
                                day: b.day)
            let resolvedPrice: ModelPrice?
            if let cached = lookupCache[key] {
                resolvedPrice = cached
            } else {
                let p = price(for: b.model, provider: b.provider, pricingTier: b.pricingTier,
                              serviceTier: b.serviceTier, speed: b.speed, inferenceGeo: b.inferenceGeo,
                              day: b.day)
                lookupCache[key] = p
                resolvedPrice = p
            }

            if let p = resolvedPrice, let c = computeCost(of: b.tokens, using: p) {
                est.usd += c
                if p.isInferred {
                    est.inferredTokens += total
                }
            } else {
                est.unpricedTokens += total
            }
            body(b, est)
        }
    }
}

/// A cost figure that remembers how much of the underlying usage it could not price.
public struct CostEstimate: Equatable {
    public var usd: Double = 0
    public var unpricedTokens: Int = 0
    public var inferredTokens: Int = 0
    public var totalTokens: Int = 0
    public var reportedUSD: Double = 0
    public var reportedTokens: Int = 0

    public init(usd: Double = 0, unpricedTokens: Int = 0, inferredTokens: Int = 0,
                totalTokens: Int = 0, reportedUSD: Double = 0, reportedTokens: Int = 0) {
        self.usd = usd
        self.unpricedTokens = unpricedTokens
        self.inferredTokens = inferredTokens
        self.totalTokens = totalTokens
        self.reportedUSD = reportedUSD
        self.reportedTokens = reportedTokens
    }

    public var isPartial: Bool { unpricedTokens > 0 }
    public var hasInferred: Bool { inferredTokens > 0 }

    public var coveragePercent: Int {
        // Partial coverage must never round up to 100%.
        min(isPartial ? 99 : 100, Int((coverage * 100).rounded()))
    }

    public var coverage: Double {
        totalTokens > 0 ? Double(totalTokens - unpricedTokens) / Double(totalTokens) : 1
    }

    public static func + (a: CostEstimate, b: CostEstimate) -> CostEstimate {
        CostEstimate(usd: a.usd + b.usd,
                     unpricedTokens: a.unpricedTokens + b.unpricedTokens,
                     inferredTokens: a.inferredTokens + b.inferredTokens,
                     totalTokens: a.totalTokens + b.totalTokens,
                     reportedUSD: a.reportedUSD + b.reportedUSD,
                     reportedTokens: a.reportedTokens + b.reportedTokens)
    }

    public static func += (a: inout CostEstimate, b: CostEstimate) { a = a + b }
}
