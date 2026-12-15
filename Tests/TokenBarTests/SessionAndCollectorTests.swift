import Foundation
import SQLite3
import Testing
@testable import TokenBarCore

@Suite("Native Swift Antigravity/T3 Session Collector & CLI Collectors")
struct SessionAndCollectorTests {
    // Minimal protobuf wire encoder matching `Scripts/test_session_collection.py`.
    private func varint(_ value: UInt64) -> Data {
        var v = value
        var out = Data()
        while v > 127 {
            out.append(UInt8((v & 127) | 128))
            v >>= 7
        }
        out.append(UInt8(v))
        return out
    }

    private func field(_ number: UInt64, varint value: UInt64) -> Data {
        varint(number << 3) + varint(value)
    }

    private func field(_ number: UInt64, bytes value: Data) -> Data {
        varint((number << 3) | 2) + varint(UInt64(value.count)) + value
    }

    private func createSessionDatabase(
        at url: URL,
        requestID: String?,
        inputTokens: UInt64,
        includeStep: Bool = true,
        repeatedUsage: Bool = false,
        userVersion: Int = 1
    ) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var counts = Data()
        for (k, v) in [(1, 1319), (2, inputTokens), (3, 30), (5, 90), (9, 10), (10, 20)] as [(UInt64, UInt64)] {
            counts.append(field(k, varint: v))
        }
        if let req = requestID {
            counts.append(field(11, bytes: Data(req.utf8)))
        }
        let timestamp = field(1, varint: UInt64(Date().timeIntervalSince1970))
        var meta = field(3, varint: 1319)
            + field(4, bytes: counts)
            + field(9, bytes: field(4, bytes: timestamp))
            + field(19, bytes: Data("gemini-3.8-flash".utf8))
        if repeatedUsage {
            meta.append(field(17, bytes: field(2, bytes: counts)))
        }

        var db: OpaquePointer?
        #expect(sqlite3_open(url.path, &db) == SQLITE_OK)
        guard let db else { return }
        defer { sqlite3_close(db) }
        sqlite3_exec(db, "PRAGMA user_version=\(userVersion); CREATE TABLE gen_metadata(idx INTEGER, data BLOB); CREATE TABLE steps(idx INTEGER, metadata BLOB);", nil, nil, nil)

        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        let genBlob = field(1, bytes: meta)
        var stmt: OpaquePointer?
        sqlite3_prepare_v2(db, "INSERT INTO gen_metadata VALUES (0, ?)", -1, &stmt, nil)
        genBlob.withUnsafeBytes { raw in
            _ = sqlite3_bind_blob(stmt, 1, raw.baseAddress, Int32(raw.count), transient)
        }
        #expect(sqlite3_step(stmt) == SQLITE_DONE)
        sqlite3_finalize(stmt)

