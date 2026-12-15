import SwiftUI
import AppKit
import TokenBarCore
import TokenBarSharedUI

/// Preferences, reachable from the gear in the popover footer.
public struct SettingsView: View {
    @ObservedObject public var settings: TokenBarCore.Settings
    @ObservedObject public var model: AppModel

    @LegacyState private var hostDraft = ""
    @LegacyState private var billingFileError: String?

    public init(settings: TokenBarCore.Settings, model: AppModel) {
        self.settings = settings
        self.model = model
    }

    private static let intervals: [TimeInterval] = [30, 60, 300, 900]
    private static let rowPadding = EdgeInsets(top: 7, leading: 10, bottom: 7, trailing: 10)

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("设置")
                    .font(.system(size: 13, weight: .semibold))

                section("通用") {
                    toggleRow("在菜单栏显示近 24 小时用量", detail: "关闭后只显示图标",
                              isOn: $settings.showCountInMenuBar)
                    rowDivider
                    toggleRow("统计子代理 (subagent) 用量", detail: "Claude Code 的 sidechain 会话",
                              isOn: $settings.includeSidechain)
                        .help("关闭时只统计主会话。")
                    rowDivider
                    VStack(alignment: .leading, spacing: 6) {
                        rowTitle("自动刷新间隔")
                        PillPicker(options: Self.intervals, selection: $settings.refreshInterval,
                                   title: Self.intervalName)
                    }
                    .padding(Self.rowPadding)
                }

                section("远程机器") {
                    remoteMachines
                }

                section("数据") {
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            rowTitle("重新解析日志")
                            rowDetail(model.isScanning ? "正在扫描…" : "保留消失日志的历史用量")
                        }
                        Spacer(minLength: 8)
                        Button("重扫") {
                            model.clearCacheAndRescan()
                        }
                        .controlSize(.small)
                        .disabled(model.isScanning)
                    }
                    .padding(Self.rowPadding)
                    rowDivider
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            rowTitle("订阅与实际账单")
                            rowDetail("导入订阅、API 和额外工具费用")
                        }
                        Spacer()
                        Button("打开文件") {
                            do {
                                try BillingLedger.createIfMissing()
                                NSWorkspace.shared.open(BillingLedger.url)
                                billingFileError = nil
                            } catch { billingFileError = "无法创建账单文件" }
                        }.controlSize(.small)
                    }.padding(Self.rowPadding)
                    rowDivider
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            rowTitle("供应商价格")
                            rowDetail("按供应商和生效日期补充费率")
                        }
                        Spacer()
                        Button("打开文件") {
                            let url = BillingLedger.url.deletingLastPathComponent().appendingPathComponent("pricing-overrides.json")
                            do {
                                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                                if !FileManager.default.fileExists(atPath: url.path) {
                                    try Data("[]\n".utf8).write(to: url, options: .atomic)
                                }
                                NSWorkspace.shared.open(url)
                                billingFileError = nil
                            } catch { billingFileError = "无法打开供应商价格文件" }
                        }.controlSize(.small)
                    }.padding(Self.rowPadding)
                }

                section("统计范围") {
                    Text("已接入 Claude、Codex、Devin、pi、Gemini、OpenCode、Antigravity 和可确认的网关调用。")
                        .font(.system(size: 10)).foregroundStyle(.secondary).padding(Self.rowPadding)
                    ForEach(model.snapshot.coverage.issues, id: \.self) { issue in
                        Text(issue).font(.system(size: 10)).foregroundStyle(.secondary).padding(Self.rowPadding)
                    }
                    Text("网页、云端及其他机器的用量尚未自动采集。计价比例仅针对已采集量。")
                        .font(.system(size: 10)).foregroundStyle(.secondary).padding(Self.rowPadding)
                    if let billingFileError {
                        Text(billingFileError).font(.system(size: 10)).foregroundStyle(Theme.serious).padding(Self.rowPadding)
                    }
                }

                Text("数据均为只读扫描，不会修改任何 CLI 的日志。")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .padding(.leading, 4)
            }
            .padding(Theme.inset)
        }
        .frame(width: 300, height: 620)
    }

    private var remoteMachines: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(settings.machines.hosts, id: \.self) { host in
                HStack(spacing: 8) {
                    Button {
                        settings.selectRemote(host)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: settings.remoteHost == host && settings.remoteEnabled
                                  ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(settings.remoteHost == host && settings.remoteEnabled
                                                 ? Color.accentColor : Color.secondary)
                            Text(host).lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 0)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("切换到 " + host)
                    Button {
                        settings.removeRemote(host)
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("移除 " + host)
                    .help("从本机列表移除，不修改 SSH 配置")
                }
                .font(.system(size: 12))
            }
            if !settings.remoteHost.isEmpty {
                Toggle("统计所选机器", isOn: $settings.remoteEnabled)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .font(.system(size: 11))
            }
            HStack {
                TextField("SSH 别名或 user@host", text: $hostDraft)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12))
                    .onSubmit(addHost)
                Button("添加", action: addHost)
                    .controlSize(.small)
                    .disabled(RemoteMachines.destination(hostDraft) == nil)
            }
            Text(!hostDraft.isEmpty && RemoteMachines.destination(hostDraft) == nil
                 ? "请只填主机名或 SSH 别名。端口请在 SSH 配置中设置。"
                 : "添加后通过 SSH 连接。远端需有 Python 3.8+，每次仅统计一台远程机器。")
                .font(.system(size: 10)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(Self.rowPadding)
    }

    private func addHost() {
        guard let host = RemoteMachines.destination(hostDraft) else { return }
        settings.selectRemote(host)
        hostDraft = ""
    }

    private func section<Content: View>(_ title: String,
                                        @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .padding(.leading, 4)
            VStack(alignment: .leading, spacing: 0) {
                content()
            }
            .glassCard(cornerRadius: 12)
        }
    }

    private func toggleRow(_ title: String, detail: String, isOn: Binding<Bool>) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                rowTitle(title)
                rowDetail(detail)
            }
            Spacer(minLength: 8)
            Toggle(title, isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
        }
        .padding(Self.rowPadding)
    }

    private var rowDivider: some View {
        HairlineDivider(inset: 10)
    }

    private func rowTitle(_ text: String) -> some View {
        Text(text).font(.system(size: 12))
    }

    private func rowDetail(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 10))
            .foregroundStyle(.tertiary)
            .lineLimit(1)
    }

    private static func intervalName(_ seconds: TimeInterval) -> String {
        seconds < 60 ? "\(Int(seconds)) 秒" : "\(Int(seconds / 60)) 分钟"
    }
}
