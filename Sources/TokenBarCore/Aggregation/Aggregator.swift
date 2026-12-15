import Foundation

/// Which time window the popover is showing.
///
/// `.today` keeps the `"today"` rawValue for saved settings and CLI/Raycast JSON
/// compatibility, but represents the rolling last 24 local clock hours.
public enum TimeRange: String, CaseIterable, Identifiable {
    case today, week, month, all

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .today: return "近 24 小时"
        case .week: return "7 天"
        case .month: return "30 天"
        case .all: return "全部"
        }
    }

    /// Days included, or nil for "all time".
    public var days: Int? {
        switch self {
        case .today: return 1
        case .week: return 7
        case .month: return 30
        case .all: return nil
        }
    }

    /// Rolling clock hours included for sub-day windows, or nil for day-based ranges.
    public var rollingHours: Int? {
        switch self {
        case .today: return 24
        case .week, .month, .all: return nil
        }
    }

    public func contains(day: String, today: String) -> Bool {
        guard let limit = days else { return true }
        guard let end = DayFormatter.parseDay(today),
              let cutoff = DayFormatter.recentDays(limit, endingAt: end).first else { return false }
        return day >= cutoff && day <= today
    }

    public func contains(day: String, asOf date: Date) -> Bool {
        guard let limit = days else { return true }
        let recent = DayFormatter.recentDays(limit, endingAt: date)
        guard let cutoff = recent.first, let endDay = recent.last else { return true }
        return day >= cutoff && day <= endDay
    }

    /// Filters buckets belonging to this range as of `date`.
    public func filter(_ buckets: [UsageBucket], asOf date: Date = Date()) -> [UsageBucket] {
        if let hours = rollingHours {
            let hourWindow = Set(DayFormatter.recentHours(hours, endingAt: date))
            let fallbackDay = DayFormatter.dayString(from: date)
            return buckets.filter { bucket in
                if let hour = bucket.hour {
                    return hourWindow.contains(DayFormatter.hourKey(day: bucket.day, hour: hour))
                }
                return bucket.day == fallbackDay
            }
        }
        guard let limit = days else { return buckets }
        let recent = DayFormatter.recentDays(limit, endingAt: date)
        guard let cutoff = recent.first, let endDay = recent.last else { return buckets }
        return buckets.filter { $0.day >= cutoff && $0.day <= endDay }
    }
}

/// A labelled total used by the breakdown lists.
public struct BreakdownRow: Identifiable {
    public var id: String
    public var title: String
    public var subtitle: String?
    public var tokens: TokenCounts
    public var cost: CostEstimate
    public var cli: CLIKind?

    public var total: Int { tokens.total }

    public init(id: String, title: String, subtitle: String?,
                tokens: TokenCounts, cost: CostEstimate, cli: CLIKind?) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.tokens = tokens
        self.cost = cost
        self.cli = cli
    }
}

/// Slot granularity for the trend bar chart.
public enum TrendGranularity: Equatable {
    case hourly
    case daily
    case weekly
    case monthly
}

/// A ready-to-render bar chart series matching a `TimeRange`.
public struct TrendSeries: Equatable {
    public let range: TimeRange
    public let granularity: TrendGranularity
    public let slots: [DayStack]
    /// Number of calendar days covered by this series (`0` when `.all` has no usage yet).
    public let spanDays: Int
    /// Snapshot reference date used for relative axis and hover labels.
    public let referenceDate: Date

    public init(range: TimeRange, granularity: TrendGranularity, slots: [DayStack],
                spanDays: Int, referenceDate: Date) {
        self.range = range
        self.granularity = granularity
        self.slots = slots
        self.spanDays = spanDays
        self.referenceDate = referenceDate
    }
}

/// The fully-computed view model the popover renders.
///
/// Derived metrics (`activeBuckets`, `totalTokens`, `totalCost`, `byCLI`,
/// `byEntry`, `byOrigin`, `byModel`, `rolling24HourTokens`, `allTimeTokens`,
/// `trendSeries`) are precomputed on creation and recomputed only when
/// underlying inputs mutate, avoiding repeated filtering and price lookups
/// during SwiftUI redraws.
public struct UsageSnapshot {
    /// Maximum calendar span rendered at daily granularity for `.all` before stepping up to weeks.
    public static let allTimeDailyLimit = 45
    /// Maximum weekly column count rendered for `.all` before stepping up to months.
    public static let allTimeWeeklyLimit = 52

