import Foundation
import SwiftUI
import AppKit
import TokenBarCore
import TokenBarSharedUI
import TokenBarAppUI

/// Developer & verification CLI (`tokenbar-cli`).
///
/// Keeps diagnostic harnesses (`--verify`, `--render`, parity dumps) out of the
/// shipping `TokenBar.app` bundle while sharing the exact `TokenBarCore` and
/// `TokenBarAppUI` modules.
@main
struct TokenBarCLI {
    @MainActor
    static func main() {
        let args = CommandLine.arguments
        if args.contains("--dump-json") {
            DumpJSON.run(arguments: args)
            return
        }
        if args.contains("--verify") {
            runVerify(args: args)
            return
        }
        if let idx = args.firstIndex(of: "--dump-additional"), idx + 1 < args.count {
            let cachePath = args[idx + 1]
            let exclusions = Set(args.dropFirst(idx + 2))
            runAdditionalDump(cachePath: cachePath, exclusions: exclusions)
            return
        }
        if args.contains("--dump-sessions") {
            runSessionsDump(args: args)
            return
        }
        if let idx = args.firstIndex(of: "--dump-parity"), idx + 1 < args.count {
            runCoreParityDump(cachePath: args[idx + 1])
            return
        }
        if let idx = args.firstIndex(of: "--render") {
            let out = args.count > idx + 1 && !args[idx + 1].hasPrefix("--") ? args[idx + 1] : "/tmp/tokenbar.png"
            render(path: out, args: args)
            return
        }
        fputs("""
            Usage: tokenbar-cli <command>
              --verify [--warm] [--include-sidechain] [--models]
              --dump-json [--cache PATH] [--skip-remote] [--force-remote] [--clear-cache]
              --render [path.png] [--no-remote] [--host HOST] [--range R] [--tab T] [--expand CLI] [--settings] [--dark]
              --dump-additional <cache-path> [exclusion...]
              --dump-sessions [--cache <cache-path>] [--covered id1,id2]
              --dump-parity <cache-path>
            \n
            """, stderr)
        exit(2)
    }

    // MARK: - --verify

    private static func runVerify(args: [String]) {
        let cachePath = ProcessInfo.processInfo.environment["TOKENBAR_VERIFY_CACHE"]
            ?? NSTemporaryDirectory() + "tokenbar-verify-cache.sqlite"
        let cache = ScanCache(url: URL(fileURLWithPath: cachePath))
        if !args.contains("--warm") {
            cache.clear()
        }

        let includeSidechain = args.contains("--include-sidechain")

        print("== TokenBar verify ==")
        print("date: \(DayFormatter.today())")
        print("includeSidechain: \(includeSidechain)")

        let codexStart = Date()
        let native = CodexCollector().collectSessions(cache: cache, t3IDs: SessionUsageCollector.t3CodexIDs())
        let codexDuration = Date().timeIntervalSince(codexStart)
        let sessions = SessionUsageCollector.collect(cache: cache, coveredCodexIDs: native.coveredIDs)
        var all = sessions.buckets
        for collector in [ClaudeCodeCollector() as Collector,
                          CodexCollector(),
                          DevinCollector(),
                          PiCollector(), GeminiCollector(), OpenCodeCollector(), MagpieCollector()] {
            let start = Date()
            let collected = collector.cli == .codex ? native.buckets : collector.collect(cache: cache)
            let elapsed = collector.cli == .codex ? codexDuration : Date().timeIntervalSince(start)
            let buckets = includeSidechain ? collected : collected.filter { !$0.isSidechain }
            let total = buckets.reduce(0) { $0 + $1.tokens.total }
            let name = collector.cli.rawValue.padding(toLength: 14, withPad: " ", startingAt: 0)
            let files = "\(collector.discoverPaths().count)".padding(toLength: 6, withPad: " ", startingAt: 0)
            let tokenStr = "\(total)".padding(toLength: 14, withPad: " ", startingAt: 0)
            print("\(name) files=\(files) tokens=\(tokenStr) \(String(format: "%.2fs", elapsed))")
            all += buckets
        }
        cache.save(force: true)

        let merged = mergeBuckets(all)
        let total = merged.reduce(0) { $0 + $1.tokens.total }
        let pricing = Pricing.loadDefault()
        let cost = pricing.estimate(merged)

        print("----")
        print("total_tokens: \(total)")
        let t3Codex = merged.filter { $0.cli == .codex && $0.viaT3 == true }
        print("t3_codex_tokens: \(t3Codex.reduce(0) { $0 + $1.tokens.total })")
        print("total_cost_usd: \(String(format: "%.4f", cost.usd))")
        print("unpriced_tokens: \(cost.unpricedTokens)")
        print("reported_cost_usd: \(String(format: "%.4f", cost.reportedUSD))")
        print("reported_cost_tokens: \(cost.reportedTokens)")
        print("missing_codex_logs: \(CoverageReport.inspect(cache: cache).missingCodexLogs)")
        print("buckets: \(merged.count)")

        let byCLI = Dictionary(grouping: merged, by: { $0.cli.rawValue })
            .mapValues { $0.reduce(0) { $0 + $1.tokens.total } }
        for key in byCLI.keys.sorted() {
            print("cli.\(key): \(byCLI[key] ?? 0)")
        }

        var byDay: [String: Int] = [:]
        for b in merged { byDay[b.day, default: 0] += b.tokens.total }
        for day in DayFormatter.recentDays(14) {
            print("day.\(day): \(byDay[day] ?? 0)")
        }

        if args.contains("--models") {
            print("----")
            var byModel: [String: Int] = [:]
            for b in merged { byModel[b.model, default: 0] += b.tokens.total }
            for model in byModel.keys.sorted() {
                print("model.\(model): \(byModel[model] ?? 0)")
            }
        }

        reportClaudeDedupe()
        reportPiDedupe()
    }

