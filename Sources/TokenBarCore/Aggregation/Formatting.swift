import Foundation

/// Thread-safe display formatting helpers.
public enum Fmt {
    private static let groupedKey = "local.tokenbar.numberFormatter.grouped"
    private static let weekdays = ["周日", "周一", "周二", "周三", "周四", "周五", "周六"]

    private static func groupedFormatter() -> NumberFormatter {
        let dict = Thread.current.threadDictionary
        if let f = dict[groupedKey] as? NumberFormatter { return f }
        let f = NumberFormatter()
        f.numberStyle = .decimal
        dict[groupedKey] = f
        return f
    }

    /// `1234567` -> `"1.2M"`. Used where space is tight (menu bar, cards).
    public static func compact(_ n: Int) -> String {
        let d = Double(n)
        switch abs(d) {
        case 1_000_000_000...: return String(format: "%.2fB", d / 1_000_000_000)
        case 1_000_000...:     return String(format: "%.1fM", d / 1_000_000)
        case 1_000...:         return String(format: "%.1fK", d / 1_000)
        default:               return "\(n)"
        }
    }

    /// `1234567` -> `"1,234,567"`. Used in detail rows.
    public static func grouped(_ n: Int) -> String {
        groupedFormatter().string(from: NSNumber(value: n)) ?? "\(n)"
    }

    /// Cost, always shown with a leading `≈` by callers since these are estimates.
    public static func usd(_ d: Double) -> String {
        guard d.isFinite else { return "$0" }
        if d < 0 { return "−" + usd(-d) }
        if d == 0 { return "$0" }
        if d < 0.01 { return String(format: "$%.3f", d) }
        if d < 100 { return String(format: "$%.2f", d) }
        if d < 1_000 { return String(format: "$%.0f", d) }
        return String(format: "$%.1fK", d / 1_000)
    }

    /// Full amount for the header and tooltips. Rows still use compact USD.
    public static func detailedUSD(_ amount: Double) -> String {
        guard amount.isFinite else { return "$0" }
        if abs(amount) < 0.01 { return usd(amount) }
        return amount.formatted(.currency(code: "USD").locale(Locale(identifier: "en_US")))
    }

    /// `"3 分钟前"`
    public static func relative(_ date: Date) -> String {
        let seconds = Date().timeIntervalSince(date)
        switch seconds {
        case ..<5: return "刚刚"
        case ..<60: return "\(Int(seconds)) 秒前"
        case ..<3600: return "\(Int(seconds / 60)) 分钟前"
        case ..<86400: return "\(Int(seconds / 3600)) 小时前"
        default: return "\(Int(seconds / 86400)) 天前"
        }
    }

    /// Duration for the diagnostic footer.
    public static func duration(_ seconds: TimeInterval) -> String {
        seconds < 1 ? String(format: "%.0f ms", seconds * 1000)
                    : String(format: "%.2f s", seconds)
    }

    /// Share of a total, `0.604` -> `"60%"`.
    public static func percent(_ fraction: Double) -> String {
        guard fraction.isFinite else { return "0%" }
        let p = fraction * 100
        if !p.isFinite || p <= 0 { return "0%" }
        if p < 1 { return "<1%" }
        if p >= 0x1p63 { return "\(Int.max)%" }
        return "\(Int(p.rounded()))%"
    }

    /// `"2026-09-26"` -> `"9/26"` (or `"2026/9/26"` when `includeYear` is true), for chart axis labels.
    public static func shortDay(_ day: String, includeYear: Bool = false) -> String {
        guard let c = DayFormatter.fullCalendarComponents(forDay: day) else { return day }
        return includeYear ? "\(c.year)/\(c.month)/\(c.day)" : "\(c.month)/\(c.day)"
    }

