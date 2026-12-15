import Foundation

/// Thread-safe local calendar day / hour formatting that tracks live system
/// time zone changes rather than freezing `.current` at launch.
public enum DayFormatter {
    private static let gregorianKey = "local.tokenbar.gregorianCalendar"

    /// Thread-local Gregorian calendar synchronized with the active system time zone.
    private static func currentCalendar() -> Calendar {
        let tz = TimeZone.autoupdatingCurrent
        let dict = Thread.current.threadDictionary
        if var cal = dict[gregorianKey] as? Calendar {
            if cal.timeZone != tz {
                cal.timeZone = tz
                dict[gregorianKey] = cal
            }
            return cal
        }
        var cal = Calendar(identifier: .gregorian)
        cal.locale = Locale(identifier: "en_US_POSIX")
        cal.timeZone = tz
        dict[gregorianKey] = cal
        return cal
    }

    /// Formats `date` as `yyyy-MM-dd` in the current local timezone.
    public static func dayString(from date: Date) -> String {
        let comps = currentCalendar().dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", comps.year ?? 1970, comps.month ?? 1, comps.day ?? 1)
    }

    /// Parses a strict `yyyy-MM-dd` string in the current local timezone.
    public static func parseDay(_ day: String) -> Date? {
        let parts = day.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3, parts.allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }),
              parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
              let year = Int(parts[0]),
              let month = Int(parts[1]),
              let dayNum = Int(parts[2]),
              (1...12).contains(month),
              (1...31).contains(dayNum) else { return nil }
        let cal = currentCalendar()
        var comps = DateComponents()
        comps.calendar = cal
        comps.timeZone = cal.timeZone
        comps.year = year
        comps.month = month
        comps.day = dayNum
        comps.hour = 12
        guard let date = cal.date(from: comps) else { return nil }
        let roundTrip = cal.dateComponents([.year, .month, .day], from: date)
        guard roundTrip.year == year, roundTrip.month == month, roundTrip.day == dayNum else {
            return nil
        }
        return date
    }

    /// Returns `(month, day, weekday)` for a valid `yyyy-MM-dd` day string.
    public static func calendarComponents(forDay day: String) -> (month: Int, day: Int, weekday: Int)? {
        guard let c = fullCalendarComponents(forDay: day) else { return nil }
        return (c.month, c.day, c.weekday)
    }

    /// Returns `(year, month, day, weekday)` for a valid `yyyy-MM-dd` day string.
    public static func fullCalendarComponents(forDay day: String) -> (year: Int, month: Int, day: Int, weekday: Int)? {
        guard let date = parseDay(day) else { return nil }
        let c = currentCalendar().dateComponents([.year, .month, .day, .weekday], from: date)
        guard let y = c.year, let m = c.month, let d = c.day, let w = c.weekday else { return nil }
        return (y, m, d, w)
    }

    /// Adds `offset` local calendar days to a valid `yyyy-MM-dd` day string.
    public static func addingDays(_ offset: Int, toDay day: String) -> String? {
        guard let date = parseDay(day) else { return nil }
        return currentCalendar().date(byAdding: .day, value: offset, to: date).map { dayString(from: $0) }
    }

    /// All local calendar days from `startDay` through `endDay` inclusive, oldest first.
    public static func days(from startDay: String, to endDay: String) -> [String] {
        guard startDay <= endDay,
              let startDate = parseDay(startDay),
              let endDate = parseDay(endDay) else { return [] }
        let cal = currentCalendar()
        let diff = cal.dateComponents([.day], from: cal.startOfDay(for: startDate),
                                      to: cal.startOfDay(for: endDate)).day ?? 0
        guard diff >= 0 else { return [] }
        return (0...diff).compactMap { offset in
            cal.date(byAdding: .day, value: offset, to: startDate).map { dayString(from: $0) }
        }
    }

    /// The Monday (`yyyy-MM-dd`) of the ISO week containing `day`.
    public static func weekStart(forDay day: String) -> String? {
        guard let date = parseDay(day) else { return nil }
        let cal = currentCalendar()
        let weekday = cal.component(.weekday, from: date) // 1 = Sun, 2 = Mon, ..., 7 = Sat
        let daysFromMonday = (weekday + 5) % 7
        guard let monday = cal.date(byAdding: .day, value: -daysFromMonday, to: date) else { return nil }
        return dayString(from: monday)
    }

    /// All Monday week starts (`yyyy-MM-dd`) spanning `startDay` through `endDay` inclusive, oldest first.
    public static func weekStarts(from startDay: String, to endDay: String) -> [String] {
        guard startDay <= endDay,
              let firstMonday = weekStart(forDay: startDay),
              let lastMonday = weekStart(forDay: endDay),
              let startDate = parseDay(firstMonday),
              let endDate = parseDay(lastMonday) else { return [] }
        let cal = currentCalendar()
        let diffDays = cal.dateComponents([.day], from: cal.startOfDay(for: startDate),
                                          to: cal.startOfDay(for: endDate)).day ?? 0
        guard diffDays >= 0 else { return [] }
        let weekCount = diffDays / 7
        return (0...weekCount).compactMap { offset in
            cal.date(byAdding: .day, value: offset * 7, to: startDate).map { dayString(from: $0) }
        }
    }

    /// Formats `date` as `yyyy-MM` in the current local timezone.
    public static func monthKey(from date: Date) -> String {
        let c = currentCalendar().dateComponents([.year, .month], from: date)
        return String(format: "%04d-%02d", c.year ?? 1970, c.month ?? 1)
    }

    /// Returns `yyyy-MM` for a valid `yyyy-MM-dd` day string.
    public static func monthKey(forDay day: String) -> String? {
        guard let c = fullCalendarComponents(forDay: day) else { return nil }
        return String(format: "%04d-%02d", c.year, c.month)
    }

    /// Parses a strict `yyyy-MM` string.
    public static func parseMonth(_ month: String) -> (year: Int, month: Int)? {
        let parts = month.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2, parts.allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }),
              parts[0].count == 4, parts[1].count == 2,
              let year = Int(parts[0]),
              let monthNum = Int(parts[1]),
              (1...12).contains(monthNum) else { return nil }
        return (year, monthNum)
    }

    /// All calendar months (`yyyy-MM`) spanning `startDay` through `endDay` inclusive, oldest first.
    public static func months(from startDay: String, to endDay: String) -> [String] {
        guard startDay <= endDay,
              let start = fullCalendarComponents(forDay: startDay),
              let end = fullCalendarComponents(forDay: endDay) else { return [] }
        let startIndex = start.year * 12 + (start.month - 1)
        let endIndex = end.year * 12 + (end.month - 1)
        guard startIndex <= endIndex else { return [] }
        return (startIndex...endIndex).map { idx in
            String(format: "%04d-%02d", idx / 12, (idx % 12) + 1)
        }
    }

    /// Parses the ISO-8601 stamps the CLIs write (with or without fractional seconds).
    public static func day(fromISO iso: String) -> String? {
        guard let date = ISO8601Parser.date(from: iso) else { return nil }
        return dayString(from: date)
    }

    public static func day(fromUnixSeconds seconds: Double) -> String {
        dayString(from: Date(timeIntervalSince1970: seconds))
    }

    public static func dayAndHour(from date: Date) -> (day: String, hour: Int) {
        let comps = currentCalendar().dateComponents([.year, .month, .day, .hour], from: date)
        let day = String(format: "%04d-%02d-%02d", comps.year ?? 1970, comps.month ?? 1, comps.day ?? 1)
        return (day, comps.hour ?? 0)
    }

    public static func dayAndHour(fromISO iso: String) -> (day: String, hour: Int)? {
        guard let date = ISO8601Parser.date(from: iso) else { return nil }
        return dayAndHour(from: date)
    }

    public static func dayAndHour(fromUnixSeconds seconds: Double) -> (day: String, hour: Int) {
        dayAndHour(from: Date(timeIntervalSince1970: seconds))
    }

    /// Strict unix timestamp parser for native session DBs: invalid/non-positive
    /// timestamps return `nil` instead of silently turning into today's usage.
    public static func validDayAndHour(fromUnixSeconds seconds: Double) -> (day: String, hour: Int)? {
        guard seconds.isFinite, seconds > 0, seconds < 253_402_300_800 else { return nil }
        return dayAndHour(from: Date(timeIntervalSince1970: seconds))
    }

    public static func today() -> String { dayString(from: Date()) }

    public static func nowDayAndHour() -> (day: String, hour: Int) {
        dayAndHour(from: Date())
    }

    private static let hourSuffixes = (0..<24).map { String(format: " %02d", $0) }

    public static func hourKey(day: String, hour: Int) -> String {
        day + (hourSuffixes.indices.contains(hour) ? hourSuffixes[hour] : String(format: " %02d", hour))
    }

    /// The last `count` local calendar days ending on the given date, oldest first.
    public static func recentDays(_ count: Int, endingAt date: Date = Date()) -> [String] {
        guard count > 0 else { return [] }
        let cal = currentCalendar()
        let start = cal.startOfDay(for: date)
        return (0..<count).reversed().compactMap { offset in
            cal.date(byAdding: .day, value: -offset, to: start).map { dayString(from: $0) }
        }
    }

    /// The last `count` local clock hours ending on the hour containing `date`, oldest first.
    /// Formatted as `yyyy-MM-dd HH`.
    public static func recentHours(_ count: Int, endingAt date: Date = Date()) -> [String] {
        guard count > 0 else { return [] }
        let cal = currentCalendar()
        let currentHourStart = cal.dateInterval(of: .hour, for: date)?.start ?? date
        // Logs have wall-hour precision. Both occurrences of a fall-back hour
        // share one key, so only emit that combined bucket once.
        var seen = Set<String>()
        return (0..<count).reversed().compactMap { offset in
            cal.date(byAdding: .hour, value: -offset, to: currentHourStart).map {
                let dh = dayAndHour(from: $0)
                return hourKey(day: dh.day, hour: dh.hour)
            }
        }.filter { seen.insert($0).inserted }
    }
}

/// Thread-safe ISO-8601 parser backed by thread-local formatters.
public enum ISO8601Parser {
    private static let withFractionKey = "local.tokenbar.iso8601.fraction"
    private static let plainKey = "local.tokenbar.iso8601.plain"

    private static func formatters() -> (ISO8601DateFormatter, ISO8601DateFormatter) {
        let dict = Thread.current.threadDictionary
        if let f1 = dict[withFractionKey] as? ISO8601DateFormatter,
           let f2 = dict[plainKey] as? ISO8601DateFormatter {
            return (f1, f2)
        }
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        dict[withFractionKey] = withFraction
        dict[plainKey] = plain
        return (withFraction, plain)
    }

    public static func date(from string: String) -> Date? {
        guard !string.isEmpty else { return nil }
        let (withFraction, plain) = formatters()
        return withFraction.date(from: string) ?? plain.date(from: string)
    }

    public static func string(from date: Date) -> String {
        let (_, plain) = formatters()
        return plain.string(from: date)
    }
}
