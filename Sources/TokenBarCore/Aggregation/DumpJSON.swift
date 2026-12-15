import Foundation

public struct CLIRangePayload: Codable {
    public struct CostPayload: Codable {
        public var usd: Double
        public var usdFormatted: String
        public var isPartial: Bool
        public var hasInferred: Bool
        public var coverage: Double
        public var coveragePercent: Int
        public var unpricedTokens: Int
        public var unpricedFormatted: String
        public var inferredTokens: Int
        public var inferredFormatted: String
        public var reportedUSD: Double
        public var reportedUSDFormatted: String
        public var reportedTokens: Int
        public var detailText: String
        public var helpText: String
    }

    public struct BillingPayload: Codable {
        public var usd: Double
        public var usdFormatted: String
        public var charges: [BillingCharge]
    }

    public struct ModelSubRow: Codable {
        public var id: String
        public var title: String
        public var tokens: Int
        public var tokensCompact: String
        public var tokensGrouped: String
        public var input: Int
        public var output: Int
        public var cacheRead: Int
        public var cacheWrite: Int
        public var shareOfCLI: Double
        public var shareFormatted: String
        public var costUSD: Double
        public var costFormatted: String
        public var isUnpriced: Bool
        public var isPartial: Bool
        public var hasInferred: Bool
    }

    public struct CLIRowPayload: Codable {
        public var id: String
        public var title: String
        public var tokens: Int
        public var tokensCompact: String
        public var tokensGrouped: String
        public var input: Int
        public var output: Int
        public var cacheRead: Int
        public var cacheWrite: Int
        public var share: Double
        public var shareFormatted: String
        public var costUSD: Double
        public var costFormatted: String
        public var isUnpriced: Bool
        public var isPartial: Bool
        public var hasInferred: Bool
        public var models: [ModelSubRow]
    }

    public struct ModelRowPayload: Codable {
        public var id: String
        public var title: String
        public var subtitle: String
        public var cli: String?
        public var tokens: Int
        public var tokensCompact: String
        public var tokensGrouped: String
        public var input: Int
        public var output: Int
        public var cacheRead: Int
        public var cacheWrite: Int
        public var share: Double
        public var shareFormatted: String
        public var costUSD: Double
        public var costFormatted: String
        public var isUnpriced: Bool
        public var isPartial: Bool
        public var hasInferred: Bool
    }

    public struct OriginRowPayload: Codable {
        public var id: String
        public var title: String
        public var tokens: Int
        public var tokensCompact: String
        public var tokensGrouped: String
        public var input: Int
        public var output: Int
        public var cacheRead: Int
        public var cacheWrite: Int
        public var share: Double
        public var shareFormatted: String
        public var costUSD: Double
        public var costFormatted: String
        public var isUnpriced: Bool
        public var isPartial: Bool
        public var hasInferred: Bool
    }

    public var range: String
    public var displayName: String
    public var totalTokens: Int
    public var totalTokensCompact: String
    public var totalTokensGrouped: String
    public var inputTokens: Int
    public var outputTokens: Int
    public var cacheReadTokens: Int
    public var cacheWriteTokens: Int
    public var cost: CostPayload
    public var billing: BillingPayload
    public var byCLI: [CLIRowPayload]
    public var byModel: [ModelRowPayload]
    public var byOrigin: [OriginRowPayload]
    public var unpricedModelCount: Int
    public var hasInferredModels: Bool
}

public struct CLIDayStackPayload: Codable {
    public struct Part: Codable {
        public var cli: String
        public var title: String
        public var tokens: Int
        public var tokensCompact: String
    }
    public var day: String
    public var shortDay: String
    public var dayTitle: String
    public var total: Int
    public var totalCompact: String
    public var parts: [Part]
}

public struct CLIFullPayload: Codable {
    public struct RemoteInfo: Codable {
        public var enabled: Bool
        public var host: String
        public var ttl: Double
        public var status: String
        public var reason: String?
        public var asOfISO: String?
        public var asOfRelative: String?
        public var hasRemoteData: Bool
        public var statusSummary: String
    }