    /// `"2026-09-26"` -> `"9月26日 周六"` (or `"2025年9月26日 周六"` across years), or `"今天"` / `"昨天"`.
    public static func dayTitle(_ day: String, asOf date: Date = Date()) -> String {
        let recent = DayFormatter.recentDays(2, endingAt: date)
        if day == recent.last { return "今天" }
        if day == recent.first { return "昨天" }
        guard let c = DayFormatter.fullCalendarComponents(forDay: day) else { return day }
        let refYear = DayFormatter.fullCalendarComponents(forDay: DayFormatter.dayString(from: date))?.year
        let prefix = (refYear != nil && c.year != refYear) ? "\(c.year)年" : ""
        return "\(prefix)\(c.month)月\(c.day)日 \(weekdays[(c.weekday - 1) % 7])"
    }

    /// `"2026-11-30"` -> `"11/30–12/6"`, `"本周（12/7–12/9）"`, or `"2025/12/29–2026/1/4"`.
    public static func weekTitle(_ weekStart: String, asOf date: Date = Date()) -> String {
        guard let start = DayFormatter.fullCalendarComponents(forDay: weekStart),
              let sundayDay = DayFormatter.addingDays(6, toDay: weekStart) else { return weekStart }
        let today = DayFormatter.dayString(from: date)
        if weekStart == DayFormatter.weekStart(forDay: today) {
            if weekStart == today {
                return "本周（\(start.month)/\(start.day)）"
            }
            if let t = DayFormatter.fullCalendarComponents(forDay: today) {
                return "本周（\(start.month)/\(start.day)–\(t.month)/\(t.day)）"
            }
            return "本周"
        }
        guard let end = DayFormatter.fullCalendarComponents(forDay: sundayDay) else {
            return shortDay(weekStart)
        }
        let refYear = DayFormatter.fullCalendarComponents(forDay: today)?.year
        if start.year != end.year {
            return "\(start.year)/\(start.month)/\(start.day)–\(end.year)/\(end.month)/\(end.day)"
        }
        if let refYear, start.year != refYear {
            return "\(start.year)/\(start.month)/\(start.day)–\(end.month)/\(end.day)"
        }
        return "\(start.month)/\(start.day)–\(end.month)/\(end.day)"
    }

    /// `"2026-06"` -> `"2026/6"` (or `"6月"` when `includeYear` is false), for monthly axis labels.
    public static func shortMonth(_ month: String, includeYear: Bool = true) -> String {
        guard let m = DayFormatter.parseMonth(month) else { return month }
        return includeYear ? "\(m.year)/\(m.month)" : "\(m.month)月"
    }

    /// `"2026-11"` -> `"2026年11月"`, or `"本月"` for the month containing `date`.
    public static func monthTitle(_ month: String, asOf date: Date = Date()) -> String {
        guard let m = DayFormatter.parseMonth(month) else { return month }
        if month == DayFormatter.monthKey(from: date) { return "本月" }
        return "\(m.year)年\(m.month)月"
    }

    /// `"2026-11-23 09"` -> `"09:00"`, for hourly chart axis labels.
    public static func shortHour(_ key: String) -> String {
        let parts = key.split(separator: " ")
        guard parts.count == 2, let hour = Int(parts[1]) else { return key }
        return String(format: "%02d:00", hour)
    }

    /// `"2026-11-23 09"` -> `"今天 09:00–10:00"`, `"昨天 23:00–24:00"`, or `"11/21 09:00–10:00"`.
    public static func hourTitle(_ key: String, asOf date: Date = Date()) -> String {
        let parts = key.split(separator: " ")
        guard parts.count == 2, let hour = Int(parts[1]) else { return key }
        let day = String(parts[0])
        let span = String(format: "%02d:00–%02d:00", hour, hour + 1)
        let recent = DayFormatter.recentDays(2, endingAt: date)
        if day == recent.last { return "今天 \(span)" }
        if day == recent.first { return "昨天 \(span)" }
        return "\(shortDay(day)) \(span)"
    }
}