    private struct Derived {
        var activeBuckets: [UsageBucket]
        var rolling24HourTokens: Int
        var allTimeTokens: Int
        var totalTokens: Int
        var totalCost: CostEstimate
        var byCLI: [BreakdownRow]
        var byEntry: [BreakdownRow]
        var byOrigin: [BreakdownRow]
        var byModelAll: [BreakdownRow]
        var byModelByCLI: [CLIKind: [BreakdownRow]]
        var trendSeries: TrendSeries

        private struct Totals {
            var tokens = TokenCounts.zero
            var cost = CostEstimate()
            var firstCLI: CLIKind?
            var mixed = false
            var uniqueCLI: CLIKind? { mixed ? nil : firstCLI }

            mutating func add(_ bucket: UsageBucket, _ estimate: CostEstimate) {
                tokens += bucket.tokens
                cost += estimate
                if let firstCLI { mixed = mixed || firstCLI != bucket.cli } else { firstCLI = bucket.cli }
            }

            func row(id: String, title: String, subtitle: String? = nil, cli: CLIKind? = nil) -> BreakdownRow {
                BreakdownRow(id: id, title: title, subtitle: subtitle, tokens: tokens, cost: cost, cli: cli)
            }
        }

        private static func sorted(_ rows: [BreakdownRow]) -> [BreakdownRow] {
            rows.sorted { $0.total == $1.total ? $0.id < $1.id : $0.total > $1.total }
        }

        static func compute(range: TimeRange,
                            buckets: [UsageBucket],
                            pricing: Pricing,
                            scannedAt: Date,
                            remoteHost: String) -> Derived {
            let active = range.filter(buckets, asOf: scannedAt)
            let rolling24: Int
            if range == .today {
                rolling24 = active.reduce(0) { $0 + $1.tokens.total }
            } else {
                rolling24 = TimeRange.today.filter(buckets, asOf: scannedAt).reduce(0) { $0 + $1.tokens.total }
            }
            let allTime = buckets.reduce(0) { $0 + $1.tokens.total }
            var cost = CostEstimate()
            var cliTotals: [CLIKind: Totals] = [:]
            var entryTotals: [String: Totals] = [:]
            var originTotals: [Origin: Totals] = [:]
            var modelTotals: [String: Totals] = [:]
            var cliModels: [CLIKind: [String: Totals]] = [:]
            pricing.forEachEstimate(in: active) { b, estimate in
                cost += estimate
                cliTotals[b.cli, default: Totals()].add(b, estimate)
                let entry = b.viaT3 == true ? "t3-code" : b.cli.rawValue
                entryTotals[entry, default: Totals()].add(b, estimate)
                originTotals[b.origin, default: Totals()].add(b, estimate)
                modelTotals[b.model, default: Totals()].add(b, estimate)
                cliModels[b.cli, default: [:]][b.model, default: Totals()].add(b, estimate)
            }

            func modelRows(_ models: [String: Totals]) -> [BreakdownRow] {
                sorted(models.map { model, totals in
                    totals.row(id: model, title: model, subtitle: totals.uniqueCLI?.displayName, cli: totals.uniqueCLI)
                })
            }
            let byCLI = sorted(cliTotals.map { cli, sums in sums.row(id: cli.rawValue, title: cli.displayName, cli: cli) })
            let byEntry = sorted(entryTotals.map { entry, sums in
                let cli = CLIKind(rawValue: entry)
                return sums.row(id: entry, title: cli?.displayName ?? "T3 Code", cli: cli)
            })
            let byOrigin = sorted(originTotals.map { origin, sums in
                sums.row(id: origin.rawValue, title: origin.displayName(remoteHost: remoteHost))
            })

            return Derived(
                activeBuckets: active,
                rolling24HourTokens: rolling24,
                allTimeTokens: allTime,
                totalTokens: cost.totalTokens,
                totalCost: cost,
                byCLI: byCLI,
                byEntry: byEntry,
                byOrigin: byOrigin,
                byModelAll: modelRows(modelTotals),
                byModelByCLI: cliModels.mapValues(modelRows),
                trendSeries: UsageSnapshot.buildTrendSeries(range: range, buckets: buckets, endingAt: scannedAt)
            )
        }
    }

