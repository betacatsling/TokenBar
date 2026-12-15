import Foundation
import SQLite3
import Darwin

/// Bump when a parser change means previously cached numbers for live files must be re-parsed.
/// Disappeared files retain their last observed buckets/events across version bumps.
private let scanCacheVersion = 13

/// Per-file memo of a previous scan, keyed by identity + mtime + size.
public struct CachedFileScan: Codable {
    public var size: UInt64
    public var mtime: Double
    public var inode: UInt64
    public var sidecarSignature: String?
    public var buckets: [UsageBucket]
    public var tailBuckets: [UsageBucket]?
    public var position: ScanPosition?
    public var codexState: CodexScanState?
    public var events: [UsageEventRecord]?
    public var magpieDiagnostics: MagpieScanDiagnostics?

    public init(size: UInt64, mtime: Double, inode: UInt64,
                sidecarSignature: String? = nil,
                buckets: [UsageBucket] = [],
                tailBuckets: [UsageBucket]? = nil,
                position: ScanPosition? = nil,
                codexState: CodexScanState? = nil,
                events: [UsageEventRecord]? = nil,
                magpieDiagnostics: MagpieScanDiagnostics? = nil) {
        self.size = size
        self.mtime = mtime
        self.inode = inode
        self.sidecarSignature = sidecarSignature
        self.buckets = buckets
        self.tailBuckets = tailBuckets
        self.position = position
        self.codexState = codexState
        self.events = events
        self.magpieDiagnostics = magpieDiagnostics
    }
}

/// Persisted identity key for an Antigravity conversation DB usage record.
public struct AntigravityRecordKey: Codable, Hashable {
    /// Protobuf field tag (`11`, `12`, `7`) for request/trace IDs, or `nil` for positional fallback.
    public var fieldTag: Int?
    public var value: String

    public init(fieldTag: Int?, value: String) {
        self.fieldTag = fieldTag
        self.value = value
    }
}

/// One parsed usage record from an Antigravity conversation SQLite DB.
public struct AntigravityDBRecord: Codable, Hashable {
    public var keys: [AntigravityRecordKey]
    public var counts: TokenCounts
    public var seconds: Int64
    public var baseSeconds: Int64
    public var modelID: Int64
    public var modelName: String
    /// `"gen_metadata"` or `"steps"`.
    public var table: String

    public init(keys: [AntigravityRecordKey], counts: TokenCounts, seconds: Int64,
                baseSeconds: Int64, modelID: Int64, modelName: String, table: String) {
        self.keys = keys
        self.counts = counts
        self.seconds = seconds
        self.baseSeconds = baseSeconds
        self.modelID = modelID
        self.modelName = modelName
        self.table = table
    }
}

/// Cached parse of a single Antigravity `.db` file (including `-wal` freshness).
public struct CachedAntigravityDB: Codable {
    public var size: UInt64
    public var mtimeNs: Int64
    public var walSize: Int64
    public var walMtimeNs: Int64
    public var records: [AntigravityDBRecord]

    public init(size: UInt64, mtimeNs: Int64, walSize: Int64, walMtimeNs: Int64,
                records: [AntigravityDBRecord]) {
        self.size = size
        self.mtimeNs = mtimeNs
        self.walSize = walSize
        self.walMtimeNs = walMtimeNs
        self.records = records
    }
}

/// Everything a resumable scan returns.
public struct ResumedBuckets {
    public var buckets: [UsageBucket]
    public var tailBuckets: [UsageBucket]
    public var position: ScanPosition
    public var state: CodexScanState?

    public init(buckets: [UsageBucket], tailBuckets: [UsageBucket] = [],
                position: ScanPosition, state: CodexScanState? = nil) {
        self.buckets = buckets
        self.tailBuckets = tailBuckets
        self.position = position
        self.state = state
    }
}

/// Where a resumable scan should start, and the state carried into it.
public struct ResumePoint {
    public var startOffset: UInt64
    public var state: CodexScanState?

    public init(startOffset: UInt64, state: CodexScanState?) {
        self.startOffset = startOffset
        self.state = state
    }
}

/// What `resumable` hands back: the file's current totals plus reducer state.
public struct ResumableOutcome {
    public var buckets: [UsageBucket]
    public var state: CodexScanState?

    public init(buckets: [UsageBucket], state: CodexScanState?) {
        self.buckets = buckets
        self.state = state
    }
}