    public struct SettingsInfo: Codable {
        public var includeSidechain: Bool
        public var remoteEnabled: Bool
        public var remoteHost: String
        public var remoteTTL: Double
        public var defaultRange: String
        public var showCountInMenuBar: Bool
        public var billingFilePath: String
        public var pricingOverridesPath: String
        public var cacheFilePath: String
    }

    public struct CoverageInfo: Codable {
        public var issues: [String]
        public var retainedLogs: Int
        public var missingCodexLogs: Int
    }

    public var scannedAtISO: String
    public var scannedAtRelative: String
    public var scanDuration: Double
    public var scanDurationFormatted: String
    public var allTimeTokens: Int
    public var allTimeTokensCompact: String
    public var allTimeTokensGrouped: String
    public var todayTokens: Int
    public var todayTokensCompact: String
    public var todayCostFormatted: String
    public var remote: RemoteInfo
    public var settings: SettingsInfo
    public var coverage: CoverageInfo
    public var dailyStacks: [CLIDayStackPayload]
    public var ranges: [String: CLIRangePayload]
}

public enum DumpJSON {
    private static func buildCostPayload(_ cost: CostEstimate) -> CLIRangePayload.CostPayload {
        CLIRangePayload.CostPayload(
            usd: cost.usd,
            usdFormatted: Presentation.costLabel(cost),
            isPartial: cost.isPartial,
            hasInferred: cost.hasInferred,
            coverage: cost.coverage,
            coveragePercent: cost.coveragePercent,
            unpricedTokens: cost.unpricedTokens,
            unpricedFormatted: Fmt.compact(cost.unpricedTokens),
            inferredTokens: cost.inferredTokens,
            inferredFormatted: Fmt.compact(cost.inferredTokens),
            reportedUSD: cost.reportedUSD,
            reportedUSDFormatted: "≈ " + Fmt.usd(cost.reportedUSD),
            reportedTokens: cost.reportedTokens,
            detailText: Presentation.costDetail(cost),
            helpText: Presentation.costHelp(cost)
        )
    }

