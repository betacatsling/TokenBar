import SwiftUI
import TokenBarCore
import TokenBarSharedUI

/// The trend bar chart: one column per hour (rolling 24-hour view), per day (7-day, 30-day, or
/// short all-time views), or per week/month (long all-time views), stacked by CLI.
public struct TrendChart: View {
    public let days: [DayStack]
    public let inRange: (String) -> Bool
    public var granularity: TrendGranularity = .daily
    public var range: TimeRange? = nil
    public var spanDays: Int? = nil
    public var referenceDate: Date = Date()
    public var height: CGFloat = 62

    @LegacyState private var hovered: Int?

    public init(series: TrendSeries, height: CGFloat = 62) {
        self.days = series.slots
        self.inRange = { _ in true }
        self.granularity = series.granularity
        self.range = series.range
        self.spanDays = series.spanDays
        self.referenceDate = series.referenceDate
        self.height = height
    }

    public init(days: [DayStack], inRange: @escaping (String) -> Bool,
                granularity: TrendGranularity = .daily, height: CGFloat = 62) {
        self.days = days
        self.inRange = inRange
        self.granularity = granularity
        self.range = nil
        self.spanDays = nil
        self.referenceDate = Date()
        self.height = height
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            header
            plot
            axis
            if presentCLIs.count >= 2 { legend }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 10)
        .glassCard(cornerRadius: 12)
        .onChange(of: resetKey) { _, _ in hovered = nil }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilitySummary)
    }

    private var resetKey: String {
        "\(range?.rawValue ?? "")|\(granularity)|\(days.count)|\(days.first?.day ?? "")|\(days.last?.day ?? "")"
    }

    private var hoveredDay: DayStack? { hovered.flatMap { days.indices.contains($0) ? days[$0] : nil } }
    private var windowTotal: Int { days.reduce(0) { $0 + $1.total } }
    private var average: Int { days.isEmpty ? 0 : windowTotal / days.count }
    private var effectiveSpanDays: Int { spanDays ?? days.count }

    private var spansMultipleYears: Bool {
        guard let first = days.first?.day, let last = days.last?.day else { return false }
        return first.prefix(4) != last.prefix(4)
    }

    private var accessibilitySummary: String {
        switch granularity {
        case .hourly:
            return "近 \(days.count) 小时用量，合计 \(Fmt.compact(windowTotal)) token"
        case .daily:
            if range == .all {
                return effectiveSpanDays > 0
                    ? "全部 \(effectiveSpanDays) 天用量，合计 \(Fmt.compact(windowTotal)) token，日均 \(Fmt.compact(average)) token"
                    : "全部用量，暂无数据"
            }
            return "近 \(days.count) 天用量，日均 \(Fmt.compact(average)) token"
        case .weekly:
            return "全部 \(effectiveSpanDays) 天用量（按周），合计 \(Fmt.compact(windowTotal)) token，周均 \(Fmt.compact(average)) token"
        case .monthly:
            return "全部 \(days.count) 个月用量（按月），合计 \(Fmt.compact(windowTotal)) token，月均 \(Fmt.compact(average)) token"
        }
    }

    private var presentCLIs: [CLIKind] {
        CLIKind.ordered.filter { cli in days.contains { ($0.parts[cli] ?? 0) > 0 } }
    }

    private var averagePrefix: String {
        switch granularity {
        case .hourly:  return "时均 "
        case .daily:   return "日均 "
        case .weekly:  return "周均 "
        case .monthly: return "月均 "
        }
    }

    private var headerTitle: String {
        if let slot = hoveredDay {
            switch granularity {
            case .hourly:  return Fmt.hourTitle(slot.day, asOf: referenceDate)
            case .daily:   return Fmt.dayTitle(slot.day, asOf: referenceDate)
            case .weekly:  return Fmt.weekTitle(slot.day, asOf: referenceDate)
            case .monthly: return Fmt.monthTitle(slot.day, asOf: referenceDate)
            }
        }
        switch granularity {
        case .hourly:
            return "近 \(days.count) 小时"
        case .daily:
            if range == .all {
                return effectiveSpanDays > 0 ? "全部 · 共 \(effectiveSpanDays) 天" : "全部"
            }
            return "近 \(days.count) 天"
        case .weekly:
            return "全部 · 按周（共 \(effectiveSpanDays) 天）"
        case .monthly:
            return "全部 · 按月（共 \(days.count) 个月）"
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(headerTitle)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
            Spacer()
            if let day = hoveredDay {
                Text("\(Fmt.compact(day.total)) tokens")
                    .font(.system(size: 11, weight: .medium))
                    .monospacedDigit()
            } else if average > 0 {
                Text(averagePrefix + Fmt.compact(average))
                    .font(.system(size: 10))
                    .monospacedDigit()
                    .foregroundStyle(.tertiary)
            }
        }
    }

    private var plot: some View {
        GeometryReader { geo in
            UsageTrendPlot(days: days, inRange: inRange, hovered: hovered)
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let point):
                        let slot = geo.size.width / CGFloat(max(days.count, 1))
                        let index = Int(point.x / slot)
                        hovered = days.indices.contains(index) ? index : nil
                    case .ended:
                        hovered = nil
                    }
                }
        }
        .frame(height: height)
    }

    private func axisLabel(for key: String, isLast: Bool) -> String {
        let multiYear = spansMultipleYears
        switch granularity {
        case .hourly:
            return isLast ? "现在" : Fmt.shortHour(key)
        case .daily:
            if isLast && key == DayFormatter.dayString(from: referenceDate) {
                return "今天"
            }
            return Fmt.shortDay(key, includeYear: multiYear)
        case .weekly:
            if isLast && key == DayFormatter.weekStart(forDay: DayFormatter.dayString(from: referenceDate)) {
                return "本周"
            }
            return Fmt.shortDay(key, includeYear: multiYear)
        case .monthly:
            if isLast && key == DayFormatter.monthKey(from: referenceDate) {
                return "本月"
            }
            return Fmt.shortMonth(key, includeYear: multiYear)
        }
    }

    private var axis: some View {
        HStack {
            if days.count == 1, let only = days.first {
                Spacer()
                Text(axisLabel(for: only.day, isLast: true))
                Spacer()
            } else {
                Text(days.first.map { axisLabel(for: $0.day, isLast: false) } ?? "")
                Spacer()
                if days.count > 2 {
                    Text(axisLabel(for: days[days.count / 2].day, isLast: false))
                    Spacer()
                }
                Text(days.last.map { axisLabel(for: $0.day, isLast: true) } ?? "")
            }
        }
        .font(.system(size: 9))
        .monospacedDigit()
        .foregroundStyle(.tertiary)
    }

    private var legend: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: hoveredDay == nil ? 65 : 100), alignment: .leading)],
                  alignment: .leading, spacing: 4) {
            ForEach(presentCLIs, id: \.self) { cli in
                HStack(spacing: 4) {
                    SeriesDot(cli: cli, size: 6)
                    Text(cli.shortName).foregroundStyle(.secondary)
                    if let day = hoveredDay {
                        let value = day.parts[cli] ?? 0
                        Text(value > 0 ? Fmt.compact(value) : "–").monospacedDigit()
                    }
                }.font(.system(size: 10))
            }
        }
    }
}
