import Foundation

/// Shared human-readable presentation strings used by both the macOS UI views
/// and `--dump-json` CLI/Raycast output so copy never drifts across surfaces.
public enum Presentation {
    public static func modelSubtitle(_ row: BreakdownRow) -> String {
        let source = row.subtitle ?? "多个 CLI"
        guard row.tokens.cacheRead > 0, row.total > 0 else { return source }
        let share = Double(row.tokens.cacheRead) / Double(row.total)
        return "\(source) · 缓存读取 \(Fmt.percent(share))"
    }

    public static func costLabel(_ cost: CostEstimate) -> String {
        if cost.coverage == 0 && cost.totalTokens > 0 {
            return "未计价"
        }
        let prefix = cost.hasInferred ? "~" : "≈"
        let suffix = cost.isPartial ? "+" : ""
        return "\(prefix) \(Fmt.usd(cost.usd))\(suffix)"
    }

    public static func costDetail(_ cost: CostEstimate) -> String {
        var parts: [String] = []
        if cost.isPartial {
            let percent = cost.coveragePercent == 0 && cost.coverage > 0 ? "<1" : String(cost.coveragePercent)
            parts.append("\(percent)% 已计价")
        } else {
            parts.append("均已计价")
        }
        if cost.hasInferred, cost.totalTokens > 0 {
            let share = Int((Double(cost.inferredTokens) / Double(cost.totalTokens) * 100).rounded())
            parts.append(share >= 1 ? "\(share)% 估算费率" : "含估算费率")
        }
        return parts.joined(separator: " · ")
    }

    public static func costHelp(_ cost: CostEstimate) -> String {
        var text = "费用按可用的模型／供应商价格估算，不等于实际账单。计价比例仅针对已采集用量，不代表所有工具都已覆盖。"
        if cost.isPartial {
            text += "\n\(Fmt.compact(cost.unpricedTokens)) token 缺少匹配费率，未计入。"
        }
        if cost.hasInferred {
            text += "\n\(Fmt.compact(cost.inferredTokens)) token 无官方定价，按 kimi-k3 费率估算（swe-2 由 kimi-k3 后训练而来）。"
        }
        return text
    }

    public static func remoteStatusSummary(
        scannedAt: Date,
        isScanning: Bool,
        remoteEnabled: Bool,
        remoteHost: String,
        remoteStatus: RemoteStatus,
        hasRemoteData: Bool,
        includeOfflineDetail: Bool
    ) -> String {
        let scannedRel = Fmt.relative(scannedAt)
        let local = isScanning ? "扫描中…" : "更新于 \(scannedRel)"
        guard !remoteHost.isEmpty else { return local }
        guard remoteEnabled else { return local + " · \(remoteHost) 已关闭" }
        switch remoteStatus {
        case .ok(let date):
            let remoteRel = Fmt.relative(date)
            return (remoteRel == scannedRel || isScanning)
                ? local + " · 含 \(remoteHost)"
                : local + " · \(remoteHost) \(remoteRel)"
        case .fetching:
            return local + " · 正在连接 \(remoteHost)"
        case .offline:
            guard includeOfflineDetail else { return local }
            return hasRemoteData
                ? local + " · \(remoteHost) 离线（显示缓存）"
                : local + " · \(remoteHost) 离线"
        case .idle:
            return local
        }
    }
}
