import Foundation
import SQLite3
import Testing
@testable import TokenBarCore

@Suite("Migration recovery, cache invalidation and collector boundaries")
struct AuditRegressionTests {
    private func inDirectory(_ test: (URL) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try test(dir)
    }

    private func sql(_ db: OpaquePointer?, _ statement: String) throws {
        guard sqlite3_exec(db, statement, nil, nil, nil) == SQLITE_OK else {
            throw SQLiteReader.ReadError.queryFailed(sqlite3_errcode(db))
        }
    }

    @Test("Interrupted inline migration retries atomically and preserves original retained payloads")
    func retryMigration() throws {
        try inDirectory { dir in
            let url = dir.appendingPathComponent("inline.json")
            let deleted = dir.appendingPathComponent("absent").path
            let payload = #"{"size":1,"mtime":0,"inode":18446744073709551615,"buckets":[],"futureField":["b","a"]}"#
            let legacy = Data(#"{"version":11,"files":{"\#(deleted)":\#(payload)}}"#.utf8)
            try legacy.write(to: url.appendingPathExtension("legacy-json"))
            var db: OpaquePointer?
            try #require(sqlite3_open(url.path, &db) == SQLITE_OK)
            defer { sqlite3_close(db) }
            try sql(db, "CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT NOT NULL)")
            try sql(db, "CREATE TRIGGER fail BEFORE INSERT ON meta WHEN NEW.key='migrated_from_json' BEGIN SELECT RAISE(ABORT,'injected'); END")
            let cache = ScanCache(url: url)
            #expect(cache.missingPathCount(under: [dir.path]) == 1)
            var stmt: OpaquePointer?
            try #require(sqlite3_prepare_v2(db, "SELECT count(*) FROM file_scans", -1, &stmt, nil) == SQLITE_OK)
            #expect(sqlite3_step(stmt) == SQLITE_ROW && sqlite3_column_int(stmt, 0) == 0)
            sqlite3_finalize(stmt)
            try sql(db, "DROP TRIGGER fail")
            cache.clear()
            cache.save()
            try #require(sqlite3_prepare_v2(db, "SELECT inode, payload FROM file_scans", -1, &stmt, nil) == SQLITE_OK)
            defer { sqlite3_finalize(stmt) }
            #expect(sqlite3_step(stmt) == SQLITE_ROW)
            #expect(sqlite3_column_int64(stmt, 0) == -1)
            #expect(SQLiteReader.columnBlob(stmt!, 1) == Data(payload.utf8))
            #expect(try Data(contentsOf: url.appendingPathExtension("legacy-json")) == legacy)
        }
    }

    @Test("Inline JSON converts at its existing pathname, including high-bit file identities")
    func inlineMigration() throws {
        try inDirectory { dir in
            let url = dir.appendingPathComponent("inline.json")
            let bytes = Data(#"{"version":11,"files":{"absent":{"size":18446744073709551615,"inode":18446744073709551614,"mtime":1,"buckets":[]}}}"#.utf8)
            try bytes.write(to: url)
            let cache = ScanCache(url: url)
            cache.clear()
            cache.save()
            #expect(cache.retainedPaths(under: "absent") == ["absent"])
            #expect(try Data(contentsOf: url.appendingPathExtension("legacy-json")) == bytes)
            try SQLiteReader.withReadOnlyDatabase(at: url.path) { db in
                var stmt: OpaquePointer?
                try #require(sqlite3_prepare_v2(db, "SELECT size, inode FROM file_scans", -1, &stmt, nil) == SQLITE_OK)
                defer { sqlite3_finalize(stmt) }
                #expect(sqlite3_step(stmt) == SQLITE_ROW)
                #expect(sqlite3_column_int64(stmt, 0) == -1)
                #expect(sqlite3_column_int64(stmt, 1) == -2)
            }
        }
    }

    @Test("A corrupted Antigravity table fails the entire read instead of caching partial usage")
    func partialSessionDB() throws {
        try inDirectory { dir in
            let path = dir.appendingPathComponent("bad.db").path
            var db: OpaquePointer?
            try #require(sqlite3_open(path, &db) == SQLITE_OK)
            defer { sqlite3_close(db) }
            try sql(db, "PRAGMA user_version=1; CREATE TABLE steps(idx, wrong_column)")
            #expect(throws: (any Error).self) { try AntigravityProto.readDatabase(at: path) }
        }
    }

    @Test("An unreadable inline format is left byte-for-byte intact")
    func unknownInlineFormat() throws {
        try inDirectory { dir in
            let url = dir.appendingPathComponent("inline.json")
            let bytes = Data("{incomplete".utf8)
            try bytes.write(to: url)
            ScanCache(url: url).save()
            #expect(try Data(contentsOf: url) == bytes)
        }
    }

    @Test("Temporary collector read errors preserve the last complete scan and allow retry")
    func failedRead() throws {
        try inDirectory { dir in
            let url = dir.appendingPathComponent("data")
            try Data([1]).write(to: url)
            let cache = ScanCache(url: dir.appendingPathComponent("cache.sqlite"))
            let b = UsageBucket(origin: .local, cli: .devin, model: "m", day: "2026-12-01", tokens: TokenCounts(input: 17))
            _ = cache.buckets(for: url.path) { _ in [b] }
            try Data([1, 2]).write(to: url)
            #expect(cache.buckets(for: url.path) { _ in throw CocoaError(.fileReadUnknown) } == [b])
            #expect(cache.buckets(for: url.path) { _ in [] }.isEmpty)
        }
    }

    @Test("Deleting and restoring a rollout updates coverage without changing the index")
    func coverageTracksFileExistence() throws {
        try inDirectory { dir in
            let index = dir.appendingPathComponent("state.sqlite").path
            let log = dir.appendingPathComponent("rollout")
            var db: OpaquePointer?
            try #require(sqlite3_open(index, &db) == SQLITE_OK)
            defer { sqlite3_close(db) }
            try sql(db, "CREATE TABLE threads(rollout_path TEXT); INSERT INTO threads VALUES ('\(log.path)')")
            #expect(CoverageReport.missingRollouts(in: index) == 1)
            try Data().write(to: log)
            #expect(CoverageReport.missingRollouts(in: index) == 0)
            try FileManager.default.removeItem(at: log)
            #expect(CoverageReport.missingRollouts(in: index) == 1)
        }
    }

    @Test("Line reads resume at boundaries and preserve long lines across small buffers")
    func streamedLines() throws {
        try inDirectory { dir in
            let file = dir.appendingPathComponent("lines")
            try Data("a\nlong-line\nend".utf8).write(to: file)
            for (offset, expected) in [(2, "long-line"), (4, "end")] {
                var reader = try #require(LineReader(path: file.path, startingAt: UInt64(offset), chunkSize: 2))
                #expect(reader.nextLine() == Data(expected.utf8))
                reader.close()
            }
            var lines: [Data] = []
            let result = LineScanner.scan(path: file.path, from: 0, chunkSize: 2) { lines.append($0) }
            #expect(lines == [Data("a".utf8), Data("long-line".utf8)])
            #expect(result?.tail == Data("end".utf8))
        }
    }

    @Test("A descendant holding stdout cannot extend the process deadline")
    func inheritedPipeTimeout() {
        let start = Date()
        let result = ProcessRunner.run(executable: "/bin/sh", arguments: ["-c", "sleep 2 & exit 0"], timeout: 0.15)
        #expect(Date().timeIntervalSince(start) < 1.5)
        guard case .failure(.timedOut) = result else { Issue.record("Expected inherited pipe timeout"); return }
    }

    @Test("Date ranges use the supplied reference day and validate canonical dates")
    func historicalBilling() {
        #expect(TimeRange.week.contains(day: "2024-01-02", today: "2024-01-08"))
        #expect(!TimeRange.week.contains(day: "2024-01-01", today: "2024-01-08"))
        #expect(DayFormatter.parseDay("-2024-01-08") == nil)
        #expect(DayFormatter.parseDay("2024--01-08") == nil)
    }

    @Test("A cached discovery sees additions and removals in nested directories")
    func nestedDiscovery() throws {
        try inDirectory { dir in
            let child = dir.appendingPathComponent("sub")
            try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
            let file = child.appendingPathComponent("entry.jsonl")
            #expect(FSWalk.files(under: dir.path, ext: "jsonl").isEmpty)
            try Data().write(to: file)
            #expect(FSWalk.files(under: dir.path, ext: "jsonl") == [FileStatInfo.canonicalPath(file.path)])
            try FileManager.default.removeItem(at: file)
            #expect(FSWalk.files(under: dir.path, ext: "jsonl").isEmpty)
        }
    }

    @Test("Snapshot publication atomically replaces the previous JSON")
    func snapshotPublication() throws {
        try inDirectory { dir in
            let url = dir.appendingPathComponent("last-snapshot.json")
            try DumpJSON.publish(Data("{}".utf8), to: url)
            let bytes = Data(#"{"ranges":{}}"#.utf8)
            try DumpJSON.publish(bytes, to: url)
            #expect(try Data(contentsOf: url) == bytes)
            #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["last-snapshot.json"])
        }
    }
}
