import Foundation
import Darwin

/// Streams a file line by line without loading it into memory.
///
/// Needed because Codex log directories reach multiple GB and individual rollout
/// files reach hundreds of MB.
public struct LineReader {
    private let handle: FileHandle
    private let chunkSize: Int
    private var buffer = Data()
    private var cursor = 0
    private var eof = false

    public init?(path: String, chunkSize: Int = 1 << 20) {
        guard let h = FileHandle(forReadingAtPath: path) else { return nil }
        self.handle = h
        self.chunkSize = max(1, chunkSize)
    }

    /// Start reading at a byte offset (used to tail large files).
    public init?(path: String, startingAt offset: UInt64, chunkSize: Int = 1 << 20) {
        guard let h = FileHandle(forReadingAtPath: path) else { return nil }
        self.handle = h
        self.chunkSize = max(1, chunkSize)
        if offset > 0 {
            do {
                try h.seek(toOffset: offset - 1)
                if try h.read(upToCount: 1)?.first != 10 { _ = nextLine() }
            } catch {
                try? h.close()
                return nil
            }
        }
    }

    public mutating func nextLine() -> Data? {
        var search = cursor
        while true {
            if let end = newlineIndex(in: buffer, from: search) {
                let line = buffer.subdata(in: cursor..<end)
                cursor = end + 1
                return line
            }
            if eof {
                guard cursor < buffer.count else { return nil }
                defer { cursor = buffer.count }
                return buffer.subdata(in: cursor..<buffer.count)
            }
            // Compact once per refill, never once per line.
            if cursor > 0 {
                buffer = buffer.subdata(in: cursor..<buffer.count)
                cursor = 0
            }
            search = buffer.count
            guard let chunk = try? handle.read(upToCount: chunkSize), !chunk.isEmpty else {
                eof = true
                continue
            }
            buffer.append(chunk)
        }
    }

    public func close() { try? handle.close() }

    public static func forEachLine(path: String, startingAt offset: UInt64 = 0, _ body: (Data) -> Void) {
        guard var reader = LineReader(path: path, startingAt: offset) else { return }
        while let line = reader.nextLine() {
            if !line.isEmpty { body(line) }
        }
        reader.close()
    }

    public static func forEachLineWhile(path: String, startingAt offset: UInt64 = 0,
                                        _ body: (Data) -> Bool) {
        guard var reader = LineReader(path: path, startingAt: offset) else { return }
        while let line = reader.nextLine() {
            if line.isEmpty { continue }
            if !body(line) { break }
        }
        reader.close()
    }
}

// MARK: - Offset-tracking scan

/// Where a scan stopped, plus a fingerprint of the bytes just before it.
public struct ScanPosition: Codable, Hashable {
    public var resumeOffset: UInt64
    public var guardLength: Int
    public var guardHash: UInt32

    public init(resumeOffset: UInt64, guardLength: Int, guardHash: UInt32) {
        self.resumeOffset = resumeOffset
        self.guardLength = guardLength
        self.guardHash = guardHash
    }
}

/// Result of a scan that tracked byte offsets.
public struct LineScanResult {
    public var resumeOffset: UInt64
    public var tail: Data?

    public init(resumeOffset: UInt64, tail: Data?) {
        self.resumeOffset = resumeOffset
        self.tail = tail
    }
}

public enum FNV1a {
    public static func hash(_ data: Data) -> UInt32 {
        var h: UInt32 = 0x811c9dc5
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            for i in 0..<raw.count {
                h ^= UInt32(base[i])
                h = h &* 0x01000193
            }
        }
        return h
    }
}

/// Line-at-a-time scan that reports the byte offset it stopped at.
public enum LineScanner {
    @discardableResult
    public static func scan(path: String, from start: UInt64, chunkSize: Int = 1 << 20,
                            _ body: (Data) -> Void) -> LineScanResult? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        guard chunkSize > 0 else { return nil }
        if start > 0, (try? handle.seek(toOffset: start)) == nil { return nil }

        var search = 0
        let carriageReturn = UInt8(ascii: "\r")
        var buffer = Data()
        var cursor = 0
        var resumeOffset = start
        var eof = false

        while true {
            if let index = newlineIndex(in: buffer, from: search) {
                var line = Data(buffer[cursor..<index])
                if line.last == carriageReturn { line.removeLast() }
                if !line.isEmpty { body(line) }
                resumeOffset += UInt64(index + 1 - cursor)
                cursor = index + 1
                if cursor == buffer.count {
                    buffer.removeAll(keepingCapacity: true)
                    cursor = 0
                } else if cursor >= (1 << 19) {
                    buffer = Data(buffer[cursor...])
                    cursor = 0
                }
                search = cursor
                continue
            }

            search = buffer.count
            if eof { break }
            let chunk: Data?
            do {
                chunk = try handle.read(upToCount: chunkSize)
            } catch {
                return nil
            }
            if let chunk, !chunk.isEmpty { buffer.append(chunk) } else { eof = true }
        }

