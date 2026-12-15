import Foundation

/// Optional invoices/imported charges, intentionally separate from API-equivalent
/// token estimates.
public struct BillingCharge: Codable, Hashable {
    public var id: String
    public var date: String
    public var provider: String
    public var label: String
    public var usd: Double

    public init(id: String, date: String, provider: String, label: String, usd: Double) {
        self.id = id
        self.date = date
        self.provider = provider
        self.label = label
        self.usd = usd
    }
}

public struct BillingLedger {
    public var charges: [BillingCharge] = []
    public var issue: String?

    public init(charges: [BillingCharge] = [], issue: String? = nil) {
        self.charges = charges
        self.issue = issue
    }

    public static var url: URL {
        if let path = ProcessInfo.processInfo.environment["TOKENBAR_BILLING_FILE"] {
            return URL(fileURLWithPath: path)
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return base.appendingPathComponent("TokenBar/billing.json")
    }

    public static func load(from url: URL = Self.url) -> BillingLedger {
        guard FileManager.default.fileExists(atPath: url.path) else { return BillingLedger() }
        do {
            let charges = try JSONDecoder().decode([BillingCharge].self, from: Data(contentsOf: url))
            var ids = Set<String>()
            for c in charges {
                guard !c.id.isEmpty, ids.insert(c.id).inserted,
                      !c.provider.isEmpty, !c.label.isEmpty, c.usd.isFinite,
                      DayFormatter.parseDay(c.date) != nil else {
                    return BillingLedger(issue: "账单文件含重复编号或无效金额、日期，未计入")
                }
            }
            return BillingLedger(charges: charges)
        } catch {
            return BillingLedger(issue: "账单文件无法读取，未计入；请检查 billing.json 格式")
        }
    }

    public func charges(in range: TimeRange, asOf date: Date = Date()) -> [BillingCharge] {
        guard !charges.isEmpty else { return [] }
        let today = DayFormatter.dayString(from: date)
        let cutoff = range.days.flatMap { DayFormatter.recentDays($0, endingAt: date).first } ?? ""
        return charges.filter { $0.date >= cutoff && $0.date <= today }
    }

    public func usd(in range: TimeRange) -> Double { charges(in: range).reduce(0) { $0 + $1.usd } }

    public static func createIfMissing() throws {
        guard !FileManager.default.fileExists(atPath: url.path) else { return }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        do { try Data("[]\n".utf8).write(to: url, options: .withoutOverwriting) }
        catch CocoaError.fileWriteFileExists { return }
    }
}
