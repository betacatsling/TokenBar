import Foundation
import Testing
@testable import TokenBarCore

@Suite("Codex Lineage & Incremental Resume")
struct CodexResumeTests {
    private func meta(_ id: String) -> String {
        #"{"type":"session_meta","timestamp":"2026-09-01T00:00:00.000Z","payload":{"id":"\#(id)","source":"vscode"}}"#
    }

    private func turn(_ model: String) -> String {
        #"{"type":"turn_context","timestamp":"2026-09-01T00:00:01.000Z","payload":{"model":"\#(model)"}}"#
    }

    private func modern(_ response: String, total: Int = 100) -> String {
        #"{"type":"token_usage_record","timestamp":"2026-09-01T00:00:05Z","payload":{"thread_id":"modern","response_id":"\#(response)","usage":{"input_tokens":100,"cached_input_tokens":40,"output_tokens":10},"thread_token_usage":{"input_tokens":\#(total),"output_tokens":10}}}"#
    }

    private func usage(last li: Int, _ lo: Int, cached lc: Int = 0,
                       total ti: Int, _ to: Int, tcached: Int = 0, at seconds: Int) -> String {
        let ts = String(format: "2026-09-01T00:%02d:%02d.000Z", seconds / 60, seconds % 60)
        return "{\"timestamp\":\"\(ts)\",\"payload\":{\"type\":\"token_count\",\"info\":{" +
            "\"last_token_usage\":{\"input_tokens\":\(li),\"cached_input_tokens\":\(lc),\"cache_write_input_tokens\":0,\"output_tokens\":\(lo),\"reasoning_output_tokens\":0}," +
            "\"total_token_usage\":{\"input_tokens\":\(ti),\"cached_input_tokens\":\(tcached),\"cache_write_input_tokens\":0,\"output_tokens\":\(to),\"reasoning_output_tokens\":0}}}}"
    }

    private func fullParse(path: String) -> Int {
        let r = CodexCollector.scan(path: path, origin: .local,
                                    resume: ResumePoint(startOffset: 0, state: nil))
        let all = (r?.buckets ?? []) + (r?.tailBuckets ?? [])
        return all.reduce(0) { $0 + $1.tokens.total }
    }

    private func append(_ text: String, to path: String) throws {
        let h = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        defer { try? h.close() }
        try h.seekToEnd()
        try h.write(contentsOf: Data(text.utf8))
    }

    @Test("Append resumes from byte offset, carries model, handles partial line and rewrite")
    func incrementalResumeAndGuard() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tokenbar-resume-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let path = dir.appendingPathComponent("rollout.jsonl").path
        func write(_ text: String) throws { try Data(text.utf8).write(to: URL(fileURLWithPath: path)) }

        // 1. Plain append resumes from byte offset > 0.
        let cache = ScanCache(url: dir.appendingPathComponent("cache1.sqlite"))
        try write([meta("s1"), turn("gpt-5.5"), usage(last: 100, 10, total: 100, 10, at: 5)]
            .joined(separator: "\n") + "\n")
        let first = cache.resumable(for: path) { p in
            CodexCollector.scan(path: path, origin: .local, resume: p)
        }.buckets.reduce(0) { $0 + $1.tokens.total }
        #expect(first == 110)

        try append(usage(last: 200, 20, total: 300, 30, at: 10) + "\n", to: path)
        var resumedFrom: UInt64 = 0
        let second = cache.resumable(for: path) { p in
            resumedFrom = p.startOffset
            return CodexCollector.scan(path: path, origin: .local, resume: p)
        }.buckets.reduce(0) { $0 + $1.tokens.total }
        #expect(second == fullParse(path: path))
        #expect(resumedFrom > 0)

        let models = cache.resumable(for: path) { p in
            CodexCollector.scan(path: path, origin: .local, resume: p)
        }.buckets.map(\.model)
        #expect(!models.isEmpty && models.allSatisfy { $0 == "gpt-5.5" })

        // 2. Half-written trailing line counted once and not double-counted after newline.
        let cache2 = ScanCache(url: dir.appendingPathComponent("cache2.sqlite"))
        try write([meta("s2"), turn("gpt-5.5"), usage(last: 100, 10, total: 100, 10, at: 5)]
            .joined(separator: "\n") + "\n")
        _ = cache2.resumable(for: path) { p in CodexCollector.scan(path: path, origin: .local, resume: p) }
        try append(usage(last: 500, 50, total: 600, 60, at: 20), to: path)
        let withPartial = cache2.resumable(for: path) { p in
            CodexCollector.scan(path: path, origin: .local, resume: p)
        }.buckets.reduce(0) { $0 + $1.tokens.total }
        #expect(withPartial == 660)