/// Incremental SQLite-backed scan cache persisted to Application Support.
///
/// Keeps hot entries in memory for O(1) lookups during periodic refreshes and
/// flushes *only changed rows* to SQLite in WAL mode — eliminating full-file
/// multi-megabyte JSON rewrites while transparently migrating legacy
/// `scan-cache.json` files (including retained history for deleted logs).
public final class ScanCache {
    private var entries: [String: CachedFileScan] = [:]
    private var agyEntries: [String: CachedAntigravityDB] = [:]
    private var dirtyFilePaths: Set<String> = []
    private var deletedFilePaths: Set<String> = []
    private var dirtyAgyPaths: Set<String> = []
    private var deletedAgyPaths: Set<String> = []
    private var _generation: UInt64 = 1
    private var metadataDirty = false
    private var writableSchema = true
    private var migrationPending = false
    private var legacyPayloads: [String: Data] = [:]
    let identity = UUID()
    private var resetID = UUID()
    var sessionIdentity: UUID {
        lock.lock(); defer { lock.unlock() }
        return resetID
    }

    private let url: URL
    // A miss reads and replaces one logical cache entry. Keep it ordered with
    // clear, save and competing scans, including reentrant collector callbacks.
    private let lock = NSRecursiveLock()
    private var db: OpaquePointer?

    /// Fingerprinted window for `ScanPosition.guardHash`.
    public static let guardLength = 64

