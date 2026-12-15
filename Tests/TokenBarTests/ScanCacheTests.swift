import Foundation
import SQLite3
import Testing
@testable import TokenBarCore

@Suite("SQLite ScanCache, WAL Sidecar & JSON Migration")
struct ScanCacheTests {
    @Test("WAL sidecar write invalidates cache even when main .db stat is frozen")
    func walSidecarInvalidation() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tokenbar-waltest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let dbPath = dir.appendingPathComponent("sessions.db").path
        var holder: OpaquePointer?
        #expect(sqlite3_open(dbPath, &holder) == SQLITE_OK)
        guard let holder else { return }
        defer { sqlite3_close(holder) }

        sqlite3_exec(holder, "PRAGMA journal_mode=WAL;", nil, nil, nil)
        sqlite3_exec(holder, "CREATE TABLE metrics(amount INTEGER);", nil, nil, nil)
        sqlite3_exec(holder, "INSERT INTO metrics VALUES (10),(20),(30);", nil, nil, nil)
        sqlite3_exec(holder, "PRAGMA wal_checkpoint(TRUNCATE);", nil, nil, nil)

        func sum(_ path: String) -> Int {
            (try? SQLiteReader.withReadOnlyDatabase(at: path) { db in
                var st: OpaquePointer?
                guard sqlite3_prepare_v2(db, "SELECT COALESCE(SUM(amount),0) FROM metrics", -1, &st, nil) == SQLITE_OK,
                      let st else { return -1 }
                defer { sqlite3_finalize(st) }
                return sqlite3_step(st) == SQLITE_ROW ? Int(sqlite3_column_int64(st, 0)) : -1
            }) ?? -1
        }

        let cache = ScanCache(url: dir.appendingPathComponent("cache.sqlite"))
        let sidecars = DevinCollector.sidecarPaths(for: dbPath)
        func scanThroughCache() -> Int {
            let buckets = cache.buckets(for: dbPath, sidecars: sidecars) { _ in
                [UsageBucket(origin: .local, cli: .devin, model: "t", day: DayFormatter.today(),
                             tokens: TokenCounts(input: sum(dbPath)))]
            }
            return buckets.first?.tokens.input ?? -1
        }

        let before = FileStatInfo.read(at: dbPath)
        let first = scanThroughCache()

        var writer: OpaquePointer?
        if sqlite3_open(dbPath, &writer) == SQLITE_OK, let writer {
            sqlite3_exec(writer, "INSERT INTO metrics VALUES (40),(50);", nil, nil, nil)
            sqlite3_close(writer)
        }
        let after = FileStatInfo.read(at: dbPath)
        let second = scanThroughCache()

        #expect(before == after)
        #expect(first == 60)
        #expect(second == 150)
    }

    @Test("Sibling scan-cache.json automatically migrates to SQLite preserving deleted-file history")
    func legacyJSONMigrationPreservesRetainedHistory() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tokenbar-migrate-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let liveFile = dir.appendingPathComponent("live.jsonl")
        try Data("hello".utf8).write(to: liveFile)
        let liveStat = try #require(FileStatInfo.read(at: liveFile.path))
        let deletedPath = dir.appendingPathComponent("deleted.jsonl").path

        struct LegacyEnvelope: Encodable {
            var version: Int
            var files: [String: CachedFileScan]
        }

        let liveEvent = UsageEventRecord(rid: "live-1", model: "claude-opus-5", day: "2026-11-20", tokens: TokenCounts(input: 500))
        let deletedEvent = UsageEventRecord(rid: "del-1", model: "claude-opus-5", day: "2026-11-19", tokens: TokenCounts(input: 999))

        let legacy = LegacyEnvelope(version: 11, files: [
            liveFile.path: CachedFileScan(size: liveStat.size, mtime: liveStat.mtime, inode: liveStat.inode, events: [liveEvent]),
            deletedPath: CachedFileScan(size: 123, mtime: 1000.0, inode: 456, events: [deletedEvent]),
        ])
        let legacyJSON = dir.appendingPathComponent("scan-cache.json")
        try JSONEncoder().encode(legacy).write(to: legacyJSON)

        let sqliteURL = dir.appendingPathComponent("scan-cache.sqlite")
        let cache = ScanCache(url: sqliteURL)

        var recomputedLive = false
        let liveGot = cache.events(for: liveFile.path) {
            recomputedLive = true
            return []
        }
        #expect(!recomputedLive)
        #expect(liveGot.first?.tokens.input == 500)

        let deletedGot = cache.events(for: deletedPath) { [] }
        #expect(deletedGot.first?.tokens.input == 999)
        #expect(cache.missingPathCount(under: [dir.path]) == 1)

        // Reopen SQLite from scratch (even after deleting scan-cache.json) to confirm persistence.
        try FileManager.default.removeItem(at: legacyJSON)
        let reopened = ScanCache(url: sqliteURL)
        #expect(reopened.events(for: deletedPath) { [] }.first?.tokens.input == 999)
        #expect(reopened.events(for: liveFile.path) { [] }.first?.tokens.input == 500)
    }

    @Test("Antigravity SQLite cache hits when unchanged and invalidates on WAL update")
    func antigravityDBCacheAndPruning() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tokenbar-agycache-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let dbPath = dir.appendingPathComponent("conv.db").path
        try Data("stub".utf8).write(to: URL(fileURLWithPath: dbPath))
        let cacheURL = dir.appendingPathComponent("cache.sqlite")
        let cache = ScanCache(url: cacheURL)

        let rec = AntigravityDBRecord(
            keys: [AntigravityRecordKey(fieldTag: 11, value: "req-1")],
            counts: TokenCounts(input: 42), seconds: 1_760_000_000,
            baseSeconds: 0, modelID: 1319, modelName: "gemini-3.8-flash", table: "steps"
        )
        var calls = 0
        let r1 = try cache.antigravityRecords(for: dbPath) { calls += 1; return [rec] }
        let r2 = try cache.antigravityRecords(for: dbPath) { calls += 1; return [] }
        #expect(calls == 1)
        #expect(r1 == r2)

        cache.save(force: true)
        let reopened = ScanCache(url: cacheURL)
        let r3 = try reopened.antigravityRecords(for: dbPath) { calls += 1; return [] }
        #expect(calls == 1)
        #expect(r3 == [rec])

        // Write a WAL file -> must invalidate.
        try Data("wal-frame".utf8).write(to: URL(fileURLWithPath: dbPath + "-wal"))
        _ = try reopened.antigravityRecords(for: dbPath) { calls += 1; return [rec] }
        #expect(calls == 2)

        // Pruning removes stale entries.
        reopened.pruneAntigravityDBs(keeping: [])
        reopened.save(force: true)
        let afterPrune = ScanCache(url: cacheURL)
        _ = try afterPrune.antigravityRecords(for: dbPath) { calls += 1; return [rec] }
        #expect(calls == 3)
    }
}
