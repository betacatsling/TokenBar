import Foundation
import Testing
@testable import TokenBarCore

@Suite("Accounting, Ledger, Rolling 24h & Presentation")
struct AccountingTests {
    @Test("Deleted log retention across restart, clear, and restoration")
    func deletedLogRetention() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tokenbar-ledger-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let path = dir.appendingPathComponent("sessions/a.jsonl").path
        try FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true
        )
        try Data("first".utf8).write(to: URL(fileURLWithPath: path))

        let cacheURL = dir.appendingPathComponent("cache.sqlite")
        let cache = ScanCache(url: cacheURL)
        let event = UsageEventRecord(rid: "call-a", model: "m", day: "2026-09-30", tokens: TokenCounts(input: 100))
        _ = cache.events(for: path) { [event] }
        cache.save(force: true)

        try FileManager.default.removeItem(atPath: path)
        cache.save(force: true)
        #expect(cache.events(for: path) { [] }.reduce(0) { $0 + $1.tokens.total } == 100)

        let reloaded = ScanCache(url: cacheURL)
        #expect(reloaded.events(for: path) { [] }.first?.tokens.total == 100)

        reloaded.clear()
        reloaded.save(force: true)
        #expect(ScanCache(url: cacheURL).events(for: path) { [] }.first?.tokens.total == 100)
        #expect(reloaded.retainedPaths(under: dir.appendingPathComponent("other").path).isEmpty)

        try Data("different content".utf8).write(to: URL(fileURLWithPath: path))
        var updated = event
        updated.tokens.input = 150
        #expect(reloaded.events(for: path) { [updated] }.first?.tokens.total == 150)
    }

    @Test("Legacy cache decoding backward compatibility")
    func legacySchemaDecode() throws {
        let oldCounts = Data(#"{"input":2,"output":3,"cacheRead":4,"cacheWrite":5}"#.utf8)
        let counts = try JSONDecoder().decode(TokenCounts.self, from: oldCounts)
        #expect(counts.cacheWrite1h == 0)
        #expect(counts.total == 14)

        let legacyBucket = try JSONDecoder().decode(
            UsageBucket.self,
            from: Data(#"{"origin":"local","cli":"pi","model":"m","day":"2026-10-01","tokens":{"input":1,"output":2,"cacheRead":3,"cacheWrite":4},"isSidechain":false}"#.utf8)
        )
        #expect(legacyBucket.provider == nil && legacyBucket.reportedCostUSD == nil)

        let legacyEvent = try JSONDecoder().decode(
            UsageEventRecord.self,
            from: Data(#"{"rid":"r","model":"m","day":"2026-10-01","tokens":{"input":1},"isSidechain":false}"#.utf8)
        )
        #expect(legacyEvent.provider == nil && legacyEvent.tokens.cacheWrite1h == 0)
    }

    @Test("Billing ledger includes refunds and rejects duplicate invoice IDs")
    func billingLedgerValidation() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tokenbar-billing-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let bill = dir.appendingPathComponent("billing.json")
        let charges = [
            BillingCharge(id: "subscription", date: "2026-09-30", provider: "ChatGPT", label: "subscription", usd: 200),
            BillingCharge(id: "refund", date: "2026-09-30", provider: "gateway", label: "refund", usd: -10),
        ]
        try JSONEncoder().encode(charges).write(to: bill)
        #expect(BillingLedger.load(from: bill).usd(in: .all) == 190)

        try JSONEncoder().encode([charges[0], charges[0]]).write(to: bill)
        let invalid = BillingLedger.load(from: bill)
        #expect(invalid.charges.isEmpty && invalid.issue != nil)
    }

    @Test("Remote payload preserves billing metadata and hourly precision")
    func remoteWireMetadata() throws {
        let wire = Data(#"{"version":4,"host":"test","buckets":[{"cli":"gemini","model":"m","day":"2026-09-30","hour":14,"input":1,"output":2,"cacheRead":3,"cacheWrite":4,"cacheWrite1h":5,"sidechain":false,"provider":"google","reportedCostUSD":6,"costSource":"client-estimate","viaT3":true}]}"#.utf8)
        let decoded = try RemotePayload.decode(wire)
        #expect(decoded.count == 1)
        #expect(decoded[0].tokens.total == 15)
        #expect(decoded[0].reportedCostUSD == 6)
        #expect(decoded[0].provider == "google")
        #expect(decoded[0].hour == 14)
        #expect(decoded[0].viaT3 == true)
    }

    @Test("Rolling 24h window and cached UsageSnapshot recomputation across range switches")
    func rolling24hAndSnapshotCache() {
        let refDate = Calendar.current.date(from: DateComponents(year: 2026, month: 11, day: 23, hour: 11, minute: 30))!
        let snap = UsageSnapshot(
            range: .today,
            buckets: [
                UsageBucket(origin: .local, cli: .codex, model: "m", day: "2026-11-22", tokens: TokenCounts(input: 10), hour: 11),
                UsageBucket(origin: .local, cli: .codex, model: "m", day: "2026-11-22", tokens: TokenCounts(input: 20), hour: 12),
                UsageBucket(origin: .local, cli: .antigravity, model: "m", day: "2026-11-23", tokens: TokenCounts(input: 30), hour: 11),
                UsageBucket(origin: .local, cli: .codex, model: "m", day: "2026-11-23", tokens: TokenCounts(input: 40), hour: nil),
                UsageBucket(origin: .local, cli: .codex, model: "m", day: "2026-11-22", tokens: TokenCounts(input: 50), hour: nil),
            ],
            pricing: Pricing(), remoteStatus: .idle, remoteAsOf: nil,
            scannedAt: refDate, scanDuration: 0, includeSidechain: false
        )
        let hourly = snap.hourlyStacks(hours: 24, endingAt: refDate)
        #expect(hourly.count == 24)
        #expect(hourly.first?.day == "2026-11-22 12")
        #expect(hourly.first?.total == 20)
        #expect(hourly.last?.day == "2026-11-23 11")
        #expect(hourly.last?.total == 30)
        #expect(hourly.reduce(0) { $0 + $1.total } == 50)
        #expect(snap.totalTokens == 90)
        #expect(snap.rolling24HourTokens == 90)
        #expect(snap.byCLI.reduce(0) { $0 + $1.total } == 90)

        let cleanSnap = UsageSnapshot(
            range: .today,
            buckets: [
                UsageBucket(origin: .local, cli: .codex, model: "m", day: "2026-11-22", tokens: TokenCounts(input: 10), hour: 11),
                UsageBucket(origin: .local, cli: .codex, model: "m", day: "2026-11-22", tokens: TokenCounts(input: 20), hour: 12),
                UsageBucket(origin: .local, cli: .antigravity, model: "m", day: "2026-11-23", tokens: TokenCounts(input: 30), hour: 11),
                UsageBucket(origin: .local, cli: .codex, model: "m", day: "2026-11-23", tokens: TokenCounts(input: 15), hour: 12),
            ],
            pricing: Pricing(), remoteStatus: .idle, remoteAsOf: nil,
            scannedAt: refDate, scanDuration: 0, includeSidechain: false
        )
        let cleanHourly = cleanSnap.hourlyStacks(hours: 24)
        var weekSnap = cleanSnap
        weekSnap.range = .week
        #expect(TimeRange.today.displayName == "近 24 小时")
        #expect(cleanSnap.totalTokens == 50)
        #expect(cleanSnap.totalTokens == cleanHourly.reduce(0) { $0 + $1.total })
        #expect(cleanSnap.byCLI.reduce(0) { $0 + $1.total } == 50)
        #expect(weekSnap.totalTokens == 75)
        #expect(weekSnap.rolling24HourTokens == 50)
        #expect(weekSnap.allTimeTokens == 75)
    }

    @Test("Trend series matches each time range and scales all-time granularity")
    func trendSeriesByRange() {
        let refDate = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 7, hour: 15, minute: 30))!

        func makeSnap(range: TimeRange, buckets: [UsageBucket]) -> UsageSnapshot {
            UsageSnapshot(
                range: range,
                buckets: buckets,
                pricing: Pricing(), remoteStatus: .idle, remoteAsOf: nil,
                scannedAt: refDate, scanDuration: 0, includeSidechain: false
            )
        }

        // 1. 24h / 7d / 30d fixed windows match each range's totals.
        var snap = makeSnap(range: .today, buckets: [
            UsageBucket(origin: .local, cli: .codex, model: "m", day: "2026-12-07", tokens: TokenCounts(input: 100), hour: 15),
            UsageBucket(origin: .local, cli: .claudeCode, model: "m", day: "2026-12-01", tokens: TokenCounts(input: 200), hour: 10),
            UsageBucket(origin: .local, cli: .claudeCode, model: "m", day: "2026-11-30", tokens: TokenCounts(input: 300), hour: 10),
            UsageBucket(origin: .local, cli: .gemini, model: "m", day: "2026-11-08", tokens: TokenCounts(input: 400), hour: 10),
            UsageBucket(origin: .local, cli: .gemini, model: "m", day: "2026-11-07", tokens: TokenCounts(input: 500), hour: 10),
        ])
        #expect(snap.trendSeries.granularity == .hourly)
        #expect(snap.trendSeries.slots.count == 24)
        #expect(snap.trendSeries.slots.reduce(0) { $0 + $1.total } == 100)

        snap.range = .week
        #expect(snap.trendSeries.granularity == .daily)
        #expect(snap.trendSeries.slots.count == 7)
        #expect(snap.trendSeries.slots.first?.day == "2026-12-01")
        #expect(snap.trendSeries.slots.last?.day == "2026-12-07")
        #expect(snap.trendSeries.slots.reduce(0) { $0 + $1.total } == snap.totalTokens)
        #expect(snap.trendSeries.slots.reduce(0) { $0 + $1.total } == 300)

        snap.range = .month
        #expect(snap.trendSeries.granularity == .daily)
        #expect(snap.trendSeries.slots.count == 30)
        #expect(snap.trendSeries.slots.first?.day == "2026-11-08")
        #expect(snap.trendSeries.slots.last?.day == "2026-12-07")
        #expect(snap.trendSeries.slots.reduce(0) { $0 + $1.total } == snap.totalTokens)
        #expect(snap.trendSeries.slots.reduce(0) { $0 + $1.total } == 1000)

        // 2. All-time short span (<= 45 days) stays daily and includes every day from earliest usage.
        snap.range = .all
        #expect(snap.trendSeries.granularity == .daily)
        #expect(snap.trendSeries.spanDays == 31)
        #expect(snap.trendSeries.slots.count == 31)
        #expect(snap.trendSeries.slots.first?.day == "2026-11-07")
        #expect(snap.trendSeries.slots.last?.day == "2026-12-07")
        #expect(snap.trendSeries.slots.reduce(0) { $0 + $1.total } == snap.allTimeTokens)

        // 3. All-time empty snapshot has 0 spanDays and 1 placeholder slot for today.
        let emptyAll = makeSnap(range: .all, buckets: [])
        #expect(emptyAll.trendSeries.granularity == .daily)
        #expect(emptyAll.trendSeries.spanDays == 0)
        #expect(emptyAll.trendSeries.slots.count == 1)
        #expect(emptyAll.trendSeries.slots.first?.day == "2026-12-07")

        // 4. All-time medium span (190 days: 2026-06-01 .. 2026-12-07) groups by ISO weeks.
        let mediumAll = makeSnap(range: .all, buckets: [
            UsageBucket(origin: .local, cli: .codex, model: "m", day: "2026-06-01", tokens: TokenCounts(input: 10)),
            UsageBucket(origin: .local, cli: .claudeCode, model: "m", day: "2026-06-07", tokens: TokenCounts(input: 20)),
            UsageBucket(origin: .local, cli: .codex, model: "m", day: "2026-12-07", tokens: TokenCounts(input: 30)),
        ])
        #expect(mediumAll.trendSeries.granularity == .weekly)
        #expect(mediumAll.trendSeries.spanDays == 190)
        #expect(mediumAll.trendSeries.slots.count == 28)
        #expect(mediumAll.trendSeries.slots.first?.day == "2026-06-01")
        #expect(mediumAll.trendSeries.slots.first?.total == 30)
        #expect(mediumAll.trendSeries.slots.last?.day == "2026-12-07")
        #expect(mediumAll.trendSeries.slots.last?.total == 30)
        #expect(mediumAll.trendSeries.slots.reduce(0) { $0 + $1.total } == 60)

        // 5. All-time multi-year span (> 52 weeks) groups by calendar month.
        let longAll = makeSnap(range: .all, buckets: [
            UsageBucket(origin: .local, cli: .codex, model: "m", day: "2025-06-15", tokens: TokenCounts(input: 70)),
            UsageBucket(origin: .local, cli: .claudeCode, model: "m", day: "2026-12-07", tokens: TokenCounts(input: 80)),
        ])
        #expect(longAll.trendSeries.granularity == .monthly)
        #expect(longAll.trendSeries.slots.count == 19)
        #expect(longAll.trendSeries.slots.first?.day == "2025-06")
        #expect(longAll.trendSeries.slots.first?.total == 70)
        #expect(longAll.trendSeries.slots.last?.day == "2026-12")
        #expect(longAll.trendSeries.slots.last?.total == 80)
        #expect(longAll.trendSeries.slots.reduce(0) { $0 + $1.total } == 150)

        // 6. Week & month title formatting relative to reference date.
        #expect(Fmt.weekTitle("2026-12-07", asOf: refDate) == "本周（12/7）")
        #expect(Fmt.weekTitle("2026-11-30", asOf: refDate) == "11/30–12/6")
        #expect(Fmt.weekTitle("2025-12-29", asOf: refDate) == "2025/12/29–2026/1/4")
        #expect(Fmt.monthTitle("2026-12", asOf: refDate) == "本月")
        #expect(Fmt.monthTitle("2025-06", asOf: refDate) == "2025年6月")
        #expect(Fmt.dayTitle("2025-12-20", asOf: refDate) == "2025年12月20日 周六")
    }

    @Test("Shared presentation formatting produces consistent cost and status labels")
    func sharedPresentation() {
        let unpriced = CostEstimate(usd: 0, unpricedTokens: 1000, inferredTokens: 0, totalTokens: 1000)
        #expect(Presentation.costLabel(unpriced) == "未计价")
        #expect(Fmt.detailedUSD(1220.3456) == "$1,220.35")
        #expect(Fmt.detailedUSD(0.003) == "$0.003")
        #expect(Presentation.costDetail(CostEstimate(unpricedTokens: 1, totalTokens: 1000)) == "99% 已计价")
        #expect(Presentation.costDetail(CostEstimate(unpricedTokens: 999, totalTokens: 1000)) == "<1% 已计价")
        let row = BreakdownRow(id: "m", title: "m", subtitle: "Codex CLI",
                               tokens: TokenCounts(input: 10, output: 15, cacheRead: 75),
                               cost: CostEstimate(), cli: .codex)
        #expect(Presentation.modelSubtitle(row) == "Codex CLI · 缓存读取 75%")

        let inferredPartial = CostEstimate(usd: 12.34, unpricedTokens: 500, inferredTokens: 200, totalTokens: 1000)
        #expect(Presentation.costLabel(inferredPartial) == "~ $12.34+")
        #expect(Presentation.costDetail(inferredPartial).contains("50% 已计价"))
        #expect(Presentation.costDetail(inferredPartial).contains("20% 估算费率"))
        #expect(Presentation.costHelp(inferredPartial).contains("kimi-k3"))
    }
}
