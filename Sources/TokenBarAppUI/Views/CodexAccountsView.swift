import SwiftUI
import TokenBarCore
import TokenBarSharedUI

@MainActor
final class CodexPanelModel: ObservableObject {
    // The menu disappears when the user's browser opens. Keep the login alive across presentations.
    static let shared = CodexPanelModel()
    private let service: CodexAccounts
    private let now: () -> Date
    private let fetch: (CodexAccount) async throws -> CodexQuota
    private let browser = CodexBrowserLogin()
    @Published var accounts: [CodexAccount] = []
    @Published var results: [String: Result<CodexQuota, Error>] = [:]
    @Published var busy = false
    @Published var signingIn = false
    @Published var switching: String?
    @Published var problem: String?
    @Published private(set) var stale: Set<String> = []
    private var listFailed = false
    private var retryAfter: [String: Date] = [:]
    private var requests: [String: Task<Void, Never>] = [:]

    init(service: CodexAccounts = CodexAccounts(), now: @escaping () -> Date = Date.init,
         fetch: ((CodexAccount) async throws -> CodexQuota)? = nil) {
        self.service = service
        self.now = now
        self.fetch = fetch ?? { try await service.quota($0) }
    }

    private func forget(_ id: String) {
        requests.removeValue(forKey: id)?.cancel()
        results[id] = nil
        stale.remove(id)
        retryAfter[id] = nil
    }

    private func previous(_ id: String, at date: Date) -> CodexQuota? {
        guard let quota = try? results[id]?.get(),
              date >= quota.checkedAt,
              !quota.windows.contains(where: { ($0.reset ?? .distantFuture) <= date })
        else { return nil }
        return quota
    }

    func refreshIfNeeded() {
        guard !busy else { return }
        do {
            let next = try service.list()
            let date = now()
            if next != accounts || listFailed { problem = nil }
            listFailed = false
            // Login changes and removal invalidate only the affected rows, including pending responses.
            for old in accounts where !next.contains(old) { forget(old.id) }
            if next != accounts { accounts = next }
            for account in next {
                let id = account.id
                guard requests[id] == nil else { continue }
                let cached = previous(id, at: date)
                if let retry = retryAfter[id], retry > date, cached != nil || !stale.contains(id) { continue }
                if let cached, !stale.contains(id), date.timeIntervalSince(cached.checkedAt) < 300 { continue }
                if cached == nil { results[id] = nil; stale.remove(id) }
                requests[id] = Task {
                    let result: Result<CodexQuota, Error>
                    do { result = .success(try await fetch(account)) }
                    catch { result = .failure(error) }
                    guard !Task.isCancelled, accounts.contains(account) else { return }
                    switch result {
                    case .success:
                        results[id] = result
                        stale.remove(id)
                        retryAfter[id] = nil
                    case .failure(let error):
                        retryAfter[id] = now().addingTimeInterval(60)
                        if CodexAccounts.isTemporary(error), previous(id, at: now()) != nil {
                            stale.insert(id)
                        } else {
                            stale.remove(id)
                            results[id] = result
                        }
                    }
                    requests[id] = nil
                }
            }
        } catch {
            listFailed = true
            for old in accounts { forget(old.id) }
            accounts = []
            problem = CodexAccounts.message(for: error)
        }
    }

    func waitForRefresh() async {
        for request in Array(requests.values) { await request.value }
    }

    func login(_ item: CodexAccount? = nil) {
        guard !busy else { return }
        problem = nil
        do {
            try browser.start(accounts: service, replacing: item) { [weak self] result in
                guard let self else { return }
                self.signingIn = false
                self.busy = false
                switch result {
                case .success:
                    self.refreshIfNeeded()
                case .failure(let error): self.problem = CodexAccounts.message(for: error)
                }
            }
            signingIn = true
            busy = true
        } catch { problem = CodexAccounts.message(for: error) }
    }

    func cancelLogin() { browser.cancel() }

    func activate(_ item: CodexAccount) {
        guard !busy, !item.active else { return }
        let current = accounts.first(where: \.active)
        busy = true
        switching = item.id
        problem = nil
        Task {
            // Join an in-flight check for this account without waiting on the other rows.
            await requests[item.id]?.value
            let quota = stale.contains(item.id) ? nil : previous(item.id, at: now())
            var failure: String?
            do {
                try await CodexDesktopSwitch.run(item, current: current, quota: quota,
                                                 service: service, client: ChatGPTClient())
            } catch {
                failure = (error as? DesktopSwitchError)?.rawValue ?? CodexAccounts.message(for: error)
            }
            switching = nil
            busy = false
            refreshIfNeeded()
            if let failure { problem = failure }
        }
    }

    func remove(_ item: CodexAccount) {
        guard !busy else { return }
        do {
            try service.remove(item)
            refreshIfNeeded()
        } catch { problem = CodexAccounts.message(for: error) }
    }
}