        if includeStep {
            let stepBlob = field(1, bytes: timestamp) + field(9, bytes: counts)
            var stepStmt: OpaquePointer?
            sqlite3_prepare_v2(db, "INSERT INTO steps VALUES (42, ?)", -1, &stepStmt, nil)
            stepBlob.withUnsafeBytes { raw in
                _ = sqlite3_bind_blob(stepStmt, 1, raw.baseAddress, Int32(raw.count), transient)
            }
            #expect(sqlite3_step(stepStmt) == SQLITE_DONE)
            sqlite3_finalize(stepStmt)
        }
    }

    @Test("Antigravity generation, step, and T3 copy deduplicate to one call")
    func antigravityGenerationStepAndT3CopyDedup() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tokenbar-agy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let gemini = dir.appendingPathComponent("gemini")
        let t3Data = dir.appendingPathComponent("t3/userdata")
        try createSessionDatabase(
            at: gemini.appendingPathComponent("antigravity/conversations/native.db"),
            requestID: "one-call", inputTokens: 100
        )
        try createSessionDatabase(
            at: t3Data.appendingPathComponent("providers/antigravity/account/antigravity-acp/conversations/mirror.db"),
            requestID: "one-call", inputTokens: 100
        )
        try createSessionDatabase(
            at: gemini.appendingPathComponent("antigravity-cli/conversations/separate.db"),
            requestID: "separate-call", inputTokens: 100, includeStep: false
        )

        let cache = ScanCache(url: dir.appendingPathComponent("cache.sqlite"))
        let res = SessionUsageCollector.collect(
            cache: cache, coveredCodexIDs: [],
            geminiHome: gemini.path, t3DataHome: t3Data.path
        )
        #expect(res.issues.isEmpty)
        #expect(res.buckets.count == 2)
        #expect(res.buckets.reduce(0) { $0 + $1.tokens.total } == 440)
        #expect(res.buckets.filter { $0.viaT3 == true }.count == 1)
        #expect(Set(res.buckets.map(\.model)) == ["gemini-3.8-flash"])
    }

    @Test("Legacy ACP prefers timed steps over unidentified gen_metadata copies")
    func antigravityPrefersStepsOverUnidentifiedCopies() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tokenbar-agy-legacy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        try createSessionDatabase(
            at: dir.appendingPathComponent("antigravity-cli/conversations/legacy.db"),
            requestID: nil, inputTokens: 100, repeatedUsage: true
        )
        let cache = ScanCache(url: dir.appendingPathComponent("cache.sqlite"))
        let res = SessionUsageCollector.collect(
            cache: cache, coveredCodexIDs: [],
            geminiHome: dir.path, t3DataHome: dir.appendingPathComponent("t3/userdata").path
        )
        #expect(res.issues.isEmpty)
        #expect(res.buckets.count == 1)
        #expect(res.buckets[0].tokens.input == 100)
        #expect(res.buckets[0].tokens.cacheRead == 90)
        #expect(res.buckets[0].tokens.output == 30)
    }

    @Test("Unreadable or unsupported-schema Antigravity DB reports diagnostic cleanly")
    func antigravityUnsupportedSchemaDiagnostic() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tokenbar-agy-bad-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        try createSessionDatabase(
            at: dir.appendingPathComponent("antigravity/conversations/future.db"),
            requestID: "r1", inputTokens: 10, userVersion: 99
        )
        let cache = ScanCache(url: dir.appendingPathComponent("cache.sqlite"))
        let res = SessionUsageCollector.collect(
            cache: cache, coveredCodexIDs: [],
            geminiHome: dir.path, t3DataHome: dir.appendingPathComponent("t3/userdata").path
        )
        #expect(res.buckets.isEmpty)
        #expect(res.issues.count == 1)
        #expect(res.issues[0].contains("无法读取"))
    }

    @Test("T3 Codex cache fallback discovers v17+ dynamically and excludes native sessions & requests")
    func t3CodexCacheDynamicVersionAndDedup() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tokenbar-t3-\(UUID().uuidString)")
        let userdata = dir.appendingPathComponent("userdata")
        try FileManager.default.createDirectory(at: userdata, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // Write statev2.sqlite linking two Codex threads.
        var db: OpaquePointer?
        #expect(sqlite3_open(userdata.appendingPathComponent("statev2.sqlite").path, &db) == SQLITE_OK)
        if let db {
            defer { sqlite3_close(db) }
            sqlite3_exec(db, "CREATE TABLE orchestration_v2_projection_provider_threads (driver TEXT, payload_json TEXT);", nil, nil, nil)
            let sql1 = #"INSERT INTO orchestration_v2_projection_provider_threads VALUES ('codex', '{"nativeThreadRef":{"nativeId":"native","strength":"strong"}}');"#
            let sql2 = #"INSERT INTO orchestration_v2_projection_provider_threads VALUES ('codex', '{"nativeThreadRef":{"nativeId":"missing","strength":"strong"}}');"#
            sqlite3_exec(db, sql1, nil, nil, nil)
            sqlite3_exec(db, sql2, nil, nil, nil)
        }

        // Write both v17 (old) and v18 (newer) — collector must pick v18 dynamically!
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let v18Payload: [String: Any] = [
            "version": 18,
            "models": ["gpt-5"],
            "sessions": ["native", "missing"],
            "files": [
                "first": [
                    "p": "codex",
                    "r": [
                        [nowMs, 0, 0, 5, 7, 0, 3, 2, "already-counted", NSNull(), 0, NSNull()],
                        [nowMs, 0, 1, 5, 7, 0, 3, 2, "already-counted", NSNull(), 0, NSNull()],
                        [nowMs, 0, 1, 5, 7, 0, 3, 2, "missing-call", NSNull(), 0, NSNull()],
                    ],
                ],
            ],
        ]
        try JSONSerialization.data(withJSONObject: v18Payload)
            .write(to: userdata.appendingPathComponent("usage-scan-cache-v18.json"))

        let cache = ScanCache(url: dir.appendingPathComponent("cache.sqlite"))
        let res = SessionUsageCollector.collect(
            cache: cache, coveredCodexIDs: ["native"],
            geminiHome: dir.appendingPathComponent("gemini").path,
            t3DataHome: userdata.path
        )
        try #require(res.buckets.count == 1)
        #expect(res.buckets[0].cli == .codex)
        #expect(res.buckets[0].viaT3 == true)
        #expect(res.buckets[0].tokens.input == 5)
        #expect(res.buckets[0].tokens.cacheRead == 7)
        #expect(res.buckets[0].tokens.output == 3)
    }

    @Test("Claude, Pi, and Devin collectors handle TTL, served model, special URI chars, and metadata")
    func coreCollectorParsing() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tokenbar-collectors-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // Pi fixture
        let piFile = dir.appendingPathComponent("pi.jsonl")
        let piLines = [
            #"{"type":"model_change","modelId":"requested","provider":"gateway"}"#,
            #"{"id":"USD","timestamp":"2026-10-01T00:00:00Z","message":{"model":"requested","responseModel":"served","usage":{"input":1,"output":2,"cacheRead":3,"cacheWrite":4,"cacheWrite1h":5,"pricing_tier":"long-context","serviceTier":"priority","speed":"fast","inference_geo":"us","cost":{"total":0.25,"currency":"USD"}}}}"#,
            #"{"id":"EUR","timestamp":"2026-10-01T00:00:00Z","message":{"model":"requested","responseModel":"served","usage":{"input":1,"output":2,"cacheRead":3,"cacheWrite":4,"cacheWrite1h":5,"cost":{"total":0.25,"currency":"EUR"}}}}"#,
        ].joined(separator: "\n")
        try Data(piLines.utf8).write(to: piFile)

        let pi = PiCollector.scanEvents(path: piFile.path)
        #expect(pi.count == 2)
        #expect(pi[0].provider == "gateway" && pi[0].model == "served")
        #expect(pi[0].tokens.cacheWrite == 4 && pi[0].tokens.cacheWrite1h == 5)
        #expect(abs((pi[0].reportedCostUSD ?? 0) - 0.25) < 1e-9)
        #expect(pi[0].costSource == "client-reported-estimate" && pi[1].reportedCostUSD == nil)

        // Claude fixture (progressive streaming snapshots + 5m/1h cache split)
        let claudeFile = dir.appendingPathComponent("claude.jsonl")
        let claudeLines = [
            #"{"type":"assistant","timestamp":"2026-10-01T00:00:00Z","message":{"id":"same","model":"claude-opus-5[1m]","usage":{"input_tokens":1,"output_tokens":1,"cache_creation_input_tokens":30,"cache_creation":{"ephemeral_5m_input_tokens":10,"ephemeral_1h_input_tokens":20},"service_tier":"batch","providerId":"anthropic","speed":"normal","inference_geo":"us","costUSD":0.1}}}"#,
            #"{"type":"assistant","timestamp":"2026-10-01T00:00:00Z","message":{"id":"same","model":"claude-opus-5[1m]","usage":{"input_tokens":1,"output_tokens":2,"cache_creation_input_tokens":30,"cache_creation":{"ephemeral_5m_input_tokens":10,"ephemeral_1h_input_tokens":20},"service_tier":"batch","providerId":"anthropic","speed":"normal","inference_geo":"us","costUSD":0.2}}}"#,
        ].joined(separator: "\n")
        try Data(claudeLines.utf8).write(to: claudeFile)

        let claude = ClaudeCodeCollector.scanEvents(path: claudeFile.path)
        #expect(claude.count == 1)
        #expect(claude[0].tokens.output == 2)
        #expect(claude[0].tokens.cacheWrite == 10 && claude[0].tokens.cacheWrite1h == 20)
        #expect(claude[0].pricingTier == "long-context" && claude[0].serviceTier == "batch")

        // Devin fixture with special URI chars (#?%)
        let devinDB = dir.appendingPathComponent("devin?#%.db")
        var db: OpaquePointer?
        #expect(sqlite3_open(devinDB.path, &db) == SQLITE_OK)
        if let db {
            defer { sqlite3_close(db) }
            sqlite3_exec(db, "CREATE TABLE sessions(id TEXT, model TEXT); CREATE TABLE message_nodes(row_id INTEGER, chat_message TEXT, created_at REAL, session_id TEXT); INSERT INTO sessions VALUES ('s','swe-2');", nil, nil, nil)
            let msg = #"{"role":"assistant","message_id":"r","metadata":{"generation_model":"swe-2-high","provider":"gateway","pricingTier":"long-context","service_tier":"priority","speed":"fast","inferenceGeo":"us","cost_usd":0.5,"metrics":{"input_tokens":1,"cache_creation_1h_tokens":5}}}"#
            var stmt: OpaquePointer?
            sqlite3_prepare_v2(db, "INSERT INTO message_nodes VALUES (1, ?, 0, 's')", -1, &stmt, nil)
            sqlite3_bind_text(stmt, 1, msg, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            #expect(sqlite3_step(stmt) == SQLITE_DONE)
            sqlite3_finalize(stmt)
        }
        let devin = DevinCollector.scan(dbPath: devinDB.path, origin: .local)
        #expect(devin.count == 1)
        #expect(devin[0].model == "swe-2")
        #expect(devin[0].tokens.cacheWrite1h == 5)
        #expect(devin[0].provider == "gateway")
    }
}
