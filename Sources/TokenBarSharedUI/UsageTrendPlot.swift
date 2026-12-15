import SwiftUI
#if canImport(TokenBarCore)
import TokenBarCore
#endif

/// The stacked columns shared by the menu bar chart and the desktop widget.
public struct UsageTrendPlot: View {
    public let days: [DayStack]
    public let inRange: (String) -> Bool
    public var hovered: Int?
    @Environment(\.colorScheme) private var scheme

    private static let columnGap: CGFloat = 4
    private static let maxBarWidth: CGFloat = 24
    private static let segmentGap: CGFloat = 1.25
    private static let corner: CGFloat = 2.5

    public init(days: [DayStack], inRange: @escaping (String) -> Bool, hovered: Int? = nil) {
        self.days = days
        self.inRange = inRange
        self.hovered = hovered
    }

    private var peak: Int { max(days.map(\.total).max() ?? 0, 1) }

    public var body: some View {
        Canvas { context, size in
            draw(in: &context, size: size)
        }
    }

    private func draw(in context: inout GraphicsContext, size: CGSize) {
        guard !days.isEmpty else { return }
        let slot = size.width / CGFloat(days.count)
        let columnGap: CGFloat
        if days.count > 36 {
            columnGap = min(1.5, slot * 0.25)
        } else if days.count > 16 {
            columnGap = min(2.5, slot * 0.28)
        } else {
            columnGap = Self.columnGap
        }
        let barWidth = min(Self.maxBarWidth, max(1, slot - columnGap))

        let covered = days.indices.filter { inRange(days[$0].day) }
        if let first = covered.first, let last = covered.last, covered.count < days.count {
            let band = CGRect(x: CGFloat(first) * slot, y: 0,
                              width: CGFloat(last - first + 1) * slot, height: size.height)
            context.fill(Path(roundedRect: band, cornerRadius: 6),
                         with: .color(.primary.opacity(scheme == .dark ? 0.07 : 0.05)))
        }
        if let h = hovered {
            let highlightWidth = min(slot, barWidth + 10)
            let highlightX = CGFloat(h) * slot + (slot - highlightWidth) / 2
            let column = CGRect(x: highlightX, y: 0, width: highlightWidth, height: size.height)
            context.fill(Path(roundedRect: column, cornerRadius: 6),
                         with: .color(.primary.opacity(scheme == .dark ? 0.12 : 0.08)))
        }

        let plotHeight = size.height - 3
        for (i, day) in days.enumerated() {
            let x = CGFloat(i) * slot + (slot - barWidth) / 2
            let opacity = hovered == nil || hovered == i ? 1.0 : 0.42

            guard day.total > 0 else {
                let stub = CGRect(x: x, y: size.height - 2.5, width: barWidth, height: 2.5)
                context.fill(Path(roundedRect: stub, cornerRadius: 1.25), with: .color(Theme.track))
                continue
            }

            let columnHeight = max(2.5, plotHeight * CGFloat(day.total) / CGFloat(peak))
            let parts = CLIKind.ordered.compactMap { cli -> (CLIKind, Int)? in
                let value = day.parts[cli] ?? 0
                return value > 0 ? (cli, value) : nil
            }
            var bottom = size.height
            for (k, part) in parts.enumerated() {
                let h = columnHeight * CGFloat(part.1) / CGFloat(day.total)
                let isTop = k == parts.count - 1
                let gap: CGFloat = (isTop || h < 2.5) ? 0 : Self.segmentGap
                let rect = CGRect(x: x, y: bottom - h + gap, width: barWidth, height: h - gap)
                let path = isTop ? Self.topRounded(rect, radius: Self.corner) : Path(rect)
                let baseColor = part.0.color(scheme)
                let shading = GraphicsContext.Shading.linearGradient(
                    Gradient(colors: [
                        baseColor.opacity(opacity),
                        baseColor.opacity(opacity * (scheme == .dark ? 0.84 : 0.90))
                    ]),
                    startPoint: CGPoint(x: rect.midX, y: rect.minY),
                    endPoint: CGPoint(x: rect.midX, y: rect.maxY)
                )
                context.fill(path, with: shading)
                bottom -= h
            }
        }
    }

    private static func topRounded(_ r: CGRect, radius: CGFloat) -> Path {
        let rad = min(radius, r.width / 2, r.height)
        var p = Path()
        p.move(to: CGPoint(x: r.minX, y: r.maxY))
        p.addArc(tangent1End: CGPoint(x: r.minX, y: r.minY),
                 tangent2End: CGPoint(x: r.maxX, y: r.minY), radius: rad)
        p.addArc(tangent1End: CGPoint(x: r.maxX, y: r.minY),
                 tangent2End: CGPoint(x: r.maxX, y: r.maxY), radius: rad)
        p.addLine(to: CGPoint(x: r.maxX, y: r.maxY))
        p.closeSubpath()
        return p
    }
}