    public var range: TimeRange { didSet { if range != oldValue { recompute() } } }
    public var buckets: [UsageBucket] { didSet { recompute() } }
    public var pricing: Pricing { didSet { recompute() } }
    public var remoteStatus: RemoteStatus
    public var remoteAsOf: Date?
    public var scannedAt: Date { didSet { recompute() } }
    public var scanDuration: TimeInterval
    public var includeSidechain: Bool
    public var remoteHost: String { didSet { if remoteHost != oldValue { recompute() } } }
    public var coverage: CoverageReport
    public var billing: BillingLedger

    private var derived: Derived

    public init(range: TimeRange,
                buckets: [UsageBucket],
                pricing: Pricing,
                remoteStatus: RemoteStatus,
                remoteAsOf: Date?,
                scannedAt: Date,
                scanDuration: TimeInterval,
                includeSidechain: Bool,
                remoteHost: String = "",
                coverage: CoverageReport = CoverageReport(),
                billing: BillingLedger = BillingLedger()) {
        self.range = range
        self.buckets = buckets
        self.pricing = pricing
        self.remoteStatus = remoteStatus
        self.remoteAsOf = remoteAsOf
        self.scannedAt = scannedAt
        self.scanDuration = scanDuration
        self.includeSidechain = includeSidechain
        self.remoteHost = remoteHost
        self.coverage = coverage
        self.billing = billing
        self.derived = Derived.compute(range: range, buckets: buckets, pricing: pricing,
                                       scannedAt: scannedAt, remoteHost: remoteHost)
    }

    private mutating func recompute() {
        derived = Derived.compute(range: range, buckets: buckets, pricing: pricing,
                                  scannedAt: scannedAt, remoteHost: remoteHost)
    }

    public static let empty = UsageSnapshot(
        range: .today, buckets: [], pricing: Pricing(), remoteStatus: .idle,
        remoteAsOf: nil, scannedAt: Date(), scanDuration: 0, includeSidechain: false
    )

    public var activeBuckets: [UsageBucket] { derived.activeBuckets }
    public var rolling24HourTokens: Int { derived.rolling24HourTokens }
    public var totalTokens: Int { derived.totalTokens }
    public var totalCost: CostEstimate { derived.totalCost }
    public var byCLI: [BreakdownRow] { derived.byCLI }
    public var byEntry: [BreakdownRow] { derived.byEntry }
    public var byOrigin: [BreakdownRow] { derived.byOrigin }
    public var allTimeTokens: Int { derived.allTimeTokens }
    public var trendSeries: TrendSeries { derived.trendSeries }

    public func byModel(cli: CLIKind? = nil) -> [BreakdownRow] {
        if let cli { return derived.byModelByCLI[cli] ?? [] }
        return derived.byModelAll
    }

    /// Daily totals for the sparkline, oldest first.
    public func dailySeries(days: Int = 14) -> [Int] {
        let wanted = DayFormatter.recentDays(days, endingAt: scannedAt)
        var totals: [String: Int] = [:]
        for b in buckets { totals[b.day, default: 0] += b.tokens.total }
        return wanted.map { totals[$0] ?? 0 }
    }

    /// Per-CLI daily totals for the trend chart, oldest first.
    public func dailyStacks(days: Int = 14, endingAt date: Date? = nil) -> [DayStack] {
        Self.dailyStacks(days: days, buckets: buckets, endingAt: date ?? scannedAt)
    }

    /// Per-CLI hourly totals for the rolling last `hours` local clock hours, oldest first.
    public func hourlyStacks(hours: Int = 24, endingAt date: Date? = nil) -> [DayStack] {
        Self.hourlyStacks(hours: hours, buckets: buckets, endingAt: date ?? scannedAt)
    }

    /// Computes the trend bar series matching `range` (defaulting to the snapshot's active range).
    ///
    /// - `.today`: rolling 24 hourly bars
    /// - `.week`: last 7 daily bars
    /// - `.month`: last 30 daily bars
    /// - `.all`: full history from the earliest usage day through `date`, automatically choosing
    ///   daily (≤ 45 days), weekly (≤ 52 weeks), or monthly granularity so bars remain legible.
    public func trendSeries(for range: TimeRange? = nil, endingAt date: Date? = nil) -> TrendSeries {
        let targetRange = range ?? self.range
        if targetRange == self.range, date == nil {
            return derived.trendSeries
        }
        return Self.buildTrendSeries(range: targetRange, buckets: buckets, endingAt: date ?? scannedAt)
    }

