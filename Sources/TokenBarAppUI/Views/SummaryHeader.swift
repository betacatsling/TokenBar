import SwiftUI
import TokenBarCore

/// The headline: total tokens for the active range, with the cost estimate beside it.
public struct SummaryHeader: View {
    public let tokens: Int
    public let cost: CostEstimate
    public let range: TimeRange
    public var loading = false

    public init(tokens: Int, cost: CostEstimate, range: TimeRange, loading: Bool = false) {
        self.tokens = tokens
        self.cost = cost
        self.range = range
        self.loading = loading
    }

    public var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                label(range.displayName + "用量")
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(loading ? "—" : Fmt.compact(tokens))
                        .font(.system(size: 32, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(loading ? HierarchicalShapeStyle.tertiary : .primary)
                    Text("tokens")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                fine(loading ? " " : Fmt.grouped(tokens))
                    .monospacedDigit()
            }

            Spacer(minLength: 8)

            VStack(alignment: .trailing, spacing: 2) {
                label("估算费用")
                HStack(alignment: .firstTextBaseline, spacing: 2) {
                    if !loading && cost.coverage > 0 {
                        Text("≈")
                            .font(.system(size: 14, weight: .medium, design: .rounded))
                            .foregroundStyle(.secondary)
                    }
                    Text(loading ? "—" : cost.coverage == 0 ? "未计价" : Fmt.detailedUSD(cost.usd))
                        .font(.system(size: 21, weight: .semibold, design: .rounded))
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .monospacedDigit()
                        .foregroundStyle(loading ? HierarchicalShapeStyle.tertiary : .primary)
                }
                fine(loading ? " " : Presentation.costDetail(cost))
            }
            .help(Presentation.costHelp(cost))
        }
    }

    private func label(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.secondary)
    }

    private func fine(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 10))
            .foregroundStyle(.secondary)
            .lineLimit(1)
    }
}