    private static func reportClaudeDedupe() {
        var naive = 0
        var deduped = 0

        for path in ClaudeCodeCollector().discoverPaths() {
            var best: [String: TokenCounts] = [:]
            LineReader.forEachLine(path: path) { line in
                guard line.containsBytes(Needles.usage) else { return }
                guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                      obj["type"] as? String == "assistant",
                      let message = obj["message"] as? [String: Any],
                      let usage = message["usage"] as? [String: Any] else { return }
                let counts = TokenCounts(
                    input: intValue(usage["input_tokens"]),
                    output: intValue(usage["output_tokens"]),
                    cacheRead: intValue(usage["cache_read_input_tokens"]),
                    cacheWrite: intValue(usage["cache_creation_input_tokens"])
                )
                guard counts.total > 0 else { return }
                guard (message["model"] as? String) != "<synthetic>" else { return }
                naive += counts.total

                let key: String
                if let mid = message["id"] as? String {
                    if let rid = obj["requestId"] as? String, !rid.isEmpty {
                        key = "\(mid):\(rid)"
                    } else {
                        key = "message:\(mid)"
                    }
                } else {
                    key = "uuid:\(obj["uuid"] as? String ?? "")"
                }
                best[key] = best[key]?.maxed(with: counts) ?? counts
            }
            deduped += best.values.reduce(0) { $0 + $1.total }
        }

        print("----")
        print("claude_naive_sum: \(naive)")
        print("claude_deduped: \(deduped)")
        if deduped > 0 {
            print(String(format: "claude_naive_over_deduped_ratio: %.3f", Double(naive) / Double(deduped)))
        }
    }

    private static func reportPiDedupe() {
        var naive = 0
        var seen = Set<String>()
        var deduped = 0

        for path in PiCollector().discoverPaths().sorted() {
            for ev in PiCollector.scanEvents(path: path) {
                naive += ev.tokens.total
                guard seen.insert(ev.rid).inserted else { continue }
                deduped += ev.tokens.total
            }
        }

        print("----")
        print("pi_naive_sum: \(naive)")
        print("pi_deduped: \(deduped)")
        if deduped > 0 {
            print(String(format: "pi_naive_over_deduped_ratio: %.3f", Double(naive) / Double(deduped)))
        }
    }

    // MARK: - Parity dump helpers (replaces inline swiftc drivers in Python tests)

    private struct AdditionalEnvelope: Encodable {
        var buckets: [UsageBucket]
        var diagnostics: MagpieScanDiagnostics
    }