    private static func dailyStacks(days: Int, buckets: [UsageBucket], endingAt date: Date) -> [DayStack] {
        let wanted = DayFormatter.recentDays(days, endingAt: date)
        let window = Set(wanted)
        var acc: [String: [CLIKind: Int]] = [:]
        for b in buckets where window.contains(b.day) {
            acc[b.day, default: [:]][b.cli, default: 0] += b.tokens.total
        }
        return wanted.map { DayStack(day: $0, parts: acc[$0] ?? [:]) }
    }

    private static func hourlyStacks(hours: Int, buckets: [UsageBucket], endingAt date: Date) -> [DayStack] {
        let wanted = DayFormatter.recentHours(hours, endingAt: date)
        let window = Set(wanted)
        var acc: [String: [CLIKind: Int]] = [:]
        for b in buckets {
            guard let hour = b.hour else { continue }
            let key = DayFormatter.hourKey(day: b.day, hour: hour)
            guard window.contains(key) else { continue }
            acc[key, default: [:]][b.cli, default: 0] += b.tokens.total
        }
        return wanted.map { DayStack(day: $0, parts: acc[$0] ?? [:]) }
    }

    private static func buildTrendSeries(range: TimeRange, buckets: [UsageBucket], endingAt date: Date) -> TrendSeries {
        switch range {
        case .today:
            let slots = hourlyStacks(hours: 24, buckets: buckets, endingAt: date)
            return TrendSeries(range: .today, granularity: .hourly, slots: slots,
                               spanDays: 1, referenceDate: date)
        case .week:
            let slots = dailyStacks(days: 7, buckets: buckets, endingAt: date)
            return TrendSeries(range: .week, granularity: .daily, slots: slots,
                               spanDays: slots.count, referenceDate: date)
        case .month:
            let slots = dailyStacks(days: 30, buckets: buckets, endingAt: date)
            return TrendSeries(range: .month, granularity: .daily, slots: slots,
                               spanDays: slots.count, referenceDate: date)
        case .all:
            let todayDay = DayFormatter.dayString(from: date)
            var byDay: [String: [CLIKind: Int]] = [:]
            for b in buckets where b.tokens.total > 0 {
                byDay[b.day, default: [:]][b.cli, default: 0] += b.tokens.total
            }
            let validDays = byDay.keys.filter { DayFormatter.parseDay($0) != nil }
            guard let earliestDay = validDays.min(), let latestBucketDay = validDays.max() else {
                return TrendSeries(range: .all, granularity: .daily,
                                   slots: [DayStack(day: todayDay, parts: [:])],
                                   spanDays: 0, referenceDate: date)
            }
            let endDay = max(todayDay, latestBucketDay)
            let allDays = DayFormatter.days(from: earliestDay, to: endDay)
            let spanDays = allDays.count

            if spanDays <= allTimeDailyLimit {
                let slots = allDays.map { DayStack(day: $0, parts: byDay[$0] ?? [:]) }
                return TrendSeries(range: .all, granularity: .daily, slots: slots,
                                   spanDays: spanDays, referenceDate: date)
            }

            let allWeeks = DayFormatter.weekStarts(from: earliestDay, to: endDay)
            if allWeeks.count <= allTimeWeeklyLimit {
                var byWeek: [String: [CLIKind: Int]] = [:]
                for day in validDays {
                    guard let week = DayFormatter.weekStart(forDay: day),
                          let parts = byDay[day] else { continue }
                    for (cli, count) in parts {
                        byWeek[week, default: [:]][cli, default: 0] += count
                    }
                }
                let slots = allWeeks.map { DayStack(day: $0, parts: byWeek[$0] ?? [:]) }
                return TrendSeries(range: .all, granularity: .weekly, slots: slots,
                                   spanDays: spanDays, referenceDate: date)
            }

            let allMonths = DayFormatter.months(from: earliestDay, to: endDay)
            var byMonth: [String: [CLIKind: Int]] = [:]
            for day in validDays {
                guard let month = DayFormatter.monthKey(forDay: day),
                      let parts = byDay[day] else { continue }
                for (cli, count) in parts {
                    byMonth[month, default: [:]][cli, default: 0] += count
                }
            }
            let slots = allMonths.map { DayStack(day: $0, parts: byMonth[$0] ?? [:]) }
            return TrendSeries(range: .all, granularity: .monthly, slots: slots,
                               spanDays: spanDays, referenceDate: date)
        }
    }
}

// MARK: - Aggregation entry point

