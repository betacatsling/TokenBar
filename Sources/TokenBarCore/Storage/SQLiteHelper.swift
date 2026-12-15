import Foundation
import Darwin
import SQLite3

/// Lightweight POSIX stat metadata, avoiding `FileManager.attributesOfItem`
/// Objective-C dictionary allocations on hot scan paths.
public struct FileStatInfo: Equatable {
    public var size: UInt64
    public var mtime: Double
    public var mtimeNs: Int64
    public var inode: UInt64

    public static func read(at path: String) -> FileStatInfo? {
        var st = Darwin.stat()
        let rc: Int32 = stat(path, &st)
        guard rc == 0 else { return nil }
        let sec = Int64(st.st_mtimespec.tv_sec)
        let nsec = Int64(st.st_mtimespec.tv_nsec)
        return FileStatInfo(
            size: UInt64(max(0, st.st_size)),
            mtime: Double(sec) + Double(nsec) / 1_000_000_000.0,
            mtimeNs: sec &* 1_000_000_000 &+ nsec,
            inode: UInt64(st.st_ino)
        )
    }

    static func canonicalPath(_ root: String) -> String {
        var ancestor = root
        var suffix: [String] = []
        while true {
            if let resolved = ancestor.withCString({ realpath($0, nil) }) {
                defer { free(resolved) }
                return ([String(cString: resolved)] + suffix).joined(separator: "/")
            }
            let parent = (ancestor as NSString).deletingLastPathComponent
            guard !parent.isEmpty, parent != ancestor else { return root }
            suffix.insert((ancestor as NSString).lastPathComponent, at: 0)
            ancestor = parent
        }
    }

    public static func exists(at path: String) -> Bool {
        var st = Darwin.stat()
        let rc: Int32 = stat(path, &st)
        return rc == 0
    }
}

/// Shared read-only SQLite opener that avoids dirtying `-shm` files on disk
/// whenever no live uncommitted `-wal` frames exist.
public enum SQLiteReader {
    public enum ReadError: Error {
        case openFailed(Int32)
        case walAppearedDuringRead
        case queryFailed(Int32)
        case schemaUnsupported
    }

    /// True only when `<dbPath>-wal` exists and contains uncommitted frames (> 0 bytes).
    public static func hasNonEmptyWAL(for dbPath: String) -> Bool {
        guard let info = FileStatInfo.read(at: dbPath + "-wal") else { return false }
        return info.size > 0
    }

    /// Opens `dbPath` strictly read-only, preferring `immutable=1` when `-wal`
    /// is absent or empty so SQLite does not map/initialize `-shm` on disk.
    /// Properly percent-encodes `#`, `?`, `%`, and Unicode path characters.
    public static func withReadOnlyDatabase<T>(
        at dbPath: String,
        busyTimeoutMs: Int32 = 200,
        _ body: (OpaquePointer) throws -> T
    ) throws -> T {
        let baseURI = URL(fileURLWithPath: dbPath).absoluteString + "?mode=ro"

        func openAndRun(immutable: Bool) throws -> T {
            let uri = immutable ? baseURI + "&immutable=1" : baseURI
            var handle: OpaquePointer?
            let rc = sqlite3_open_v2(uri, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil)
            guard rc == SQLITE_OK, let handle else {
                if let handle { sqlite3_close(handle) }
                throw ReadError.openFailed(rc)
            }
            defer { sqlite3_close(handle) }
            sqlite3_busy_timeout(handle, busyTimeoutMs)
            return try body(handle)
        }

        // An empty WAL alone does not make a database immutable. A writer may
        // checkpoint or use a rollback journal during our read.
        let before = FileStatInfo.read(at: dbPath)
        func unchanged() -> Bool {
            before != nil && before == FileStatInfo.read(at: dbPath)
                && !hasNonEmptyWAL(for: dbPath) && !FileStatInfo.exists(at: dbPath + "-journal")
        }
        if unchanged() {
            do {
                let result = try openAndRun(immutable: true)
                if unchanged() { return result }
            } catch ReadError.schemaUnsupported {
                if unchanged() { throw ReadError.schemaUnsupported }
            } catch {
                // Retry with SQLite locking.
            }
        }
        return try openAndRun(immutable: false)
    }

    static func next(_ statement: OpaquePointer) throws -> Bool {
        let rc = sqlite3_step(statement)
        switch rc {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: throw ReadError.queryFailed(rc)
        }
    }

    public static func columnText(_ stmt: OpaquePointer, _ index: Int32) -> String? {
        guard let cstr = sqlite3_column_text(stmt, index) else { return nil }
        return String(cString: cstr)
    }

    public static func columnBlob(_ stmt: OpaquePointer, _ index: Int32) -> Data? {
        guard let ptr = sqlite3_column_blob(stmt, index) else { return nil }
        let length = Int(sqlite3_column_bytes(stmt, index))
        guard length > 0 else { return Data() }
        return Data(bytes: ptr, count: length)
    }
}