        try append("\n", to: path)
        let completed = cache2.resumable(for: path) { p in
            CodexCollector.scan(path: path, origin: .local, resume: p)
        }.buckets.reduce(0) { $0 + $1.tokens.total }
        #expect(completed == 660)
        #expect(completed == fullParse(path: path))

        // 3. Rewritten file invalidates guard and re-parses from byte 0.
        let cache3 = ScanCache(url: dir.appendingPathComponent("cache3.sqlite"))
        try write([meta("s3"), turn("gpt-5.5"), usage(last: 100, 10, total: 100, 10, at: 5)]
            .joined(separator: "\n") + "\n")
        _ = cache3.resumable(for: path) { p in CodexCollector.scan(path: path, origin: .local, resume: p) }
        try write([meta("s3"), turn("gpt-5.5"),
                   usage(last: 7, 3, total: 7, 3, at: 5),
                   usage(last: 400, 40, total: 407, 43, at: 9)]
            .joined(separator: "\n") + "\n")
        let rewritten = cache3.resumable(for: path) { p in
            CodexCollector.scan(path: path, origin: .local, resume: p)
        }.buckets.reduce(0) { $0 + $1.tokens.total }
        #expect(rewritten == 450)
    }

    @Test("Codex lineage rules: duplicates, inflated last, restarts, stale regressions, baselines")
    func lineageRules() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tokenbar-lineage-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let path = dir.appendingPathComponent("rollout.jsonl").path
        func write(_ text: String) throws { try Data(text.utf8).write(to: URL(fileURLWithPath: path)) }

        try write([meta("s4"), turn("gpt-5.5"),
                   usage(last: 1000, 100, cached: 400, total: 1000, 100, tcached: 400, at: 5),
                   usage(last: 1000, 100, cached: 400, total: 1000, 100, tcached: 400, at: 6)]
            .joined(separator: "\n") + "\n")
        #expect(fullParse(path: path) == 1100)

        try write([meta("s5"), turn("gpt-5.5"),
                   usage(last: 200, 20, total: 150, 15, at: 5),
                   usage(last: 100, 10, total: 250, 25, at: 10)]
            .joined(separator: "\n") + "\n")
        #expect(fullParse(path: path) == 275)

        try write([meta("s6"), turn("gpt-5.5"),
                   usage(last: 100, 10, total: 100, 10, at: 5),
                   usage(last: 50, 5, total: 150, 15, at: 10),
                   usage(last: 60, 6, total: 60, 6, at: 15)]
            .joined(separator: "\n") + "\n")
        #expect(fullParse(path: path) == 231)

        try write([meta("s7"), turn("gpt-5.5"),
                   usage(last: 100, 10, total: 100, 10, at: 5),
                   usage(last: 50, 5, total: 150, 15, at: 10),
                   usage(last: 40, 4, total: 80, 8, at: 15),
                   usage(last: 30, 3, total: 180, 18, at: 20)]
            .joined(separator: "\n") + "\n")
        #expect(fullParse(path: path) == 198)

        try write([meta("s8"), turn("gpt-5.5"),
                   usage(last: 0, 0, total: 500, 50, at: 5),
                   usage(last: 60, 6, total: 560, 56, at: 10)]
            .joined(separator: "\n") + "\n")
        #expect(fullParse(path: path) == 66)

        try write([meta("s9"), turn("gpt-5.5"),
                   usage(last: 100, 10, total: 100, 10, at: 5),
                   usage(last: 400, 40, total: 500, 50, at: 10),
                   usage(last: 60, 6, total: 560, 56, at: 15)]
            .joined(separator: "\n") + "\n")
        let baseline = CodexUsageVec(input: 500, cached: 0, output: 50, reasoning: 0)
        let forked = CodexCollector.scan(path: path, origin: .local,
                                         resume: ResumePoint(startOffset: 0, state: nil),
                                         baseline: baseline)
        #expect((forked?.buckets ?? []).reduce(0) { $0 + $1.tokens.total } == 66)
        #expect(fullParse(path: path) == 616)

        // Component regression scalar cap & replayed resets.
        try write([meta("regression"), turn("gpt-6-luna"),
                   usage(last: 1000, 0, total: 1000, 0, at: 5),
                   usage(last: 200, 0, total: 100, 1000, at: 10)].joined(separator: "\n") + "\n")
        #expect(fullParse(path: path) == 1100)

        let resetHistory = [usage(last: 1000, 0, total: 1000, 0, at: 5),
                            usage(last: 100, 0, total: 100, 0, at: 10),
                            usage(last: 100, 0, total: 200, 0, at: 15)]
        try write(([meta("replay"), turn("gpt-6-luna")] + resetHistory + resetHistory +
                   [usage(last: 100, 0, total: 300, 0, at: 20)]).joined(separator: "\n") + "\n")
        #expect(fullParse(path: path) == 1300)

        try write([meta("modern"), turn("gpt-6-luna"), modern("separate"),
                   usage(last: 100, 10, cached: 40, total: 100, 10, at: 30)].joined(separator: "\n") + "\n")
        #expect(fullParse(path: path) == 220)
    }

    @Test("Modern records, persisted mirrors with offset shift, and typed parent dependency hash")
    func modernRecordsAndTypedDependencyHash() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tokenbar-modern-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let path = dir.appendingPathComponent("rollout.jsonl").path
        func write(_ text: String) throws { try Data(text.utf8).write(to: URL(fileURLWithPath: path)) }

        let modernCacheURL = dir.appendingPathComponent("modern-cache.sqlite")
        var modernCache = ScanCache(url: modernCacheURL)
        try write([meta("modern"), turn("gpt-6-luna"), modern("response-1")]
            .joined(separator: "\n") + "\n")
        func modernScan() -> [UsageBucket] {
            modernCache.resumable(for: path) { p in
                CodexCollector.scan(path: path, origin: .local, resume: p)
            }.buckets
        }
        #expect(modernScan().reduce(0) { $0 + $1.tokens.total } == 110)
        modernCache.save(force: true)
        modernCache = ScanCache(url: modernCacheURL)

        try append(usage(last: 100, 10, cached: 40, total: 5100, 510, tcached: 2040, at: 6) + "\n", to: path)
        #expect(modernScan().reduce(0) { $0 + $1.tokens.total } == 110)

        try append(modern("response-1") + "\n", to: path)
        #expect(modernScan().reduce(0) { $0 + $1.tokens.total } == 110)

        try append(modern("response-2", total: 200), to: path)
        #expect(modernScan().reduce(0) { $0 + $1.tokens.total } == 220)

        try append("\n" + usage(last: 100, 10, cached: 40, total: 100, 10, tcached: 40, at: 7) + "\n", to: path)
        let modernBuckets = modernScan()
        #expect(modernBuckets.reduce(0) { $0 + $1.tokens.total } == 220)
        #expect(fullParse(path: path) == 220)
        #expect(modernBuckets.reduce(0) { $0 + $1.tokens.cacheRead } == 80)
        #expect(modernBuckets.allSatisfy { $0.model == "gpt-6-luna" })

        // Verify provider & priority metadata plus typed dependencyHash (no baselineUsed hack).
        let providerMeta = meta("modern").replacingOccurrences(
            of: "\"source\":\"vscode\"",
            with: "\"source\":\"vscode\",\"model_provider\":\"custom-gateway\""
        )
        let priority = modern("priority").replacingOccurrences(
            of: "\"response_id\":\"priority\"",
            with: "\"response_id\":\"priority\",\"service_tier\":\"priority\""
        )
        try write([providerMeta, turn("gpt-6-luna"), priority].joined(separator: "\n") + "\n")
        let depHash = CodexCollector.dependencyDigest(for: ["response:other"])
        let scanned = CodexCollector.scan(
            path: path, origin: .local,
            resume: ResumePoint(startOffset: 0, state: nil),
            dependencyHash: depHash,
            replayIdentities: ["response:other"]
        )
        #expect(scanned?.buckets.contains { $0.provider == "custom-gateway" && $0.serviceTier == "priority" } == true)
        #expect(scanned?.state?.parentDependencyHash == depHash)
        #expect(scanned?.state?.baselineUsed == nil)
    }
}