/// Runs every collector and produces a snapshot.
public final class Aggregator {
    private var store: ScanCache?
    private var cache: ScanCache {
        if let store { return store }
        let created = ScanCache()
        store = created
        return created
    }
    private let scanLock = NSLock()
    private let localScanner: ((ScanCache, Bool, Bool) -> (buckets: [UsageBucket], duration: TimeInterval))?
    public let remote: RemoteCollector
    private var pricing: Pricing
    private var coverage = CoverageReport()
    private var billing = BillingLedger()
    private let stateLock = NSLock()

    public init(cache: ScanCache? = nil,
                remote: RemoteCollector = RemoteCollector(),
                pricing: Pricing = Pricing.loadDefault(),
                localScanner: ((ScanCache, Bool, Bool) -> (buckets: [UsageBucket], duration: TimeInterval))? = nil) {
        self.remote = remote
        self.pricing = pricing
        self.store = cache
        self.localScanner = localScanner
    }

    /// Local collectors, in display order.
    private var localCollectors: [Collector] {
        [ClaudeCodeCollector(), DevinCollector(), PiCollector(),
         GeminiCollector(), OpenCodeCollector(), MagpieCollector()]
    }

    /// Scans the local machine. Safe to call off the main thread.
    public func scanLocal(includeSidechain: Bool, forceSaveCache: Bool = false) -> (buckets: [UsageBucket], duration: TimeInterval) {
        scanLock.lock(); defer { scanLock.unlock() }
        if let localScanner {
            return localScanner(cache, includeSidechain, forceSaveCache)
        }
        return autoreleasepool {
            let start = Date()
            var all: [UsageBucket] = []

            let codex = CodexCollector()
            let native = codex.collectSessions(cache: cache, t3IDs: SessionUsageCollector.t3CodexIDs())
            let sessions = SessionUsageCollector.collect(cache: cache, coveredCodexIDs: native.coveredIDs)
            all += native.buckets + sessions.buckets

            for collector in localCollectors {
                all += collector.collect(cache: cache)
            }

            let freshPricing = Pricing.loadDefault()
            var freshCoverage = CoverageReport.inspect(cache: cache)
            freshCoverage.issues += freshPricing.issues
            freshCoverage.issues += sessions.issues
            let gateway = MagpieCollector().scanDiagnostics(cache: cache)
            if gateway.ambiguousMirrors > 0 {
                freshCoverage.issues.append("Magpie 的 \(gateway.ambiguousMirrors) 条 CLI 镜像／来源不明记录未重复加入")
            }
            if gateway.malformedRecords > 0 {
                freshCoverage.issues.append("Magpie 有 \(gateway.malformedRecords) 条记录无法解析")
            }

            // Persist changed rows incrementally to SQLite (0 disk I/O if unchanged).
            cache.save(force: forceSaveCache)
            let freshBilling = BillingLedger.load()
            if let issue = freshBilling.issue { freshCoverage.issues.append(issue) }
            stateLock.lock()
            pricing = freshPricing
            coverage = freshCoverage
            billing = freshBilling
            stateLock.unlock()

            let filtered = includeSidechain ? all : all.filter { !$0.isSidechain }
            return (mergeBuckets(filtered), Date().timeIntervalSince(start))
        }
    }

    public func scanRemoteIfNeeded(force: Bool = false) -> [UsageBucket] {
        remote.fetchIfNeeded(force: force)
    }

    public func snapshot(range: TimeRange,
                         includeSidechain: Bool,
                         localBuckets: [UsageBucket],
                         remoteBuckets: [UsageBucket],
                         duration: TimeInterval,
                         remoteEnabled: Bool = true) -> UsageSnapshot {
        stateLock.lock()
        let currentPricing = pricing, currentBilling = billing
        var currentCoverage = coverage
        stateLock.unlock()
        if remoteEnabled {
            currentCoverage.issues += remote.diagnostics.map { remote.host + "：" + $0 }
        }
        return UsageSnapshot(
            range: range,
            buckets: mergeBuckets((localBuckets + remoteBuckets).filter { includeSidechain || !$0.isSidechain }),
            pricing: currentPricing,
            remoteStatus: remote.status,
            remoteAsOf: remote.lastKnownDate,
            scannedAt: Date(),
            scanDuration: duration,
            includeSidechain: includeSidechain,
            remoteHost: remote.host,
            coverage: currentCoverage,
            billing: currentBilling
        )
    }

    public func clearCache() {
        scanLock.lock(); defer { scanLock.unlock() }
        cache.clear()
        SessionUsageCollector.invalidateMemo()
    }

    public func flushCache() {
        scanLock.lock(); defer { scanLock.unlock() }
        store?.flushIfDirty()
    }
}