    private static func buildRangePayload(snapshot: UsageSnapshot, range: TimeRange) -> CLIRangePayload {
        var snap = snapshot
        snap.range = range
        let total = snap.totalTokens
        let denom = Double(max(total, 1))
        let sumTokens = snap.activeBuckets.reduce(TokenCounts.zero) { $0 + $1.tokens }
        let cost = snap.totalCost
        let charges = snap.billing.charges(in: range, asOf: snap.scannedAt)
        let billingUSD = charges.reduce(0) { $0 + $1.usd }

        let byCLI: [CLIRangePayload.CLIRowPayload] = snap.byCLI.map { row in
            let cliDenom = Double(max(row.total, 1))
            let models: [CLIRangePayload.ModelSubRow] = row.cli.map { cli in
                snap.byModel(cli: cli).map { m in
                    let shareOfCLI = Double(m.total) / cliDenom
                    return CLIRangePayload.ModelSubRow(
                        id: m.id,
                        title: m.title,
                        tokens: m.total,
                        tokensCompact: Fmt.compact(m.total),
                        tokensGrouped: Fmt.grouped(m.total),
                        input: m.tokens.input,
                        output: m.tokens.output,
                        cacheRead: m.tokens.cacheRead,
                        cacheWrite: m.tokens.cacheWrite + m.tokens.cacheWrite1h,
                        shareOfCLI: shareOfCLI,
                        shareFormatted: Fmt.percent(shareOfCLI),
                        costUSD: m.cost.usd,
                        costFormatted: Presentation.costLabel(m.cost),
                        isUnpriced: m.cost.coverage == 0 && m.total > 0,
                        isPartial: m.cost.isPartial,
                        hasInferred: m.cost.hasInferred
                    )
                }
            } ?? []

            let share = Double(row.total) / denom
            return CLIRangePayload.CLIRowPayload(
                id: row.id,
                title: row.title,
                tokens: row.total,
                tokensCompact: Fmt.compact(row.total),
                tokensGrouped: Fmt.grouped(row.total),
                input: row.tokens.input,
                output: row.tokens.output,
                cacheRead: row.tokens.cacheRead,
                cacheWrite: row.tokens.cacheWrite + row.tokens.cacheWrite1h,
                share: share,
                shareFormatted: Fmt.percent(share),
                costUSD: row.cost.usd,
                costFormatted: Presentation.costLabel(row.cost),
                isUnpriced: row.cost.coverage == 0 && row.total > 0,
                isPartial: row.cost.isPartial,
                hasInferred: row.cost.hasInferred,
                models: models
            )
        }

        let modelRows = snap.byModel()
        let byModel: [CLIRangePayload.ModelRowPayload] = modelRows.map { row in
            let share = Double(row.total) / denom
            return CLIRangePayload.ModelRowPayload(
                id: row.id,
                title: row.title,
                subtitle: row.subtitle ?? "多个 CLI",
                cli: row.cli?.rawValue,
                tokens: row.total,
                tokensCompact: Fmt.compact(row.total),
                tokensGrouped: Fmt.grouped(row.total),
                input: row.tokens.input,
                output: row.tokens.output,
                cacheRead: row.tokens.cacheRead,
                cacheWrite: row.tokens.cacheWrite + row.tokens.cacheWrite1h,
                share: share,
                shareFormatted: Fmt.percent(share),
                costUSD: row.cost.usd,
                costFormatted: Presentation.costLabel(row.cost),
                isUnpriced: row.cost.coverage == 0 && row.total > 0,
                isPartial: row.cost.isPartial,
                hasInferred: row.cost.hasInferred
            )
        }

        let byOrigin: [CLIRangePayload.OriginRowPayload] = snap.byOrigin.map { row in
            let share = Double(row.total) / denom
            return CLIRangePayload.OriginRowPayload(
                id: row.id,
                title: row.title,
                tokens: row.total,
                tokensCompact: Fmt.compact(row.total),
                tokensGrouped: Fmt.grouped(row.total),
                input: row.tokens.input,
                output: row.tokens.output,
                cacheRead: row.tokens.cacheRead,
                cacheWrite: row.tokens.cacheWrite + row.tokens.cacheWrite1h,
                share: share,
                shareFormatted: Fmt.percent(share),
                costUSD: row.cost.usd,
                costFormatted: Presentation.costLabel(row.cost),
                isUnpriced: row.cost.coverage == 0 && row.total > 0,
                isPartial: row.cost.isPartial,
                hasInferred: row.cost.hasInferred
            )
        }

        return CLIRangePayload(
            range: range.rawValue,
            displayName: range.displayName,
            totalTokens: total,
            totalTokensCompact: Fmt.compact(total),
            totalTokensGrouped: Fmt.grouped(total),
            inputTokens: sumTokens.input,
            outputTokens: sumTokens.output,
            cacheReadTokens: sumTokens.cacheRead,
            cacheWriteTokens: sumTokens.cacheWrite + sumTokens.cacheWrite1h,
            cost: buildCostPayload(cost),
            billing: CLIRangePayload.BillingPayload(
                usd: billingUSD,
                usdFormatted: Fmt.usd(billingUSD),
                charges: charges
            ),
            byCLI: byCLI,
            byModel: byModel,
            byOrigin: byOrigin,
            unpricedModelCount: modelRows.filter { $0.cost.coverage == 0 }.count,
            hasInferredModels: modelRows.contains { $0.cost.hasInferred }
        )
    }

