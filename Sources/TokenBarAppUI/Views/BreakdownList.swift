import SwiftUI
import TokenBarCore

/// One line of a breakdown list: key, name, share, tokens, cost, and a bar.
public struct ShareRow<Key: View>: View {
    public let title: String
    public var subtitle: String? = nil
    public let tokens: Int
    public let cost: CostEstimate
    public let share: Double
    public let barColor: Color
    public var expanded: Bool? = nil
    @ViewBuilder public var key: () -> Key

    public init(title: String, subtitle: String? = nil, tokens: Int, cost: CostEstimate,
                share: Double, barColor: Color, expanded: Bool? = nil,
                @ViewBuilder key: @escaping () -> Key) {
        self.title = title
        self.subtitle = subtitle
        self.tokens = tokens
        self.cost = cost
        self.share = share
        self.barColor = barColor
        self.expanded = expanded
        self.key = key
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                key()
                    .frame(width: 14)

                VStack(alignment: .leading, spacing: 1) {
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Text(title)
                            .font(.system(size: 12))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(title)
                        Text(Fmt.percent(share))
                            .font(.system(size: 10))
                            .monospacedDigit()
                            .foregroundStyle(.tertiary)
                            .fixedSize()
                    }
                    if let subtitle {
                        Text(subtitle)
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 6)

                Text(Fmt.compact(tokens))
                    .font(.system(size: 12, weight: .medium))
                    .monospacedDigit()
                    .fixedSize()

                CostLabel(cost: cost)
                    .frame(width: 62, alignment: .trailing)

                if let expanded {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .frame(width: 10)
                }
            }

            ShareBar(fraction: share, color: barColor)
                .padding(.leading, 22)
                .padding(.trailing, expanded == nil ? 0 : 18)
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 8)
    }
}

public struct CostLabel: View {
    public let cost: CostEstimate
    public var size: CGFloat = 11

    public init(cost: CostEstimate, size: CGFloat = 11) {
        self.cost = cost
        self.size = size
    }

    public var body: some View {
        if cost.totalTokens > 0 && cost.coverage == 0 {
            Text("未计价")
                .font(.system(size: max(9, size - 1)))
                .foregroundStyle(.tertiary)
                .fixedSize()
        } else {
            HStack(spacing: 1) {
                Text(Fmt.usd(cost.usd))
                    .font(.system(size: size))
                    .monospacedDigit()
                    .lineLimit(1)
                    .fixedSize()
                    .foregroundStyle(.secondary)
                    .help("已计价部分约 \(Fmt.detailedUSD(cost.usd))")
                if cost.isPartial {
                    marker("+", help: "含 \(Fmt.compact(cost.unpricedTokens)) token 缺少匹配费率，未计入")
                }
                if cost.hasInferred {
                    marker("~", help: "含 \(Fmt.compact(cost.inferredTokens)) token 无官方定价，"
                           + "按 kimi-k3 费率估算（swe-2 由 kimi-k3 后训练而来）")
                }
            }
        }
    }

    private func marker(_ glyph: String, help: String) -> some View {
        Text(glyph)
            .font(.system(size: max(9, size - 1), weight: .semibold))
            .foregroundStyle(.tertiary)
            .help(help)
    }
}

public struct ShareBar: View {
    public let fraction: Double
    public var color: Color = .accentColor
    @Environment(\.colorScheme) private var scheme

    public init(fraction: Double, color: Color = .accentColor) {
        self.fraction = fraction
        self.color = color
    }

    public var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(scheme == .dark ? 0.12 : 0.08))
                Capsule()
                    .fill(
                        LinearGradient(
                            colors: [color.opacity(0.84), color],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
                    .frame(width: max(4, geo.size.width * min(max(fraction, 0), 1)))
            }
        }
        .frame(height: 5)
    }
}
