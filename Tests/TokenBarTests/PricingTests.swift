import Foundation
import Testing
@testable import TokenBarCore

@Suite("Pricing Rules, Overrides, Aliases & Single-Lookup Estimation")
struct PricingTests {
    private func near(_ value: Double?, _ expected: Double) -> Bool {
        guard let value else { return false }
        return abs(value - expected) < 1e-9
    }

    @Test("GPT-6.3 Astra uses OpenAI rates and explicit tiers, never aggregate size")
    func astraPricing() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let pricing = Pricing.loadDefault(overridesURL: url)
        let model = "gpt-6.3-astra"
        let standard = ModelPrice(input: 8, output: 40, cacheRead: 0.4, cacheWrite: 10)
        #expect(pricing.price(for: model, provider: "openai") == standard)
        #expect(pricing.price(for: "openai/gpt-6.3-astra") == standard)
        #expect(pricing.price(for: model, provider: "gateway") == nil)
        #expect(pricing.price(for: model, speed: "ultrafast") == nil)
        #expect(pricing.price(for: model, serviceTier: "batch", speed: "fast") == nil)
        #expect(pricing.price(for: model, pricingTier: "above-272k")
                == ModelPrice(input: 16, output: 60, cacheRead: 0.8, cacheWrite: 20))
        let tokens = TokenCounts(input: 1_000_000, output: 100_000, cacheRead: 5_000_000, cacheWrite: 200_000)
        #expect(near(pricing.cost(of: tokens, model: model), 16))
        #expect(near(pricing.cost(of: tokens, model: model, serviceTier: "priority", speed: "fast"), 32))
        #expect(near(pricing.cost(of: tokens, model: model, pricingTier: "long-context", serviceTier: "batch"), 15))
        #expect(pricing.cost(of: TokenCounts(cacheWrite1h: 1), model: model) == nil)
    }

    @Test("Pricing catalog, Claude modifiers, bare aliases, overrides, and single-lookup estimate")
    func pricingMatrix() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tokenbar-pricing-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let million = TokenCounts(input: 1_000_000, output: 1_000_000,
                                  cacheRead: 1_000_000, cacheWrite: 1_000_000, cacheWrite1h: 1_000_000)

        let defaultPricing = Pricing.loadDefault(overridesURL: dir.appendingPathComponent("missing.json"))
        #expect(near(defaultPricing.cost(of: million, model: "claude-opus-5"), 46.75))
        #expect(near(defaultPricing.cost(of: million, model: "claude-fable-5-1"), 92.75))
        #expect(near(defaultPricing.price(for: "claude-sonnet-5")?.input, 2))
        #expect(near(defaultPricing.cost(of: million, model: "claude-opus-5[1m]"), 46.75))
        #expect(near(defaultPricing.cost(of: million, model: "claude-opus-5", speed: "fast", inferenceGeo: "us"), 102.85))
        #expect(near(defaultPricing.cost(of: million, model: "claude-fable-5-1", pricingTier: "long-context", serviceTier: "batch", inferenceGeo: "us"), 51.0125))
        #expect(defaultPricing.price(for: "claude-opus-5", serviceTier: "batch", speed: "fast") == nil)
        #expect(defaultPricing.price(for: "claude-opus-4-7", speed: "fast") == nil)
        #expect(near(defaultPricing.price(for: "claude-opus-4-6", speed: "fast")?.input, 5))
        #expect(defaultPricing.price(for: "claude-opus-99-latest") == nil)
        #expect(defaultPricing.price(for: "claude-opus-5", provider: "vertex_ai", speed: "fast") == nil)

        let standard = ModelPrice(input: 1, output: 2, cacheRead: 0.1, cacheWrite: 1.25)
        let gateway = ModelPrice(input: 9, output: 10, cacheRead: 8, cacheWrite: 7, cacheWrite1h: 6)
        let free = ModelPrice(input: 0, output: 0, cacheRead: 0, cacheWrite: 0, cacheWrite1h: 0)
        let inferred = ModelPrice(input: 3, output: 15, cacheRead: 0.3, cacheWrite: 0, isInferred: true)

        let p = Pricing(
            table: [
                "m": standard,
                "a/conflict": standard,
                "b/conflict": gateway,
                "a/same": standard,
                "b/same": standard,
                "free": free,
                "swe-2": inferred,
            ],
            providerPrices: ["gateway/m": gateway, "gateway/exclusive": gateway]
        )

        #expect(near(p.cost(of: TokenCounts(input: 1_000_000), model: "m"), 1))
        #expect(near(p.cost(of: million, model: "m", provider: "gateway"), 40))
        #expect(p.price(for: "exclusive") == nil)
        #expect(p.price(for: "conflict") == nil)
        #expect(p.price(for: "same") == standard)
        #expect(p.price(for: "other/m") == nil)
        #expect(near(p.cost(of: million, model: "free"), 0))
        #expect(p.cost(of: million, model: "m") == nil) // missing cacheWrite1h rate

        // Batch estimation with reported cost, unpriced tokens, and inferred tokens.
        var b = UsageBucket(origin: .local, cli: .pi, model: "m", day: "2026-10-01", tokens: TokenCounts(input: 1_000_000))
        #expect(mergeBuckets([b, b]).first?.reportedCostUSD == nil)
        b.reportedCostUSD = 7
        b.costSource = "client-reported-estimate"
        let merged = mergeBuckets([b, b])[0]
        #expect(near(merged.reportedCostUSD, 14))

        let sweBucket = UsageBucket(origin: .local, cli: .devin, model: "swe-2", day: "2026-10-01", tokens: TokenCounts(input: 1_000_000))
        let unknownBucket = UsageBucket(origin: .local, cli: .devin, model: "unpriced", day: "2026-10-01", tokens: TokenCounts(input: 500_000))
        let est = p.estimate([merged, sweBucket, unknownBucket])
        #expect(near(est.usd, 5.0)) // 2.0 from merged + 3.0 from swe-2
        #expect(near(est.reportedUSD, 14.0))
        #expect(est.reportedTokens == 2_000_000)
        #expect(est.inferredTokens == 1_000_000)
        #expect(est.unpricedTokens == 500_000)
        #expect(est.hasInferred)
        #expect(est.isPartial)

        // Dimension separation during mergeBuckets.
        for field in ["provider", "pricingTier", "serviceTier", "speed", "inferenceGeo", "costSource"] {
            var other = b
            switch field {
            case "provider": other.provider = "gateway"
            case "pricingTier": other.pricingTier = "long-context"
            case "serviceTier": other.serviceTier = "batch"
            case "speed": other.speed = "fast"
            case "inferenceGeo": other.inferenceGeo = "us"
            default: other.costSource = "other-estimate"
            }
            #expect(mergeBuckets([b, other]).count == 2)
        }

        // Dated overrides & validation issues.
        let overrides = [
            PriceOverride(model: "m", price: gateway, provider: "gateway",
                          pricingTier: "long-context", serviceTier: "priority",
                          speed: "fast", inferenceGeo: "us",
                          effectiveFrom: "2026-09-01", effectiveUntil: "2026-09-30")
        ]
        let tierPricing = Pricing(table: ["m": standard], overrides: overrides)
        #expect(near(tierPricing.cost(of: million, model: "m", provider: "gateway",
                                      pricingTier: "long-context", serviceTier: "priority",
                                      speed: "fast", inferenceGeo: "us", day: "2026-09-30"), 40))
        #expect(tierPricing.price(for: "m", provider: "gateway",
                                  pricingTier: "long-context", serviceTier: "priority",
                                  speed: "fast", inferenceGeo: "us", day: "2026-10-01") == nil)

        let overrideURL = dir.appendingPathComponent("overrides.json")
        try JSONEncoder().encode(overrides).write(to: overrideURL)
        #expect(near(Pricing.loadDefault(overridesURL: overrideURL).price(
            for: "m", provider: "gateway", pricingTier: "long-context",
            serviceTier: "priority", speed: "fast", inferenceGeo: "us", day: "2026-09-01"
        )?.input, 9))

        try Data("broken".utf8).write(to: overrideURL)
        #expect(!Pricing.loadDefault(overridesURL: overrideURL).issues.isEmpty)

        var invalid = overrides[0]
        invalid.currency = "EUR"
        try JSONEncoder().encode([invalid]).write(to: overrideURL)
        #expect(!Pricing.loadDefault(overridesURL: overrideURL).issues.isEmpty)

        invalid.currency = "USD"
        invalid.effectiveFrom = "2026-02-31"
        try JSONEncoder().encode([invalid]).write(to: overrideURL)
        #expect(!Pricing.loadDefault(overridesURL: overrideURL).issues.isEmpty)
    }
}
