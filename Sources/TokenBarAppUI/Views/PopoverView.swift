import SwiftUI
import AppKit
import QuartzCore
import TokenBarCore
import TokenBarSharedUI

/// Keeps `MenuBarExtra`'s backing window tightly fitted to `PopoverView`'s height
/// synchronously during AppKit's layout pass.
private final class SyncHeightNSView: NSView {
    private var isSyncing = false

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncWindowHeightIfNeeded()
    }

    override func layout() {
        super.layout()
        syncWindowHeightIfNeeded()
    }

    override func viewWillDraw() {
        super.viewWillDraw()
        syncWindowHeightIfNeeded()
    }

    private func syncWindowHeightIfNeeded() {
        guard !isSyncing, let window else { return }
        guard window.frame.height > 1 else { return }

        isSyncing = true
        defer { isSyncing = false }

        for _ in 0..<2 {
            let targetHeight = ceil(bounds.height)
            guard targetHeight > 100 else { return }

            let targetSize = NSSize(width: Theme.panelWidth, height: targetHeight)
            let targetRect = window.frameRect(
                forContentRect: NSRect(origin: .zero, size: targetSize)
            )
            var frame = window.frame
            guard abs(frame.height - targetRect.height) > 0.5
                    || abs(frame.width - targetRect.width) > 0.5 else {
                return
            }

            let topY = frame.maxY
            frame.size = targetRect.size
            frame.origin.y = topY - targetRect.height

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            window.setFrame(frame, display: false, animate: false)
            window.contentView?.layoutSubtreeIfNeeded()
            CATransaction.commit()
        }
    }
}

private struct WindowHeightSync: NSViewRepresentable {
    func makeNSView(context: Context) -> SyncHeightNSView {
        SyncHeightNSView(frame: .zero)
    }

    func updateNSView(_ nsView: SyncHeightNSView, context: Context) {}
}

/// Which breakdown the panel is showing.
public enum BreakdownTab: String, CaseIterable, Identifiable {
    case cli, entry, model, origin

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .cli: return "按 CLI"
        case .entry: return "按入口"
        case .model: return "按模型"
        case .origin: return "按机器"
        }
    }
}

/// The dropdown panel shown when the menu bar item is clicked.
public struct PopoverView: View {
    @ObservedObject public var model: AppModel
    @LegacyState private var tab: BreakdownTab
    @LegacyState private var expandedCLI: CLIKind?
    @LegacyState private var showSettings = false
    @LegacyState private var showAccounts = false
    @Environment(\.colorScheme) private var scheme

    public init(model: AppModel, initialTab: BreakdownTab = .cli, initialExpanded: CLIKind? = nil) {
        self.model = model
        _tab = LegacyState(initialValue: initialTab)
        _expandedCLI = LegacyState(initialValue: initialExpanded)
    }

    public var body: some View {
        VStack(spacing: 0) {
            if showAccounts {
                CodexAccountsView { showAccounts = false }
            } else {
                overview
            }
        }
        .frame(width: Theme.panelWidth)
        .fixedSize(horizontal: false, vertical: true)
        .background(WindowHeightSync())
    }

