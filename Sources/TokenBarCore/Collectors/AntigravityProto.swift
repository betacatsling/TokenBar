import Foundation
import SQLite3

/// Minimal protobuf wire decoder and SQLite reader for Antigravity conversation
/// databases (schema v1). Reads only usage metadata blobs, never transcript text.
public enum AntigravityProto {
    public enum WireValue {
        case varint(UInt64)
        case bytes(Data)
    }

    public enum DecodeError: Error {
        case invalidVarint
        case invalidField
        case truncatedField
    }

    public static func decodeFields(_ data: Data) throws -> [Int: [WireValue]] {
        var fields: [Int: [WireValue]] = [:]
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            let count = raw.count
            var offset = 0

            func readVarint() throws -> UInt64 {
                var value: UInt64 = 0
                var shift = 0
                while shift < 70 {
                    guard offset < count else { throw DecodeError.invalidVarint }
                    let byte = base[offset]
                    offset += 1
                    if shift == 63 && byte > 1 { throw DecodeError.invalidVarint }
                    value |= UInt64(byte & 0x7f) << UInt64(shift)
                    if byte < 0x80 { return value }
                    shift += 7
                }
                throw DecodeError.invalidVarint
            }

            while offset < count {
                let tag = try readVarint()
                let number = Int(tag >> 3)
                let wire = Int(tag & 0x07)
                guard number > 0, (wire == 0 || wire == 1 || wire == 2 || wire == 5) else {
                    throw DecodeError.invalidField
                }
                if wire == 0 {
                    fields[number, default: []].append(.varint(try readVarint()))
                } else {
                    let length: Int
                    switch wire {
                    case 2:
                        let lenU64 = try readVarint()
                        guard lenU64 <= UInt64(count - offset) else { throw DecodeError.truncatedField }
                        length = Int(lenU64)
                    case 1:
                        length = 8
                    default: // 5
                        length = 4
                    }
                    let end = offset + length
                    guard end <= count else { throw DecodeError.truncatedField }
                    if wire == 2 {
                        fields[number, default: []].append(.bytes(Data(bytes: base + offset, count: length)))
                    }
                    offset = end
                }
            }
        }
        return fields
    }

    public static func number(_ fields: [Int: [WireValue]], _ key: Int) -> Int64 {
        guard let values = fields[key] else { return 0 }
        for v in values {
            if case .varint(let n) = v { return Int64(bitPattern: n) }
        }
        return 0
    }

    public static func bytes(_ fields: [Int: [WireValue]], _ key: Int) -> Data? {
        guard let values = fields[key] else { return nil }
        for v in values {
            if case .bytes(let d) = v { return d }
        }
        return nil
    }

    public static func nested(_ fields: [Int: [WireValue]], _ key: Int) throws -> [Int: [WireValue]] {
        guard let d = bytes(fields, key), !d.isEmpty else { return [:] }
        return try decodeFields(d)
    }

    public static func text(_ fields: [Int: [WireValue]], _ key: Int) -> String {
        guard let d = bytes(fields, key), d.count <= 256 else { return "" }
        return String(decoding: d, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static let modelPrefixRegex = try! NSRegularExpression(
        pattern: #"^(gemini|claude|gpt)[\s-]"#,
        options: [.caseInsensitive]
    )
    private static let normalizeModelRegex = try! NSRegularExpression(
        pattern: #"[\s()]+"#,
        options: []
    )

    static func normalizeModelName(_ candidates: [String]) -> String {
        for raw in candidates {
            let range = NSRange(raw.startIndex..<raw.endIndex, in: raw)
            if modelPrefixRegex.firstMatch(in: raw, options: [], range: range) != nil {
                let lowered = raw.lowercased()
                let lowerRange = NSRange(lowered.startIndex..<lowered.endIndex, in: lowered)
                let replaced = normalizeModelRegex.stringByReplacingMatches(
                    in: lowered, options: [], range: lowerRange, withTemplate: "-"
                )
                return replaced.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
            }
        }
        return ""
    }

    struct ParsedMetadata {
        var seconds: Int64
        var modelName: String
        var modelID: Int64
        var usages: [[Int: [WireValue]]]
    }

    static func parseMetadata(_ data: Data, isStep: Bool) throws -> ParsedMetadata {
        var fields = try decodeFields(data)
        if !isStep {
            fields = try nested(fields, 1)
        }
        let modelFields = isStep ? try nested(fields, 24) : fields
        let nameTags = isStep ? [12, 8] : [19, 21]
        let names = nameTags.map { text(modelFields, $0) }
        let modelName = normalizeModelName(names)
        let modelID = number(modelFields, isStep ? 1 : 3)

        let timeFields: [Int: [WireValue]]
        if isStep {
            timeFields = try nested(fields, 8)
        } else {
            timeFields = try nested(try nested(fields, 9), 4)
        }
        var seconds = number(timeFields, 1)
        if seconds == 0 && isStep {
            seconds = number(try nested(fields, 1), 1)
        }

        var usages: [[Int: [WireValue]]] = [try nested(fields, isStep ? 9 : 4)]
        let retryTag = isStep ? 28 : 17
        for value in fields[retryTag] ?? [] {
            if case .bytes(let retryData) = value {
                let retryFields = try decodeFields(retryData)
                usages.append(try nested(retryFields, 2))
            }
        }
        return ParsedMetadata(seconds: seconds, modelName: modelName, modelID: modelID, usages: usages)
    }

    private struct UnidentifiedReplica: Hashable {
        var modelID: Int64
        var counts: TokenCounts
    }

    /// Reads all usage records from an Antigravity schema-v1 SQLite database.
    public static func readDatabase(at path: String) throws -> [AntigravityDBRecord] {
        let session = ((path as NSString).lastPathComponent as NSString).deletingPathExtension.lowercased()

        return try SQLiteReader.withReadOnlyDatabase(at: path, busyTimeoutMs: 200) { db in
            // Verify PRAGMA user_version == 1
            var verStmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "PRAGMA user_version", -1, &verStmt, nil) == SQLITE_OK,
                  let verStmt else { throw SQLiteReader.ReadError.queryFailed(sqlite3_errcode(db)) }
            defer { sqlite3_finalize(verStmt) }
            guard sqlite3_step(verStmt) == SQLITE_ROW, sqlite3_column_int(verStmt, 0) == 1 else {
                throw SQLiteReader.ReadError.schemaUnsupported
            }

            guard sqlite3_exec(db, "BEGIN", nil, nil, nil) == SQLITE_OK else { throw SQLiteReader.ReadError.queryFailed(sqlite3_errcode(db)) }
            defer { sqlite3_exec(db, "ROLLBACK", nil, nil, nil) }

            var tables = Set<String>()
            var tblStmt: OpaquePointer?
            do {
                guard sqlite3_prepare_v2(db, "SELECT name FROM sqlite_master WHERE type='table'", -1, &tblStmt, nil) == SQLITE_OK,
                      let tblStmt else { throw SQLiteReader.ReadError.queryFailed(sqlite3_errcode(db)) }
                defer { sqlite3_finalize(tblStmt) }
                while try SQLiteReader.next(tblStmt) {
                    if let name = SQLiteReader.columnText(tblStmt, 0) {
                        tables.insert(name)
                    }
                }
            }

            var baseSeconds: Int64 = 0
            if tables.contains("trajectory_metadata_blob") {
                var baseStmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, "SELECT data FROM trajectory_metadata_blob LIMIT 1", -1, &baseStmt, nil) == SQLITE_OK,
                      let baseStmt else { throw SQLiteReader.ReadError.queryFailed(sqlite3_errcode(db)) }
                defer { sqlite3_finalize(baseStmt) }
                if try SQLiteReader.next(baseStmt), let blob = SQLiteReader.columnBlob(baseStmt, 0), !blob.isEmpty {
                    baseSeconds = try number(nested(decodeFields(blob), 2), 1)
                }
            }

            var records: [AntigravityDBRecord] = []
            let maxCount: Int64 = 10_000_000_000

            for (table, column) in [("gen_metadata", "data"), ("steps", "metadata")] {
                guard tables.contains(table) else { continue }
                let query = "SELECT idx, \(column) FROM \(table) WHERE \(column) IS NOT NULL"
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw SQLiteReader.ReadError.queryFailed(sqlite3_errcode(db)) }
                defer { sqlite3_finalize(stmt) }

                let isStep = (table == "steps")
                while try SQLiteReader.next(stmt) {
                    autoreleasepool {
                        let idx = sqlite3_column_int64(stmt, 0)
                        guard let blob = SQLiteReader.columnBlob(stmt, 1), !blob.isEmpty,
                              let meta = try? parseMetadata(blob, isStep: isStep) else { return }
                        var unidentified = Set<UnidentifiedReplica>()
                        for (attempt, usage) in meta.usages.enumerated() {
                            let inTokens = number(usage, 2)
                            let outDirect = number(usage, 3)
                            let output = number(usage, 9), reasoning = number(usage, 10)
                            guard (0...maxCount).contains(output), (0...maxCount).contains(reasoning),
                                  outDirect >= 0 else { continue }
                            let outTokens = max(outDirect, output + reasoning)
                            let cacheRead = number(usage, 5)
                            let cacheWrite = number(usage, 4)

                            guard inTokens >= 0, outTokens >= 0, cacheRead >= 0, cacheWrite >= 0,
                                  inTokens <= maxCount, outTokens <= maxCount,
                                  cacheRead <= maxCount, cacheWrite <= maxCount else { continue }
                            let counts = TokenCounts(
                                input: Int(inTokens),
                                output: Int(outTokens),
                                cacheRead: Int(cacheRead),
                                cacheWrite: Int(cacheWrite),
                                cacheWrite1h: 0
                            )
                            guard counts.total > 0 else { continue }

                            let usageModelNum = number(usage, 1)
                            let usageModel = usageModelNum != 0 ? usageModelNum : meta.modelID
                            var keys: [AntigravityRecordKey] = []
                            for tag in [11, 12, 7] {
                                let t = text(usage, tag)
                                if !t.isEmpty {
                                    keys.append(AntigravityRecordKey(fieldTag: tag, value: t))
                                }
                            }
                            if keys.isEmpty {
                                let replica = UnidentifiedReplica(modelID: usageModel, counts: counts)
                                guard unidentified.insert(replica).inserted else { continue }
                            }
                            keys.append(AntigravityRecordKey(
                                fieldTag: nil,
                                value: "\(session)\u{1}\(table)\u{1}\(idx)\u{1}\(attempt)"
                            ))
                            let modelName = (meta.modelID == 0 || meta.modelID == usageModel) ? meta.modelName : ""
                            records.append(AntigravityDBRecord(
                                keys: keys,
                                counts: counts,
                                seconds: meta.seconds,
                                baseSeconds: baseSeconds,
                                modelID: usageModel,
                                modelName: modelName,
                                table: table
                            ))
                        }
                    }
                }
            }
            return records
        }
    }
}