    /// Default SQLite cache location in Application Support.
    public static var defaultURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("TokenBar/scan-cache.sqlite")
    }

    /// Legacy JSON file path migrated automatically on first launch.
    public static var legacyJSONURL: URL {
        defaultURL.deletingLastPathComponent().appendingPathComponent("scan-cache.json")
    }

    private struct LegacyPersisted: Decodable {
        enum CodingKeys: String, CodingKey { case version, files }
        var source = Data()
        var version: Int
        var files: [String: CachedFileScan]
    }

    private static let sqliteMagic = Data("SQLite format 3\0".utf8)
    private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    public var cacheURL: URL { url }

    /// Monotonically increases whenever any cached entry is added, updated, or cleared.
    public var generation: UInt64 {
        lock.lock(); defer { lock.unlock() }
        return _generation
    }

    public init(url: URL = ScanCache.defaultURL) {
        self.url = url
        initializeStore()
    }

    deinit {
        if let db {
            sqlite3_close_v2(db)
        }
    }

    // MARK: - SQLite lifecycle & legacy migration

    private func initializeStore() {
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)

        // Serialize the JSON-to-SQLite pathname handoff between app and CLI. The
        // directory is stable across the rename, and the kernel releases the lock on exit.
        let directory = open(url.deletingLastPathComponent().path, O_RDONLY)
        guard directory >= 0 else { return }
        defer { close(directory) }
        guard flock(directory, LOCK_EX) == 0 else { return }
        defer { flock(directory, LOCK_UN) }

        let backup = url.appendingPathExtension("legacy-json")
        var legacy: LegacyPersisted?
        if fm.fileExists(atPath: url.path), !Self.isSQLiteFile(atPath: url.path) {
            guard let decoded = Self.readLegacy(url) else { return }
            guard decoded.version <= scanCacheVersion else { applyLegacy(decoded); return }
            legacy = decoded
            do {
                // Never discard an earlier backup. If it differs, leave the
                // current source in place rather than losing either history.
                if fm.fileExists(atPath: backup.path) {
                    guard fm.contentsEqual(atPath: backup.path, andPath: url.path) else {
                        applyLegacy(decoded)
                        return
                    }
                    try fm.removeItem(at: url)
                } else {
                    try fm.moveItem(at: url, to: backup)
                }
            } catch {
                applyLegacy(decoded)
                return
            }
        }

        openDatabase()
        guard db != nil else {
            if let legacy { applyLegacy(legacy) }
            return
        }
        guard createSchema(), (try? loadFromSQLite()) != nil else {
            writableSchema = false
            if let legacy { applyLegacy(legacy) }
            return
        }

        guard writableSchema else { return }
        if readMeta(key: "migrated_from_json") == "1" {
            persistChangesLocked()
            return
        }
        // A process can exit after moving inline JSON but before committing the import.
        legacy = legacy ?? Self.readLegacy(backup)
        if legacy == nil, url.lastPathComponent == "scan-cache.sqlite" {
            legacy = Self.readLegacy(url.deletingLastPathComponent().appendingPathComponent("scan-cache.json"))
        }
        if let legacy {
            guard legacy.version <= scanCacheVersion else { applyLegacy(legacy); writableSchema = false; return }
            guard preserveMissingPayloads(from: legacy) else { return }
            applyLegacy(legacy)
            migrationPending = true
        }
        persistChangesLocked()
    }

    private static func readLegacy(_ url: URL) -> LegacyPersisted? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        guard var decoded = try? JSONDecoder().decode(LegacyPersisted.self, from: data) else { return nil }
        decoded.source = data
        return decoded
    }

    private static func isSQLiteFile(atPath path: String) -> Bool {
        guard let handle = FileHandle(forReadingAtPath: path) else { return false }
        defer { try? handle.close() }
        guard let prefix = try? handle.read(upToCount: sqliteMagic.count) else { return false }
        return prefix == sqliteMagic
    }

    private func openDatabase() {
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        if sqlite3_open_v2(url.path, &handle, flags, nil) == SQLITE_OK, let handle {
            sqlite3_busy_timeout(handle, 2000)
            sqlite3_exec(handle, "PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL;", nil, nil, nil)
            self.db = handle
        } else if let handle {
            sqlite3_close_v2(handle)
        }
    }

    private func createSchema() -> Bool {
        guard let db else { return false }
        let sql = """
            CREATE TABLE IF NOT EXISTS meta (
                key TEXT PRIMARY KEY,
                value TEXT NOT NULL
            );
            CREATE TABLE IF NOT EXISTS file_scans (
                path TEXT PRIMARY KEY,
                size INTEGER NOT NULL,
                mtime REAL NOT NULL,
                inode INTEGER NOT NULL,
                sidecar_sig TEXT,
                payload BLOB NOT NULL
            );
            CREATE TABLE IF NOT EXISTS agy_db_scans (
                path TEXT PRIMARY KEY,
                size INTEGER NOT NULL,
                mtime_ns INTEGER NOT NULL,
                wal_size INTEGER NOT NULL,
                wal_mtime_ns INTEGER NOT NULL,
                payload BLOB NOT NULL
            );
            """
        return sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK
    }

    private func readMeta(key: String) -> String? {
        guard let db else { return nil }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT value FROM meta WHERE key = ?", -1, &stmt, nil) == SQLITE_OK,
              let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, key, -1, Self.sqliteTransient)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return SQLiteReader.columnText(stmt, 0)
    }

    private func writeMeta(key: String, value: String) -> Bool {
        guard let db else { return false }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO meta(key, value) VALUES (?, ?)", -1, &stmt, nil) == SQLITE_OK,
              let stmt else { return false }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, key, -1, Self.sqliteTransient)
        sqlite3_bind_text(stmt, 2, value, -1, Self.sqliteTransient)
        return sqlite3_step(stmt) == SQLITE_DONE
    }

    /// SQLite owns its column buffers until the next step. Copy bounded batches
    /// before dispatching JSON decoding, with a private decoder per worker.
    private func loadRows<Header, Value>(
        _ sql: String, payloadColumn: Int32,
        header: (OpaquePointer) -> Header,
        decode: (Header, Data, JSONDecoder) throws -> Value
    ) throws -> [String: Value] {
        var result: [String: Value] = [:]
        var statement: OpaquePointer?
        guard let db, sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else { throw SQLiteReader.ReadError.queryFailed(sqlite3_errcode(db)) }
        defer { sqlite3_finalize(statement) }

        var batch: [(String, Header, Data)] = []
        var byteCount = 0
        func drain() {
            guard !batch.isEmpty else { return }
            let rows = batch
            let workers = min(4, rows.count)
            let resultLock = NSLock()
            DispatchQueue.concurrentPerform(iterations: workers) { worker in
                let decoder = JSONDecoder()
                var entries: [String: Value] = [:]
                for index in stride(from: worker, to: rows.count, by: workers) {
                    let (path, metadata, payload) = rows[index]
                    entries[path] = try? decode(metadata, payload, decoder)
                }
                resultLock.lock()
                result.merge(entries) { _, new in new }
                resultLock.unlock()
            }
            batch.removeAll(keepingCapacity: true)
            byteCount = 0
        }

        while try SQLiteReader.next(statement) {
            guard let path = SQLiteReader.columnText(statement, 0),
                  let payload = SQLiteReader.columnBlob(statement, payloadColumn) else { continue }
            batch.append((path, header(statement), payload))
            byteCount += payload.count
            if byteCount >= 4 * 1024 * 1024 { drain() }
        }
        drain()
        return result
    }

    private func loadFromSQLite() throws {
        guard let db, sqlite3_exec(db, "BEGIN", nil, nil, nil) == SQLITE_OK else {
            throw SQLiteReader.ReadError.queryFailed(sqlite3_errcode(db))
        }
        defer { sqlite3_exec(db, "ROLLBACK", nil, nil, nil) }
        let storedVersion = readMeta(key: "schema_version").flatMap(Int.init)
        entries = try loadRows("SELECT path, payload FROM file_scans", payloadColumn: 1, header: { _ in () }) {
            _, data, decoder in try decoder.decode(CachedFileScan.self, from: data)
        }
        agyEntries = try loadRows(
            "SELECT path, size, mtime_ns, wal_size, wal_mtime_ns, payload FROM agy_db_scans",
            payloadColumn: 5, header: { stmt in
                CachedAntigravityDB(size: UInt64(bitPattern: sqlite3_column_int64(stmt, 1)),
                                    mtimeNs: sqlite3_column_int64(stmt, 2),
                                    walSize: sqlite3_column_int64(stmt, 3),
                                    walMtimeNs: sqlite3_column_int64(stmt, 4), records: [])
            }
        ) { metadata, data, decoder in
            var entry = metadata
            entry.records = try decoder.decode([AntigravityDBRecord].self, from: data)
            return entry
        }
        if let storedVersion, storedVersion > scanCacheVersion {
            writableSchema = false
            return
        }
        if storedVersion != scanCacheVersion {
            invalidateLiveEntriesForUpgrade(from: storedVersion)
            deletedAgyPaths.formUnion(agyEntries.keys)
            agyEntries.removeAll()
            metadataDirty = true
        }
    }

    /// json_each returns each original JSON object, including unknown fields,
    /// array order, and unsigned integers outside SQLite's signed integer range.
    /// Keep these bytes for the one copy of a deleted log that can never be rebuilt.
    private func preserveMissingPayloads(from legacy: LegacyPersisted) -> Bool {
        guard let db else { return false }
        let missing = Set(legacy.files.keys.filter { entries[$0] == nil && !FileStatInfo.exists(at: $0) })
        guard !missing.isEmpty else { return true }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT key, value FROM json_each(?, '$.files')", -1, &stmt, nil) == SQLITE_OK,
              let stmt else { return false }
        defer { sqlite3_finalize(stmt) }
        let bound = legacy.source.withUnsafeBytes { bytes in
            sqlite3_bind_text64(stmt, 1, bytes.baseAddress?.assumingMemoryBound(to: CChar.self),
                                UInt64(bytes.count), Self.sqliteTransient, UInt8(SQLITE_UTF8))
        }
        guard bound == SQLITE_OK else { return false }
        do {
            while try SQLiteReader.next(stmt) {
                if let path = SQLiteReader.columnText(stmt, 0), missing.contains(path) {
                    legacyPayloads[path] = SQLiteReader.columnBlob(stmt, 1)
                }
            }
        } catch { return false }
        return legacyPayloads.count == missing.count
    }

    private func applyLegacy(_ legacy: LegacyPersisted) {
        for (path, var entry) in legacy.files where entries[path] == nil {
            if needsReparse(path, from: legacy.version), FileStatInfo.exists(at: path) {
                entry.mtime = -1
                entry.position = nil
                entry.codexState = nil
            }
            entries[path] = entry
            dirtyFilePaths.insert(path)
        }
        metadataDirty = true
        _generation &+= 1
    }

    private func needsReparse(_ path: String, from version: Int?) -> Bool {
        if version == 11 || version == 12 {
            // v13 changes only Codex delayed mirror detection.
            if path.hasSuffix(".jsonl"), (path as NSString).lastPathComponent.hasPrefix("rollout-") { return true }
            if version == 12 { return false }
            // v12 changes Gemini mixed-array parsing and SQLite reader error handling.
            return path.hasSuffix(".db") || (path.contains("/chats/session-") && path.hasSuffix(".json"))
        }
        return (version ?? 0) < scanCacheVersion
    }

    private func invalidateLiveEntriesForUpgrade(from version: Int?) {
        for path in entries.keys where needsReparse(path, from: version) && FileStatInfo.exists(at: path) {
            entries[path]?.mtime = -1
            entries[path]?.position = nil
            entries[path]?.codexState = nil
            dirtyFilePaths.insert(path)
        }
    }

    // MARK: - Query & stat helpers

    /// History already observed under this configured root. A deleted log must
    /// not silently erase consumption; collectors still deduplicate these rows.
    public func retainedPaths(under root: String) -> [String] {
        let prefix = root.hasSuffix("/") ? root : root + "/"
        lock.lock(); defer { lock.unlock() }
        return entries.keys.filter { $0 == root || $0.hasPrefix(prefix) }.sorted()
    }

    func retainedFileSize(for path: String) -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        return entries[path]?.size ?? 0
    }

    public func retainedState(for path: String) -> CodexScanState? {
        lock.lock(); defer { lock.unlock() }
        return entries[path]?.codexState
    }

    /// Returns cached `CodexScanState` without opening the file when `(inode, size, mtime)`
    /// still match the on-disk file, avoiding repeated head reads (`probeMeta`) on idle ticks.
    public func cachedCodexStateIfUnchanged(for path: String) -> CodexScanState? {
        guard let st = FileStatInfo.read(at: path) else {
            lock.lock(); defer { lock.unlock() }
            return entries[path]?.codexState
        }
        lock.lock(); defer { lock.unlock() }
        guard let hit = entries[path],
              hit.size == st.size,
              hit.inode == st.inode,
              abs(hit.mtime - st.mtime) < 1e-6 else { return nil }
        return hit.codexState
    }

    public func cachedMagpieDiagnosticsIfUnchanged(for path: String) -> MagpieScanDiagnostics? {
        guard let st = FileStatInfo.read(at: path) else { return nil }
        lock.lock(); defer { lock.unlock() }
        guard let hit = entries[path],
              hit.size == st.size,
              hit.inode == st.inode,
              abs(hit.mtime - st.mtime) < 1e-6 else { return nil }
        return hit.magpieDiagnostics
    }

    public func storeMagpieDiagnostics(_ diagnostics: MagpieScanDiagnostics, for path: String) {
        guard let st = FileStatInfo.read(at: path) else { return }
        lock.lock()
        if var hit = entries[path],
           hit.size == st.size,
           hit.inode == st.inode,
           abs(hit.mtime - st.mtime) < 1e-6,
           hit.magpieDiagnostics != diagnostics {
            hit.magpieDiagnostics = diagnostics
            entries[path] = hit
            dirtyFilePaths.insert(path)
        }
        lock.unlock()
    }

    public func missingPathCount(under roots: [String]) -> Int {
        let prefixes = roots.map { $0.hasSuffix("/") ? $0 : $0 + "/" }
        lock.lock()
        let paths = Array(entries.keys)
        lock.unlock()
        return paths.reduce(0) { count, path in
            guard roots.contains(path) || prefixes.contains(where: { path.hasPrefix($0) }) else { return count }
            return count + (FileStatInfo.exists(at: path) ? 0 : 1)
        }
    }

    /// Stat signature of a set of files, folding in size and nanosecond mtime.
    public static func signature(of paths: [String]) -> String {
        var parts: [String] = []
        parts.reserveCapacity(paths.count)
        for path in paths {
            guard let st = FileStatInfo.read(at: path) else {
                parts.append("\(path)#-")
                continue
            }
            parts.append("\(path)#\(st.size)#\(st.mtimeNs)")
        }
        return parts.joined(separator: "|")
    }

    // MARK: - Memoized file scans

    public func buckets(for path: String,
                        sidecars: [String] = [],
                        compute: (UInt64) throws -> [UsageBucket]) -> [UsageBucket] {
        lock.lock(); defer { lock.unlock() }
        guard let st = FileStatInfo.read(at: path) else {
            return entries[path]?.buckets ?? []
        }
        let sig = Self.signature(of: sidecars)
        let storedSig = sig.isEmpty ? nil : sig

        if let hit = entries[path],
           hit.size == st.size,
           hit.inode == st.inode,
           abs(hit.mtime - st.mtime) < 1e-6,
           hit.sidecarSignature == storedSig {
            return hit.buckets
        }

        guard let fresh = try? compute(st.size) else {
            return entries[path]?.buckets ?? []
        }

        legacyPayloads.removeValue(forKey: path)
        entries[path] = CachedFileScan(size: st.size, mtime: st.mtime, inode: st.inode,
                                       sidecarSignature: storedSig, buckets: fresh)
        dirtyFilePaths.insert(path)
        deletedFilePaths.remove(path)
        _generation &+= 1
        return fresh
    }

    /// Ensures `path` is up to date in the cache and returns `(events, didChange)`.
    public func eventsWithChangeFlag(for path: String,
                                     sidecars: [String] = [],
                                     compute: () throws -> [UsageEventRecord]) -> (events: [UsageEventRecord], changed: Bool) {
        lock.lock(); defer { lock.unlock() }
        guard let st = FileStatInfo.read(at: path) else {
            return (entries[path]?.events ?? [], false)
        }
        let signature = Self.signature(of: sidecars)
        let storedSignature = signature.isEmpty ? nil : signature

        if let hit = entries[path],
           hit.size == st.size,
           hit.inode == st.inode,
           abs(hit.mtime - st.mtime) < 1e-6,
           hit.sidecarSignature == storedSignature,
           let events = hit.events {
            return (events, false)
        }

        guard let fresh = try? compute() else {
            return (entries[path]?.events ?? [], false)
        }

        legacyPayloads.removeValue(forKey: path)
        entries[path] = CachedFileScan(size: st.size, mtime: st.mtime, inode: st.inode,
                                       sidecarSignature: storedSignature, buckets: [],
                                       events: fresh)
        dirtyFilePaths.insert(path)
        deletedFilePaths.remove(path)
        _generation &+= 1
        return (fresh, true)
    }

    public func events(for path: String,
                       sidecars: [String] = [],
                       compute: () throws -> [UsageEventRecord]) -> [UsageEventRecord] {
        eventsWithChangeFlag(for: path, sidecars: sidecars, compute: compute).events
    }

    /// Refreshes `path` only when its stat/sidecars changed, returning `true` if re-parsed.
    /// Avoids copying cached `[UsageEventRecord]` arrays when nothing changed on disk.
    @discardableResult
    public func ensureEventsFresh(for path: String,
                                  sidecars: [String] = [],
                                  compute: () throws -> [UsageEventRecord]) -> Bool {
        eventsWithChangeFlag(for: path, sidecars: sidecars, compute: compute).changed
    }

    /// Resumable incremental scan for append-only Codex rollouts.
    public func resumable(for path: String,
                          baseline: CodexUsageVec? = nil,
                          dependencyHash: String? = nil,
                          compute: (ResumePoint) -> ResumedBuckets?) -> ResumableOutcome {
        lock.lock(); defer { lock.unlock() }
        guard let st = FileStatInfo.read(at: path) else {
            guard let entry = entries[path] else { return ResumableOutcome(buckets: [], state: nil) }
            return ResumableOutcome(buckets: mergeBuckets(entry.buckets + (entry.tailBuckets ?? [])),
                                    state: entry.codexState)
        }

        func combined(_ entry: CachedFileScan) -> ResumableOutcome {
            ResumableOutcome(buckets: mergeBuckets(entry.buckets + (entry.tailBuckets ?? [])),
                             state: entry.codexState)
        }

        func dependenciesOK(_ state: CodexScanState?) -> Bool {
            (state?.baselineUsed ?? .zero) == (baseline ?? .zero)
                && state?.parentDependencyHash == dependencyHash
        }

        let previous = entries[path]

        if let hit = previous,
           hit.size == st.size,
           hit.inode == st.inode,
           abs(hit.mtime - st.mtime) < 1e-6,
           dependenciesOK(hit.codexState) {
            return combined(hit)
        }

        var carried: [UsageBucket] = []
        var point = ResumePoint(startOffset: 0, state: nil)
        if let hit = previous,
           hit.inode == st.inode,
           st.size > hit.size,
           let position = hit.position,
           hit.codexState != nil,
           dependenciesOK(hit.codexState),
           Self.guardMatches(path: path, position: position) {
            point = ResumePoint(startOffset: position.resumeOffset, state: hit.codexState)
            carried = hit.buckets
        }

        guard let fresh = compute(point) else {
            return previous.map(combined) ?? ResumableOutcome(buckets: [], state: nil)
        }

        let compacted = mergeBuckets(carried + fresh.buckets)
        legacyPayloads.removeValue(forKey: path)
        entries[path] = CachedFileScan(size: st.size, mtime: st.mtime, inode: st.inode,
                                       sidecarSignature: nil,
                                       buckets: compacted,
                                       tailBuckets: fresh.tailBuckets,
                                       position: fresh.position,
                                       codexState: fresh.state,
                                       events: nil)
        dirtyFilePaths.insert(path)
        deletedFilePaths.remove(path)
        _generation &+= 1

        return ResumableOutcome(buckets: mergeBuckets(compacted + fresh.tailBuckets),
                                state: fresh.state)
    }

    // MARK: - Antigravity per-DB cache (backed by SQLite `agy_db_scans`)

    public func antigravityRecords(
        for canonicalPath: String,
        compute: () throws -> [AntigravityDBRecord]
    ) throws -> [AntigravityDBRecord] {
        lock.lock(); defer { lock.unlock() }
        guard let st = FileStatInfo.read(at: canonicalPath) else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        let wal = FileStatInfo.read(at: canonicalPath + "-wal")
        let walSize = wal.map { Int64(bitPattern: $0.size) } ?? -1
        let walMtimeNs = wal?.mtimeNs ?? -1

        if let hit = agyEntries[canonicalPath],
           hit.size == st.size,
           hit.mtimeNs == st.mtimeNs,
           hit.walSize == walSize,
           hit.walMtimeNs == walMtimeNs {
            return hit.records
        }

        let fresh = try compute()

        agyEntries[canonicalPath] = CachedAntigravityDB(
            size: st.size, mtimeNs: st.mtimeNs,
            walSize: walSize, walMtimeNs: walMtimeNs,
            records: fresh
        )
        dirtyAgyPaths.insert(canonicalPath)
        deletedAgyPaths.remove(canonicalPath)
        _generation &+= 1
        return fresh
    }

    /// Prunes Antigravity DB rows that are no longer present in the discovered set.
    public func pruneAntigravityDBs(keeping visited: Set<String>) {
        lock.lock()
        let stale = agyEntries.keys.filter { !visited.contains($0) }
        for path in stale {
            agyEntries.removeValue(forKey: path)
            dirtyAgyPaths.remove(path)
            deletedAgyPaths.insert(path)
        }
        if !stale.isEmpty { _generation &+= 1 }
        lock.unlock()
    }

    // MARK: - Resume guard fingerprinting

    public static func guardMatches(path: String, position: ScanPosition) -> Bool {
        let length = position.guardLength
        guard length > 0, length <= guardLength,
              position.resumeOffset >= UInt64(length) else { return false }
        guard let handle = FileHandle(forReadingAtPath: path) else { return false }
        defer { try? handle.close() }
        guard (try? handle.seek(toOffset: position.resumeOffset - UInt64(length))) != nil,
              let window = try? handle.read(upToCount: length),
              window.count == length else { return false }
        return FNV1a.hash(window) == position.guardHash
    }

    public static func guardWindow(for path: String, endingAt offset: UInt64) -> (length: Int, hash: UInt32) {
        let length = Int(min(UInt64(guardLength), offset))
        guard length > 0, let handle = FileHandle(forReadingAtPath: path) else { return (0, 0) }
        defer { try? handle.close() }
        guard (try? handle.seek(toOffset: offset - UInt64(length))) != nil,
              let window = try? handle.read(upToCount: length),
              window.count == length else { return (0, 0) }
        return (length, FNV1a.hash(window))
    }

    // MARK: - Persistence

    /// Incrementally flushes only changed rows to SQLite inside one transaction.
    /// Zero disk I/O when nothing changed.
    public func save(force: Bool = false) {
        lock.lock()
        defer { lock.unlock() }
        persistChangesLocked()
    }

    public func flushIfDirty() {
        save(force: true)
    }

    public func clear() {
        lock.lock()
        resetID = UUID()
        var removedFiles: [String] = []
        for path in entries.keys where FileStatInfo.exists(at: path) {
            removedFiles.append(path)
        }
        for path in removedFiles {
            entries.removeValue(forKey: path)
            dirtyFilePaths.remove(path)
            deletedFilePaths.insert(path)
        }
        for path in agyEntries.keys {
            deletedAgyPaths.insert(path)
        }
        agyEntries.removeAll()
        dirtyAgyPaths.removeAll()
        _generation &+= 1
        lock.unlock()
    }

    private func persistChangesLocked() {
        guard writableSchema, let db else { return }
        let hasWork = metadataDirty || migrationPending
            || !dirtyFilePaths.isEmpty || !deletedFilePaths.isEmpty
            || !dirtyAgyPaths.isEmpty || !deletedAgyPaths.isEmpty
        guard hasWork else { return }

        guard sqlite3_exec(db, "BEGIN IMMEDIATE;", nil, nil, nil) == SQLITE_OK else { return }

        var ok = true
        let encoder = JSONEncoder()

        if !dirtyFilePaths.isEmpty {
            var upsert: OpaquePointer?
            let sql = "INSERT OR REPLACE INTO file_scans(path, size, mtime, inode, sidecar_sig, payload) VALUES (?, ?, ?, ?, ?, ?)"
            if sqlite3_prepare_v2(db, sql, -1, &upsert, nil) == SQLITE_OK, let upsert {
                defer { sqlite3_finalize(upsert) }
                for path in dirtyFilePaths {
                    guard let entry = entries[path],
                          let payload = legacyPayloads[path] ?? (try? encoder.encode(entry)) else { ok = false; break }
                    sqlite3_reset(upsert)
                    sqlite3_clear_bindings(upsert)
                    sqlite3_bind_text(upsert, 1, path, -1, Self.sqliteTransient)
                    sqlite3_bind_int64(upsert, 2, Int64(bitPattern: entry.size))
                    sqlite3_bind_double(upsert, 3, entry.mtime)
                    sqlite3_bind_int64(upsert, 4, Int64(bitPattern: entry.inode))
                    if let sig = entry.sidecarSignature {
                        sqlite3_bind_text(upsert, 5, sig, -1, Self.sqliteTransient)
                    } else {
                        sqlite3_bind_null(upsert, 5)
                    }
                    let bound = payload.withUnsafeBytes { raw in
                        sqlite3_bind_blob64(upsert, 6, raw.baseAddress, UInt64(raw.count), Self.sqliteTransient)
                    }
                    if bound != SQLITE_OK || sqlite3_step(upsert) != SQLITE_DONE { ok = false; break }
                }
            } else {
                ok = false
            }
        }

        if ok, !deletedFilePaths.isEmpty {
            var del: OpaquePointer?
            if sqlite3_prepare_v2(db, "DELETE FROM file_scans WHERE path = ?", -1, &del, nil) == SQLITE_OK, let del {
                defer { sqlite3_finalize(del) }
                for path in deletedFilePaths {
                    sqlite3_reset(del)
                    sqlite3_bind_text(del, 1, path, -1, Self.sqliteTransient)
                    if sqlite3_step(del) != SQLITE_DONE { ok = false; break }
                }
            } else {
                ok = false
            }
        }

        if ok, !dirtyAgyPaths.isEmpty {
            var upsert: OpaquePointer?
            let sql = "INSERT OR REPLACE INTO agy_db_scans(path, size, mtime_ns, wal_size, wal_mtime_ns, payload) VALUES (?, ?, ?, ?, ?, ?)"
            if sqlite3_prepare_v2(db, sql, -1, &upsert, nil) == SQLITE_OK, let upsert {
                defer { sqlite3_finalize(upsert) }
                for path in dirtyAgyPaths {
                    guard let entry = agyEntries[path],
                          let payload = try? encoder.encode(entry.records) else { ok = false; break }
                    sqlite3_reset(upsert)
                    sqlite3_clear_bindings(upsert)
                    sqlite3_bind_text(upsert, 1, path, -1, Self.sqliteTransient)
                    sqlite3_bind_int64(upsert, 2, Int64(bitPattern: entry.size))
                    sqlite3_bind_int64(upsert, 3, entry.mtimeNs)
                    sqlite3_bind_int64(upsert, 4, entry.walSize)
                    sqlite3_bind_int64(upsert, 5, entry.walMtimeNs)
                    let bound = payload.withUnsafeBytes { raw in
                        sqlite3_bind_blob64(upsert, 6, raw.baseAddress, UInt64(raw.count), Self.sqliteTransient)
                    }
                    if bound != SQLITE_OK || sqlite3_step(upsert) != SQLITE_DONE { ok = false; break }
                }
            } else {
                ok = false
            }
        }

        if ok, !deletedAgyPaths.isEmpty {
            var del: OpaquePointer?
            if sqlite3_prepare_v2(db, "DELETE FROM agy_db_scans WHERE path = ?", -1, &del, nil) == SQLITE_OK, let del {
                defer { sqlite3_finalize(del) }
                for path in deletedAgyPaths {
                    sqlite3_reset(del)
                    sqlite3_bind_text(del, 1, path, -1, Self.sqliteTransient)
                    if sqlite3_step(del) != SQLITE_DONE { ok = false; break }
                }
            } else {
                ok = false
            }
        }

        if ok, (metadataDirty || migrationPending) {
            ok = writeMeta(key: "schema_version", value: String(scanCacheVersion))
            if ok && migrationPending {
                ok = writeMeta(key: "migrated_from_json", value: "1")
            }
        }

        if ok, sqlite3_exec(db, "COMMIT;", nil, nil, nil) == SQLITE_OK {
            dirtyFilePaths.removeAll()
            deletedFilePaths.removeAll()
            dirtyAgyPaths.removeAll()
            deletedAgyPaths.removeAll()
            metadataDirty = false
            migrationPending = false
            legacyPayloads.removeAll()
        } else {
            sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
        }
    }
}
