import Foundation
import CryptoKit

extension SHA256.Digest {
    var hexString: String {
        let digits = Array("0123456789abcdef".utf8)
        var result: [UInt8] = []
        result.reserveCapacity(64)
        for byte in self {
            result.append(digits[Int(byte >> 4)])
            result.append(digits[Int(byte & 15)])
        }
        return String(decoding: result, as: UTF8.self)
    }
}

public protocol Collector {
    var cli: CLIKind { get }
    func discoverPaths() -> [String]
    func collect(cache: ScanCache) -> [UsageBucket]
}

public extension Collector {
    var home: String { NSHomeDirectory() }
}

/// Convenience for reading a nested integer out of a decoded JSON object.
@inline(__always)
public func intValue(_ any: Any?) -> Int {
    if isJSONBool(any) { return 0 }
    switch any {
    case let i as Int: return i
    case let n as NSNumber:
        let d = n.doubleValue
        guard d.isFinite, d >= -0x1p63, d < 0x1p63 else { return 0 }
        return Int(d)
    case let d as Double:
        guard d.isFinite, d >= -0x1p63, d < 0x1p63 else { return 0 }
        return Int(d)
    default: return 0
    }
}

/// Shared event reduction preserving provider and cost provenance through grouping.
public func additionalBuckets(_ events: [UsageEventRecord], cli: CLIKind) -> [UsageBucket] {
    var unique: [String: UsageEventRecord] = [:]
    unique.reserveCapacity(events.count)
    for event in events {
        let identity = cli == .magpie ? String(event.rid.prefix { $0 != "\u{1}" }) : event.rid
        if var previous = unique[identity] {
            previous.tokens = previous.tokens.maxed(with: event.tokens)
            if let cost = event.reportedCostUSD {
                previous.reportedCostUSD = max(previous.reportedCostUSD ?? cost, cost)
                previous.costSource = event.costSource
            }
            unique[identity] = previous
        } else {
            unique[identity] = event
        }
    }
    return mergeBuckets(unique.values.map { event in
        UsageBucket(
            origin: .local,
            cli: cli,
            model: event.model,
            day: event.day,
            tokens: event.tokens,
            isSidechain: event.isSidechain,
            provider: event.provider,
            reportedCostUSD: event.reportedCostUSD,
            costSource: event.costSource,
            pricingTier: event.pricingTier,
            serviceTier: event.serviceTier,
            speed: event.speed,
            inferenceGeo: event.inferenceGeo,
            hour: event.hour
        )
    })
}

/// Thread-safe memo for collector aggregation results keyed on `(cache, generation, paths, extra)`.
/// Allows idle periodic scans to skip re-deduping tens of thousands of cached events when zero
/// underlying files changed on disk.
final class CollectorMemo<Key: Equatable, Value> {
    private let lock = NSLock()
    private var lastKey: Key?
    private var lastValue: Value?

    func get(for key: Key) -> Value? {
        lock.lock(); defer { lock.unlock() }
        guard lastKey == key else { return nil }
        return lastValue
    }

    func set(_ value: Value, for key: Key) {
        lock.lock(); defer { lock.unlock() }
        lastKey = key
        lastValue = value
    }

    func clear() {
        lock.lock(); defer { lock.unlock() }
        lastKey = nil
        lastValue = nil
    }
}

struct CollectorMemoKey: Equatable {
    var cacheID: UUID
    var generation: UInt64
    var paths: [String]
    var extra: String
}
