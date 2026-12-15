import Foundation
import Darwin

/// The widget receives seven days of daily totals and 24 hours of hourly totals from the main app.
public struct WidgetUsageSnapshot: Codable {
    public static let kind = "local.tokenbar.dailyUsage"
    public static let detailURL = URL(string: "tokenbar://usage")!
    public static let dayCount = 7
    public static let hourCount = 24
    public static let reloadInterval: TimeInterval = 15 * 60

    public let scannedAt: Date
    public let days: [DayStack]
    public var hours: [DayStack]? = nil

    public init(scannedAt: Date, days: [DayStack], hours: [DayStack]? = nil) {
        self.scannedAt = scannedAt
        self.days = days
        self.hours = hours
    }

    private static let fileURL: URL? = {
        // NSHomeDirectory() points inside the sandbox in the extension.
        guard let home = getpwuid(getuid())?.pointee.pw_dir else { return nil }
        return URL(fileURLWithPath: String(cString: home), isDirectory: true)
            .appendingPathComponent("Library/Application Support/TokenBar/widget-usage.json")
    }()

    public static func load() -> Self? {
        guard let fileURL, let data = try? Data(contentsOf: fileURL) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }

    public func save() throws {
        guard let fileURL = Self.fileURL else { throw CocoaError(.fileNoSuchFile) }
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: fileURL, options: .atomic)
    }
}
