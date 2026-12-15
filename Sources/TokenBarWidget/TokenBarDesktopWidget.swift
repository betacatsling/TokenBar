import SwiftUI
import WidgetKit
#if canImport(TokenBarCore)
import TokenBarCore
#endif
#if canImport(TokenBarSharedUI)
import TokenBarSharedUI
#endif

@main
struct TokenBarDesktopWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: WidgetUsageSnapshot.kind, provider: UsageProvider()) { entry in
            DesktopUsageView(entry: entry)
                .containerBackground(for: .widget) {
                    Color(nsColor: .windowBackgroundColor)
                }
                .widgetURL(WidgetUsageSnapshot.detailURL)
        }
        .configurationDisplayName("TokenBar")
        .description("查看近 24 小时 AI Token 总量和最近 7 天的用量。")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

private struct UsageEntry: TimelineEntry {
    let date: Date
    let snapshot: WidgetUsageSnapshot?

    var days: [DayStack] {
        DayFormatter.recentDays(WidgetUsageSnapshot.dayCount, endingAt: date).map { day in
            snapshot?.days.first(where: { $0.day == day }) ?? DayStack(day: day, parts: [:])
        }
    }

    var today: DayStack? {
        let day = DayFormatter.dayString(from: date)
        return snapshot?.days.first(where: { $0.day == day })
    }

    var recent24HoursTotal: Int? {
        if let hours = snapshot?.hours {
            let window = Set(DayFormatter.recentHours(WidgetUsageSnapshot.hourCount, endingAt: date))
            return hours.filter { window.contains($0.day) }.reduce(0) { $0 + $1.total }
        }
        return today?.total
    }
}

private struct UsageProvider: TimelineProvider {
    func placeholder(in context: Context) -> UsageEntry {
        let date = Date()
        let recent = DayFormatter.recentDays(WidgetUsageSnapshot.dayCount, endingAt: date)
        let days = zip(recent, [28, 59, 35, 72, 48, 57, 82]).map { day, usage in
            DayStack(day: day, parts: [.codex: usage * 10_000, .claudeCode: usage * 3_000])
        }
        let recentHours = DayFormatter.recentHours(WidgetUsageSnapshot.hourCount, endingAt: date)
        let hours = recentHours.enumerated().map { idx, hour in
            let usage = idx % 3 == 0 ? 4 : 2
            return DayStack(day: hour, parts: [.codex: usage * 10_000, .claudeCode: usage * 3_000])
        }
        return UsageEntry(date: date, snapshot: WidgetUsageSnapshot(scannedAt: date, days: days, hours: hours))
    }

    func getSnapshot(in context: Context, completion: @escaping (UsageEntry) -> Void) {
        let snapshot = WidgetUsageSnapshot.load()
        if context.isPreview, snapshot == nil {
            completion(placeholder(in: context))
        } else {
            completion(UsageEntry(date: Date(), snapshot: snapshot))
        }
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<UsageEntry>) -> Void) {
        let now = Date()
        let snapshot = WidgetUsageSnapshot.load()
        var entries = [UsageEntry(date: now, snapshot: snapshot)]
        var reload = now.addingTimeInterval(WidgetUsageSnapshot.reloadInterval)
        if let nextHour = Calendar.current.dateInterval(of: .hour, for: now)?.end, nextHour <= reload {
            entries.append(UsageEntry(date: nextHour, snapshot: snapshot))
            reload = nextHour
        }
        completion(Timeline(entries: entries, policy: .after(reload)))
    }
}

private struct DesktopUsageView: View {
    let entry: UsageEntry
    @Environment(\.widgetFamily) private var family

    var body: some View {
        let days = entry.days
        let weekTotal = days.reduce(0) { $0 + $1.total }
        Group {
            if family == .systemMedium {
                medium(days: days, weekTotal: weekTotal)
            } else {
                small(days: days)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(entry.recent24HoursTotal.map {
            "近 24 小时 \(Fmt.grouped($0)) Token，近 7 天合计 \(Fmt.grouped(weekTotal)) Token"
        } ?? "等待 TokenBar 同步近 24 小时用量")
    }

    private var heading: some View {
        Label("近 24 小时", systemImage: "chart.bar.fill")
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.secondary)
    }

    private func recentTotal(size: CGFloat) -> some View {
        Text(entry.recent24HoursTotal.map { Fmt.compact($0) } ?? "—")
            .font(.system(size: size, weight: .semibold, design: .rounded))
            .monospacedDigit()
            .lineLimit(1)
            .minimumScaleFactor(0.65)
            .widgetAccentable()
    }

    private func plot(days: [DayStack]) -> some View {
        UsageTrendPlot(days: days, inRange: { $0 == days.last?.day })
    }

    private func small(days: [DayStack]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            heading
            recentTotal(size: 34).padding(.top, 3)

            Spacer(minLength: 6)
            plot(days: days).frame(height: 46)

            HStack(spacing: 4) {
                Text(entry.snapshot == nil ? "等待 TokenBar 同步" : "近 7 天")
                Spacer(minLength: 0)
                if entry.snapshot != nil {
                    Text("今天")
                }
            }
            .font(.system(size: 9, weight: .medium))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .padding(.top, 5)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func medium(days: [DayStack], weekTotal: Int) -> some View {
        HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 5) {
                heading
                recentTotal(size: 43)
                HStack(spacing: 5) {
                    if entry.snapshot != nil {
                        Text("7 日合计")
                        Text(Fmt.compact(weekTotal))
                            .fontWeight(.semibold)
                            .monospacedDigit()
                    } else {
                        Text("等待 TokenBar 同步")
                    }
                }
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
            .frame(width: 117, alignment: .leading)

            Rectangle()
                .fill(Theme.track)
                .frame(width: 1, height: 91)

            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 6) {
                    Text("近 7 天用量").font(.system(size: 12, weight: .semibold))
                    Spacer(minLength: 0)
                    if let peak = days.map(\.total).max(), peak > 0 {
                        Text("峰值 \(Fmt.compact(peak))")
                            .font(.system(size: 10))
                            .monospacedDigit()
                    }
                }
                .lineLimit(1)
                .foregroundStyle(.secondary)
                plot(days: days).frame(height: 64)
                HStack {
                    Text(days.first.map { Fmt.shortDay($0.day) } ?? "")
                    Spacer()
                    Text("今天")
                }
                .font(.system(size: 10, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(.secondary)
            }
        }
    }
}