        return LineScanResult(resumeOffset: resumeOffset,
                              tail: cursor < buffer.count ? Data(buffer[cursor...]) : nil)
    }
}

private func newlineIndex(in data: Data, from offset: Int) -> Int? {
    guard offset < data.count else { return nil }
    return data.withUnsafeBytes { bytes in
        guard let base = bytes.baseAddress,
              let match = memchr(base + offset, 10, bytes.count - offset) else { return nil }
        return base.distance(to: UnsafeRawPointer(match))
    }
}

// MARK: - Cheap pre-filter

public extension Data {
    /// Substring search on raw bytes.
    func containsBytes(_ needle: [UInt8]) -> Bool {
        guard !needle.isEmpty, count >= needle.count else { return false }
        return withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return false }
            let limit = count - needle.count
            let first = needle[0]
            var i = 0
            while i <= limit {
                if base[i] == first {
                    var j = 1
                    while j < needle.count, base[i + j] == needle[j] { j += 1 }
                    if j == needle.count { return true }
                }
                i += 1
            }
            return false
        }
    }

    /// True when any of `needles` occurs in one pass over the buffer.
    func containsAnyBytes(_ needles: [[UInt8]]) -> Bool {
        let usable = needles.filter { !$0.isEmpty && count >= $0.count }
        guard !usable.isEmpty else { return false }
        return withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return false }
            var i = 0
            while i < count {
                let byte = base[i]
                for needle in usable where needle[0] == byte && i + needle.count <= count {
                    var j = 1
                    while j < needle.count, base[i + j] == needle[j] { j += 1 }
                    if j == needle.count { return true }
                }
                i += 1
            }
            return false
        }
    }
}

public enum Needles {
    public static let usage = Array("\"usage\"".utf8)
    public static let modelChange = Array("\"model_change\"".utf8)
    public static let tokenCount = Array("\"token_count\"".utf8)
    public static let tokenUsageRecord = Array("\"token_usage_record\"".utf8)
    public static let turnContext = Array("\"turn_context\"".utf8)
    public static let sessionMeta = Array("\"session_meta\"".utf8)
    public static let codexRelevant = [tokenCount, tokenUsageRecord, turnContext, sessionMeta]
}

// MARK: - Filesystem walking

public enum FSWalk {
    private struct DirectoryStamp: Equatable {
        let inode: UInt64
        let mtime: timespec
        let ctime: timespec

        init?(_ path: String) {
            var st = stat()
            guard stat(path, &st) == 0 else { return nil }
            inode = st.st_ino
            mtime = st.st_mtimespec
            ctime = st.st_ctimespec
        }

        static func == (a: Self, b: Self) -> Bool {
            a.inode == b.inode && a.mtime.tv_sec == b.mtime.tv_sec && a.mtime.tv_nsec == b.mtime.tv_nsec
                && a.ctime.tv_sec == b.ctime.tv_sec && a.ctime.tv_nsec == b.ctime.tv_nsec
        }
    }

    private final class Listing {
        let directories: [String: DirectoryStamp]
        let files: [String]
        init(_ directories: [String: DirectoryStamp], _ files: [String]) {
            self.directories = directories
            self.files = files
        }
    }

    private static let listings: NSCache<NSString, Listing> = {
        let cache = NSCache<NSString, Listing>()
        cache.countLimit = 32
        return cache
    }()

    /// Validate every previously visited directory. Adding a nested file changes
    /// its immediate parent, even when the root's timestamps stay unchanged.
    public static func files(under root: String, ext: String) -> [String] {
        let key = (root + "\0" + ext) as NSString
        if let cached = listings.object(forKey: key),
           cached.directories.allSatisfy({ DirectoryStamp($0.key) == $0.value }) {
            return cached.files
        }
        guard let rootStamp = DirectoryStamp(root) else { return [] }
        var directories = [root: rootStamp]
        var complete = true
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey]
        let resourceKeys = Set(keys)
        guard let walker = FileManager.default.enumerator(at: URL(fileURLWithPath: root),
                includingPropertiesForKeys: keys, options: [.skipsHiddenFiles, .skipsPackageDescendants],
                errorHandler: { _, _ in complete = false; return true }) else { return [] }
        var files: [String] = []
        for case let url as URL in walker {
            guard let values = try? url.resourceValues(forKeys: resourceKeys) else { complete = false; continue }
            if values.isDirectory == true {
                if values.isSymbolicLink != true {
                    guard let stamp = DirectoryStamp(url.path) else { complete = false; continue }
                    directories[url.path] = stamp
                }
            } else if url.pathExtension == ext {
                files.append(url.path)
            }
        }
        if complete { listings.setObject(Listing(directories, files), forKey: key) }
        return files
    }
}