    private static func runAdditionalDump(cachePath: String, exclusions: Set<String>) {
        let cache = ScanCache(url: URL(fileURLWithPath: cachePath))
        let collectors: [Collector] = [GeminiCollector(), OpenCodeCollector()]
        var buckets = collectors.flatMap { $0.collect(cache: cache) }
        buckets += MagpieCollector().collect(cache: cache, excluding: exclusions)
        let envelope = AdditionalEnvelope(
            buckets: mergeBuckets(buckets),
            diagnostics: MagpieCollector().scanDiagnostics(excluding: exclusions)
        )
        cache.save(force: true)
        let data = try! JSONEncoder().encode(envelope)
        print(String(decoding: data, as: UTF8.self))
    }

    private struct SessionsEnvelope: Encodable {
        var buckets: [UsageBucket]
        var issues: [String]
    }

    private static func runSessionsDump(args: [String]) {
        var scratchDirectory: URL?
        defer { if let scratchDirectory { try? FileManager.default.removeItem(at: scratchDirectory) } }
        let cachePath: String
        if let idx = args.firstIndex(of: "--cache"), idx + 1 < args.count {
            cachePath = args[idx + 1]
        } else {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            scratchDirectory = dir
            cachePath = dir.appendingPathComponent("cache.sqlite").path
        }
        var covered = Set<String>()
        if let idx = args.firstIndex(of: "--covered"), idx + 1 < args.count {
            covered = Set(args[idx + 1].split(separator: ",").map { String($0).lowercased() })
        }
        let cache = ScanCache(url: URL(fileURLWithPath: cachePath))
        let result = SessionUsageCollector.collect(cache: cache, coveredCodexIDs: covered)
        cache.save(force: true)
        let data = try! JSONEncoder().encode(SessionsEnvelope(buckets: result.buckets, issues: result.issues))
        print(String(decoding: data, as: UTF8.self))
    }

    private static func runCoreParityDump(cachePath: String) {
        let cache = ScanCache(url: URL(fileURLWithPath: cachePath))
        let buckets = PiCollector().collect(cache: cache)
            + ClaudeCodeCollector().collect(cache: cache)
            + DevinCollector().collect(cache: cache)
        cache.save(force: true)
        let data = try! JSONEncoder().encode(buckets)
        print(String(decoding: data, as: UTF8.self))
    }

    // MARK: - --render

    @MainActor
    private static func render(path: String, args: [String]) {
        let settings = TokenBarCore.Settings.scratch()
        if args.contains("--no-remote") { settings.remoteEnabled = false }
        if let index = args.firstIndex(of: "--host"), args.count > index + 1 {
            settings.selectRemote(args[index + 1], enabled: !args.contains("--no-remote"))
        }
        let model = AppModel(settings: settings, autoScan: false)
        model.scanBlocking(includeRemote: !args.contains("--no-remote"))

        if let index = args.firstIndex(of: "--range"), args.count > index + 1,
           let range = TimeRange(rawValue: args[index + 1]) {
            model.setRange(range)
        }

        var initialTab: BreakdownTab = .cli
        if let index = args.firstIndex(of: "--tab"), args.count > index + 1,
           let t = BreakdownTab(rawValue: args[index + 1]) {
            initialTab = t
        }

        var initialExpanded: CLIKind?
        if let index = args.firstIndex(of: "--expand"), args.count > index + 1 {
            initialExpanded = CLIKind(rawValue: args[index + 1])
        }

        let content = args.contains("--settings")
            ? AnyView(SettingsView(settings: settings, model: model))
            : AnyView(PopoverView(model: model, initialTab: initialTab, initialExpanded: initialExpanded)
                .frame(width: Theme.panelWidth))

        let dark = args.contains("--dark")
        let view = content
            .background(Color(nsColor: .windowBackgroundColor))
            .environment(\.colorScheme, dark ? .dark : .light)

        let controller = NSHostingController(rootView: view)
        controller.view.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let size = controller.view.fittingSize
        controller.view.frame = NSRect(origin: .zero, size: size)

        guard let rep = controller.view.bitmapImageRepForCachingDisplay(in: controller.view.bounds) else {
            fputs("render: could not allocate bitmap\n", stderr)
            return
        }
        controller.view.cacheDisplay(in: controller.view.bounds, to: rep)

        guard let data = rep.representation(using: .png, properties: [:]) else {
            fputs("render: PNG encoding failed\n", stderr)
            return
        }
        do {
            try data.write(to: URL(fileURLWithPath: path))
            print("rendered: \(path) (\(Int(size.width))x\(Int(size.height)))")
        } catch {
            fputs("render: \(error)\n", stderr)
        }
    }
}