    private static func buildDailyStacks(snapshot: UsageSnapshot, days: Int = 14) -> [CLIDayStackPayload] {
        let orderedCLIs = CLIKind.ordered
        return snapshot.dailyStacks(days: days).map { stack in
            let parts: [CLIDayStackPayload.Part] = orderedCLIs.compactMap { cli in
                let v = stack.parts[cli] ?? 0
                guard v > 0 else { return nil }
                return CLIDayStackPayload.Part(
                    cli: cli.rawValue,
                    title: cli.displayName,
                    tokens: v,
                    tokensCompact: Fmt.compact(v)
                )
            }
            return CLIDayStackPayload(
                day: stack.day,
                shortDay: Fmt.shortDay(stack.day),
                dayTitle: Fmt.dayTitle(stack.day),
                total: stack.total,
                totalCompact: Fmt.compact(stack.total),
                parts: parts
            )
        }
    }

    /// Raycast can read this file concurrently. Stage beside the destination so
    /// publication requires write access only to the selected cache directory.
    static func publish(_ data: Data, to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let temporary = directory.appendingPathComponent(".snapshot-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try data.write(to: temporary, options: .withoutOverwriting)
        guard rename(temporary.path, url.path) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }

    public static func run(arguments args: [String] = CommandLine.arguments) {
        let settings = Settings()
        func argValue(_ flag: String) -> String? {
            guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else { return nil }
            return args[idx + 1]
        }

        if let v = argValue("--set-include-sidechain") {
            settings.includeSidechain = (v == "true" || v == "1")
        }
        if let v = argValue("--set-remote-host") {
            guard let host = RemoteMachines.destination(v) else {
                fputs("Invalid SSH destination. Use an alias or user@host.\n", stderr)
                exit(2)
            }
            settings.selectRemote(host, enabled: settings.remoteEnabled)
        }
        if let v = argValue("--set-remote-enabled") {
            settings.remoteEnabled = (v == "true" || v == "1")
        }
        if let v = argValue("--set-default-range"), let r = TimeRange(rawValue: v) {
            settings.defaultRange = r
        }
        if let v = argValue("--set-show-count") {
            settings.showCountInMenuBar = (v == "true" || v == "1")
        }

        let pricingOverridesURL = BillingLedger.url.deletingLastPathComponent().appendingPathComponent("pricing-overrides.json")
        if args.contains("--ensure-billing-file") {
            try? BillingLedger.createIfMissing()
        }
        if args.contains("--ensure-pricing-file") {
            try? FileManager.default.createDirectory(at: pricingOverridesURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: pricingOverridesURL.path) {
                try? Data("[]\n".utf8).write(to: pricingOverridesURL, options: .withoutOverwriting)
            }
        }

        let cacheURL = (argValue("--cache") ?? ProcessInfo.processInfo.environment["TOKENBAR_CACHE_FILE"])
            .flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
            ?? ScanCache.defaultURL
        let aggregator = Aggregator(
            cache: ScanCache(url: cacheURL),
            remote: RemoteCollector(host: settings.remoteHost, ttl: settings.remoteTTL)
        )

        if args.contains("--clear-cache") {
            aggregator.clearCache()
        }

        let forceRemote = args.contains("--force-remote") || args.contains("--clear-cache")
        let skipRemote = args.contains("--skip-remote")

        let (localBuckets, duration) = aggregator.scanLocal(includeSidechain: settings.includeSidechain, forceSaveCache: true)
        let remoteBuckets: [UsageBucket]
        if !settings.remoteEnabled {
            remoteBuckets = []
        } else if skipRemote {
            remoteBuckets = aggregator.remote.lastKnownBuckets
        } else {
            remoteBuckets = aggregator.scanRemoteIfNeeded(force: forceRemote)
        }

        let baseSnapshot = aggregator.snapshot(
            range: settings.defaultRange,
            includeSidechain: settings.includeSidechain,
            localBuckets: localBuckets,
            remoteBuckets: remoteBuckets,
            duration: duration,
            remoteEnabled: settings.remoteEnabled
        )

        var rangesDict: [String: CLIRangePayload] = [:]
        for r in TimeRange.allCases {
            rangesDict[r.rawValue] = buildRangePayload(snapshot: baseSnapshot, range: r)
        }

        let scannedAtISO = ISO8601Parser.string(from: baseSnapshot.scannedAt)
        let scannedAtRelative = Fmt.relative(baseSnapshot.scannedAt)

        var remoteStatusStr = "idle"
        var remoteReason: String? = nil
        switch baseSnapshot.remoteStatus {
        case .idle: remoteStatusStr = "idle"
        case .fetching: remoteStatusStr = "fetching"
        case .ok: remoteStatusStr = "ok"
        case .offline(let reason):
            remoteStatusStr = "offline"
            remoteReason = reason
        }

        let hasRemoteData = baseSnapshot.buckets.contains { $0.origin == RemoteCollector.origin }
        let statusSummary = Presentation.remoteStatusSummary(
            scannedAt: baseSnapshot.scannedAt,
            isScanning: false,
            remoteEnabled: settings.remoteEnabled,
            remoteHost: baseSnapshot.remoteHost,
            remoteStatus: baseSnapshot.remoteStatus,
            hasRemoteData: hasRemoteData,
            includeOfflineDetail: true
        )

        let todayPayload = rangesDict[TimeRange.today.rawValue]!
        let fullPayload = CLIFullPayload(
            scannedAtISO: scannedAtISO,
            scannedAtRelative: scannedAtRelative,
            scanDuration: baseSnapshot.scanDuration,
            scanDurationFormatted: Fmt.duration(baseSnapshot.scanDuration),
            allTimeTokens: baseSnapshot.allTimeTokens,
            allTimeTokensCompact: Fmt.compact(baseSnapshot.allTimeTokens),
            allTimeTokensGrouped: Fmt.grouped(baseSnapshot.allTimeTokens),
            todayTokens: todayPayload.totalTokens,
            todayTokensCompact: todayPayload.totalTokensCompact,
            todayCostFormatted: todayPayload.cost.usdFormatted,
            remote: CLIFullPayload.RemoteInfo(
                enabled: settings.remoteEnabled,
                host: settings.remoteHost,
                ttl: settings.remoteTTL,
                status: remoteStatusStr,
                reason: remoteReason,
                asOfISO: baseSnapshot.remoteAsOf.map { ISO8601Parser.string(from: $0) },
                asOfRelative: baseSnapshot.remoteAsOf.map { Fmt.relative($0) },
                hasRemoteData: hasRemoteData,
                statusSummary: statusSummary
            ),
            settings: CLIFullPayload.SettingsInfo(
                includeSidechain: settings.includeSidechain,
                remoteEnabled: settings.remoteEnabled,
                remoteHost: settings.remoteHost,
                remoteTTL: settings.remoteTTL,
                defaultRange: settings.defaultRange.rawValue,
                showCountInMenuBar: settings.showCountInMenuBar,
                billingFilePath: BillingLedger.url.path,
                pricingOverridesPath: pricingOverridesURL.path,
                cacheFilePath: cacheURL.path
            ),
            coverage: CLIFullPayload.CoverageInfo(
                issues: baseSnapshot.coverage.issues,
                retainedLogs: baseSnapshot.coverage.retainedLogs,
                missingCodexLogs: baseSnapshot.coverage.missingCodexLogs
            ),
            dailyStacks: buildDailyStacks(snapshot: baseSnapshot, days: 14),
            ranges: rangesDict
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let jsonData = try? encoder.encode(fullPayload) else {
            fputs("{\"error\":\"Failed to encode JSON payload\"}\n", stderr)
            exit(1)
        }

        if ProcessInfo.processInfo.environment["TOKENBAR_SKIP_LAST_SNAPSHOT"] != "1" {
            let snapshotCacheURL = cacheURL.deletingLastPathComponent()
                .appendingPathComponent("last-snapshot.json")
            do {
                try publish(jsonData, to: snapshotCacheURL)
            } catch {
                fputs("Unable to update last-snapshot.json: \(error.localizedDescription)\n", stderr)
            }
        }

        FileHandle.standardOutput.write(jsonData)
        FileHandle.standardOutput.write(Data("\n".utf8))
    }
}