struct CodexAccountsView: View {
    @ObservedObject private var model = CodexPanelModel.shared
    @LegacyState private var removing: CodexAccount?
    let back: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Button(action: back) { Image(systemName: "chevron.left") }
                    .buttonStyle(IconButtonStyle()).accessibilityLabel("返回用量")
                Text("Codex 账号").font(.system(size: 14, weight: .semibold))
                Spacer()
                if model.busy {
                    ProgressView().controlSize(.small)
                }
                Button { model.login() } label: { Image(systemName: "plus") }
                    .buttonStyle(IconButtonStyle()).disabled(model.busy || removing != nil)
                    .accessibilityLabel("添加账号").help("添加 ChatGPT 账号")
            }
            if model.accounts.isEmpty && model.problem == nil && !model.signingIn {
                Button("添加 ChatGPT 账号") { model.login() }
                    .frame(maxWidth: .infinity).padding(.vertical, 12).disabled(model.busy)
            }
            if model.accounts.count > 2 {
                ScrollView { cards }.frame(height: 320)
            } else {
                cards
            }
            if let problem = model.problem {
                Text(problem).foregroundStyle(Theme.serious)
            }
            if let item = removing {
                Text("从 TokenBar 移除 \(displayName(item))？")
                HStack {
                    Spacer()
                    Button("取消") { removing = nil }
                    Button("移除", role: .destructive) { removing = nil; model.remove(item) }
                }
            } else if model.signingIn {
                HStack {
                    Text("等待浏览器登录…").foregroundStyle(.secondary)
                    Spacer()
                    Button("取消") { model.cancelLogin() }
                }
            }
        }
        .font(.system(size: 12))
        .controlSize(.small)
        .padding(Theme.inset)
        .onDisappear { removing = nil }
    }

    private func displayName(_ account: CodexAccount) -> String {
        model.accounts.contains { $0.id != account.id && $0.email == account.email } ? account.label : account.email
    }

    private func details(_ account: CodexAccount) -> String {
        guard let quota = try? model.results[account.id]?.get() else { return account.label }
        let time = quota.checkedAt.formatted(date: .omitted, time: .shortened)
        return "\(account.label)\n更新于 \(time)"
    }

    private func planName(_ account: CodexAccount) -> String {
        let live = try? model.results[account.id]?.get().plan
        let plan = [live, account.plan].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty && $0.lowercased() != "unknown" }
        guard let plan else { return "套餐未知" }
        let name = plan.replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "-", with: " ")
        return name.lowercased() == "promax" ? "Pro Max" : name.capitalized
    }

    private var cards: some View {
        VStack(spacing: 10) {
            ForEach(model.accounts) { account in
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 6) {
                        Text(displayName(account)).fontWeight(.medium)
                            .lineLimit(1).truncationMode(.middle).help(details(account))
                        Text(planName(account))
                            .font(.system(size: 11, weight: .medium))
                            .lineLimit(1).padding(.horizontal, 7).padding(.vertical, 2)
                            .background(Theme.track, in: Capsule())
                            .layoutPriority(1)
                        if model.stale.contains(account.id) {
                            Image(systemName: "clock.arrow.circlepath").foregroundStyle(Theme.serious)
                                .help("刷新失败，显示上次额度。\n" + details(account))
                                .accessibilityLabel("刷新失败，显示上次额度")
                        }
                        Spacer(minLength: 0)
                        if account.active {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(Color.accentColor).accessibilityLabel("当前账号").help("当前账号")
                        } else {
                            Button(model.switching == account.id ? "切换中…" : "切换") { model.activate(account) }
                                .help("切换账号并重启 ChatGPT")
                            Menu {
                                Button("重新登录") { model.login(account) }
                                Button("移除账号", role: .destructive) { removing = account }
                            } label: { Image(systemName: "ellipsis") }
                            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                            .accessibilityLabel("管理账号")
                        }
                    }
                    .disabled(model.busy || removing != nil)
                    switch model.results[account.id] {
                    case .success(let quota):
                        if quota.windows.isEmpty {
                            Text("暂无额度信息").foregroundStyle(.secondary)
                        }
                        ForEach(Array(quota.windows.enumerated()), id: \.offset) { _, window in
                            meter(window)
                        }
                    case .failure(let error):
                        Text(CodexAccounts.message(for: error)).foregroundStyle(Theme.serious)
                    case nil:
                        Capsule().fill(Theme.track).frame(height: 5)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12).glassCard()
            }
        }
    }

    private func meter(_ window: CodexQuota.Window) -> some View {
        VStack(spacing: 5) {
            HStack(spacing: 6) {
                Text(window.title).foregroundStyle(.secondary)
                Text("剩余 \(window.remaining.formatted(.number.precision(.fractionLength(0...1))))%")
                    .fontWeight(.medium)
                Spacer(minLength: 0)
                if let date = window.reset {
                    let time = Calendar.current.isDateInToday(date)
                        ? date.formatted(date: .omitted, time: .shortened)
                        : date.formatted(.dateTime.month(.defaultDigits).day().hour().minute())
                    Text("\(time) 重置").foregroundStyle(.secondary)
                }
            }
            .monospacedDigit()
            GeometryReader { geo in
                Capsule().fill(Theme.track).overlay(alignment: .leading) {
                    Capsule().fill(window.remaining <= 15 ? Theme.serious : Color.accentColor)
                        .frame(width: geo.size.width * window.remaining / 100)
                }
            }.frame(height: 5)
        }
    }
}