    private var overview: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 14) {
                PillPicker(options: TimeRange.allCases,
                           selection: Binding(get: { model.range }, set: { model.setRange($0) }),
                           title: \.displayName)

                SummaryHeader(tokens: model.snapshot.totalTokens,
                              cost: model.snapshot.totalCost,
                              range: model.range,
                              loading: awaitingFirstScan)

                if model.snapshot.totalCost.reportedTokens > 0 {
                    HStack {
                        Text("日志记录费用（部分）")
                        Spacer()
                        Text("≈ " + Fmt.usd(model.snapshot.totalCost.reportedUSD)).monospacedDigit()
                    }
                    .font(.system(size: 10)).foregroundStyle(.secondary)
                    .help("仅汇总日志中非零费用记录，可能是客户端估算；不与上方估算重复相加，也不代表账单。")
                }
                if !model.snapshot.billing.charges(in: model.range).isEmpty {
                    HStack {
                        Text("已导入账单")
                        Spacer()
                        Text(Fmt.usd(model.snapshot.billing.usd(in: model.range))).monospacedDigit()
                    }
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                    .help("来自 billing.json 的订阅、API 或工具收费，按账单日期统计；与 token 等价估算分开显示。")
                }

                TrendChart(series: model.snapshot.trendSeries)
            }
            .padding(Theme.inset)

            HairlineDivider()

            VStack(alignment: .leading, spacing: 8) {
                PillPicker(options: BreakdownTab.allCases, selection: $tab, title: \.displayName)
                    .padding(.horizontal, Theme.inset)

                breakdownSection
                    .padding(.horizontal, Theme.inset - 8)
            }
            .padding(.vertical, 12)

            remoteStatusLine
            if !model.snapshot.coverage.issues.isEmpty {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "info.circle")
                    Text("部分用量尚未覆盖 · 设置中查看").lineLimit(1)
                }
                .font(.system(size: 10)).foregroundStyle(.secondary)
                .padding(.horizontal, Theme.inset).padding(.bottom, 8)
                .help(model.snapshot.coverage.issues.joined(separator: "\n"))
            }

            HairlineDivider()
            footer
        }
    }

    // MARK: - Breakdowns

    @ViewBuilder
    private var breakdownSection: some View {
        switch tab {
        case .cli:    cliSection
        case .entry:  entrySection
        case .model:  modelSection
        case .origin: originSection
        }
    }

    private var rangeTotal: Int { max(model.snapshot.totalTokens, 1) }

    private var awaitingFirstScan: Bool {
        model.isScanning && model.snapshot.buckets.isEmpty
    }

    private func share(_ row: BreakdownRow) -> Double {
        Double(row.total) / Double(rangeTotal)
    }

    private var cliSection: some View {
        let rows = model.snapshot.byCLI

        return VStack(alignment: .leading, spacing: 0) {
            ForEach(rows) { row in
                let isExpanded = row.cli != nil && expandedCLI == row.cli
                VStack(alignment: .leading, spacing: 0) {
                    Button {
                        toggle(row.cli)
                    } label: {
                        ShareRow(title: row.title, tokens: row.total, cost: row.cost,
                                 share: share(row),
                                 barColor: row.cli?.color(scheme) ?? Theme.neutralBar,
                                 expanded: isExpanded) {
                            SeriesDot(cli: row.cli)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .hoverHighlight()

                    if let cli = row.cli, isExpanded {
                        modelDetail(for: cli, cliTotal: row.total)
                            .transition(.opacity)
                    }
                }
            }

            if rows.isEmpty { emptyState }
        }
    }

    private func modelDetail(for cli: CLIKind, cliTotal: Int) -> some View {
        let models = model.snapshot.byModel(cli: cli)
        return VStack(alignment: .leading, spacing: 5) {
            if models.isEmpty {
                Text("无数据")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
            } else {
                ForEach(models) { m in
                    HStack(spacing: 6) {
                        Text(m.title)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(m.title)
                        Text(Fmt.percent(Double(m.total) / Double(max(cliTotal, 1))))
                            .foregroundStyle(.tertiary)
                            .fixedSize()
                        Spacer(minLength: 4)
                        Text(Fmt.compact(m.total))
                            .fixedSize()
                        CostLabel(cost: m.cost, size: 10)
                            .frame(width: 62, alignment: .trailing)
                    }
                    .font(.system(size: 10))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.leading, 28)
        .padding(.trailing, 24)
        .padding(.top, 1)
        .padding(.bottom, 8)
    }

    private var modelSection: some View {
        let rows = model.snapshot.byModel()
        let visible = min(rows.count, Self.visibleModelRows)

        return VStack(alignment: .leading, spacing: 0) {
            if rows.isEmpty {
                emptyState
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(rows) { row in
                            ShareRow(title: row.title,
                                     subtitle: Presentation.modelSubtitle(row),
                                     tokens: row.total, cost: row.cost, share: share(row),
                                     barColor: row.cli?.color(scheme) ?? Theme.neutralBar) {
                                SeriesDot(cli: row.cli)
                            }
                            .frame(height: Self.modelRowHeight, alignment: .top)
                            .hoverHighlight()
                        }
                    }
                }
                .frame(height: Self.modelRowHeight * CGFloat(visible))

                VStack(alignment: .leading, spacing: 2) {
                    if rows.count > visible {
                        footnote("下滑查看其余 \(rows.count - visible) 个模型")
                    }
                    let unpriced = rows.filter { $0.cost.coverage == 0 }
                    if !unpriced.isEmpty {
                        footnote("\(unpriced.count) 个模型缺少费率，未计入费用")
                    }
                    if rows.contains(where: { $0.cost.hasInferred }) {
                        footnote("~ 表示无官方定价，按 kimi-k3 费率估算")
                    }
                }
                .padding(.horizontal, 6)
                .padding(.top, 6)
            }
        }
    }

    private static let modelRowHeight: CGFloat = 46
    private static let visibleModelRows = 6

    private var originSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(model.snapshot.byOrigin) { row in
                ShareRow(title: row.title, tokens: row.total, cost: row.cost,
                         share: share(row), barColor: Theme.neutralBar) {
                    Image(systemName: (Origin(rawValue: row.id) ?? .local).symbol)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .hoverHighlight()
            }

            if model.snapshot.byOrigin.isEmpty { emptyState }
        }
    }

    private var entrySection: some View {
        let rows = model.snapshot.byEntry
        let t3OutsideRange = !rows.contains { $0.id == "t3-code" }
            && model.snapshot.buckets.contains { $0.viaT3 == true }
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(rows) { row in
                ShareRow(title: row.title, tokens: row.total, cost: row.cost,
                         share: share(row), barColor: row.cli?.color(scheme) ?? Theme.neutralBar) {
                    SeriesDot(cli: row.cli)
                }
                .hoverHighlight()
            }
            if rows.isEmpty { emptyState }
            if t3OutsideRange {
                HStack(spacing: 6) {
                    footnote("T3 Code 此时段无用量")
                    Button("查看全部") { model.setRange(.all) }
                        .buttonStyle(.plain)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(Color.accentColor)
                }
                .padding(.horizontal, 6)
                .padding(.top, 6)
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 6) {
            Image(systemName: model.isScanning ? "hourglass" : "tray")
                .font(.system(size: 18, weight: .light))
            Text(model.isScanning ? "正在扫描日志…" : "\(model.range.displayName)暂无用量")
                .font(.system(size: 11))
        }
        .foregroundStyle(.tertiary)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 18)
    }

    private func footnote(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 10))
            .foregroundStyle(.tertiary)
    }

    private func toggle(_ cli: CLIKind?) {
        guard let cli else { return }
        expandedCLI = (expandedCLI == cli) ? nil : cli
    }

    // MARK: - Status & footer

    @ViewBuilder
    private var remoteStatusLine: some View {
        if model.settings.remoteEnabled, case .offline(let reason) = model.snapshot.remoteStatus {
            let hasRemoteData = model.snapshot.buckets.contains { $0.origin == RemoteCollector.origin }
            let host = model.snapshot.remoteHost
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(Theme.serious)
                VStack(alignment: .leading, spacing: 1) {
                    Text(hasRemoteData ? "\(host) 离线，显示上次结果" : "\(host) 离线，本次未统计")
                        .foregroundStyle(.primary)
                    Text(reason)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .help(reason)
                }
            }
            .font(.system(size: 10))
            .padding(9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Theme.serious.opacity(0.14))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(Theme.serious.opacity(0.28), lineWidth: 0.75)
                    )
            )
            .padding(.horizontal, Theme.inset)
            .padding(.bottom, 12)
        }
    }

    private var statusSummary: String {
        Presentation.remoteStatusSummary(
            scannedAt: model.snapshot.scannedAt,
            isScanning: model.isScanning,
            remoteEnabled: model.settings.remoteEnabled,
            remoteHost: model.snapshot.remoteHost,
            remoteStatus: model.snapshot.remoteStatus,
            hasRemoteData: model.snapshot.buckets.contains { $0.origin == RemoteCollector.origin },
            includeOfflineDetail: false
        )
    }

    private var statusHelp: String {
        var text = "本机扫描耗时 \(Fmt.duration(model.snapshot.scanDuration))"
        if model.snapshot.allTimeTokens > 0 {
            text += "\n历史累计 \(Fmt.grouped(model.snapshot.allTimeTokens)) token"
        }
        return text
    }

    private var footer: some View {
        HStack(spacing: 4) {
            if model.isScanning {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.6)
                    .frame(width: 14, height: 14)
            }
            Text(statusSummary)
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(statusHelp)

            Spacer(minLength: 8)

            if #available(macOS 26.0, *) {
                GlassEffectContainer(spacing: 6) {
                    footerActions
                }
            } else {
                footerActions
            }
        }
        .padding(.leading, Theme.inset)
        .padding(.trailing, Theme.inset - 4)
        .padding(.vertical, 8)
    }

    private var footerActions: some View {
        HStack(spacing: 5) {
            Button {
                showAccounts = true
            } label: {
                Image(systemName: "person.2")
            }
            .buttonStyle(IconButtonStyle())
            .accessibilityLabel("Codex 账号与剩余额度")
            .help("Codex 账号与剩余额度")

            Button {
                model.refresh(forceRemote: true)
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(IconButtonStyle())
            .disabled(model.isScanning)
            .help("刷新")

            Button {
                showSettings.toggle()
            } label: {
                Image(systemName: "gearshape")
            }
            .buttonStyle(IconButtonStyle())
            .popover(isPresented: $showSettings, arrowEdge: .bottom) {
                SettingsView(settings: model.settings, model: model)
            }
            .help("设置")

            Button {
                NSApplication.shared.terminate(nil)
            } label: {
                Image(systemName: "power")
            }
            .buttonStyle(IconButtonStyle())
            .help("退出 TokenBar")
        }
    }
}
