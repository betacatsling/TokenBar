import Foundation

public struct CodexQuota: Sendable {
    public struct Window: Sendable {
        public let seconds: Int
        public let remaining: Double
        public let reset: Date?
        public var title: String {
            if seconds == 604800 { return "每周" }
            if seconds % 86400 == 0 { return "\(seconds / 86400) 天" }
            if seconds % 3600 == 0 { return "\(seconds / 3600) 小时" }
            if seconds % 60 == 0 { return "\(seconds / 60) 分钟" }
            return "\(seconds) 秒"
        }
    }
    public let plan: String
    public let windows: [Window]
    public let checkedAt: Date
    fileprivate let revision: Data

    private struct Response: Decodable {
        struct Limits: Decodable {
            struct Period: Decodable {
                let used_percent: Double
                let limit_window_seconds: Int
                let reset_at: Double?
                let reset_after_seconds: Double?
            }
            let primary_window: Period?
            let secondary_window: Period?
        }
        let account_id: String
        let user_id: String
        let plan_type: String?
        let rate_limit: Limits?
    }

    init(data: Data, credential: CodexCredential, now: Date = Date()) throws {
        guard let result = try? JSONDecoder().decode(Response.self, from: data) else { throw AccountFailure.unknown }
        guard result.account_id == credential.workspace, result.user_id == credential.user else {
            throw AccountFailure.mismatched
        }
        plan = result.plan_type ?? credential.account.plan
        checkedAt = now
        revision = credential.account.revision
        let limits = result.rate_limit
        windows = [limits?.primary_window, limits?.secondary_window].compactMap { period -> Window? in
            guard let period, period.limit_window_seconds > 0, period.used_percent >= 0 else { return nil }
            let reset = period.reset_at.map(Date.init(timeIntervalSince1970:))
                ?? period.reset_after_seconds.map { now.addingTimeInterval($0) }
            return Window(seconds: period.limit_window_seconds, remaining: max(0, 100 - period.used_percent), reset: reset)
        }.sorted { $0.seconds < $1.seconds }
    }
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

public struct CodexAccounts: Sendable {
    let store: CodexAccountStore
    public init() { store = CodexAccountStore() }
    init(store: CodexAccountStore) { self.store = store }

    public func list() throws -> [CodexAccount] { try store.list() }
    public func remove(_ account: CodexAccount) throws { try store.remove(account) }

    static func validateStatus(_ code: Int?) throws {
        switch code {
        case 200: return
        case 401, 403: throw AccountFailure.expired
        case 429: throw AccountFailure.limited
        default: throw AccountFailure.offline
        }
    }

    public func quota(_ account: CodexAccount) async throws -> CodexQuota {
        let credentials = try store.credential(for: account)
        var request = URLRequest(url: URL(string: "https://chatgpt.com/backend-api/wham/usage")!)
        request.setValue("Bearer " + credentials.accessToken, forHTTPHeaderField: "Authorization")
        request.setValue(credentials.workspace, forHTTPHeaderField: "ChatGPT-Account-Id")
        request.setValue("TokenBar", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 12
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForResource = 18
        let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        do {
            let (data, response) = try await session.data(for: request)
            try Self.validateStatus((response as? HTTPURLResponse)?.statusCode)
            _ = try store.credential(for: account)
            return try CodexQuota(data: data, credential: credentials)
        } catch let error as AccountFailure { throw error }
        catch { throw AccountFailure.offline }
    }

    @MainActor
    public func activate(_ item: CodexAccount, current: CodexAccount?, verifiedBy quota: CodexQuota? = nil,
                         beforeCommit: () async throws -> Void = {}) async throws {
        // Reuse a recent identity check only for the exact credential bytes about to go live.
        if let quota, quota.revision == item.revision, (0..<60).contains(-quota.checkedAt.timeIntervalSinceNow) {
            _ = try store.credential(for: item)
        } else {
            _ = try await self.quota(item)
        }
        guard !item.active, item.id != current?.id,
              try store.list().first(where: \.active) == current else { throw AccountFailure.changed }
        try await beforeCommit()
        // Check again under the Codex writer lock after the desktop client exits.
        try store.activate(item, current: current)
    }

    public static func isTemporary(_ error: Error) -> Bool {
        guard let failure = error as? AccountFailure else { return false }
        return failure == .offline || failure == .limited
    }

    public static func message(for error: Error) -> String {
        (error as? AccountFailure)?.rawValue ?? "无法访问本机账号文件，请检查目录和权限。"
    }
}

// Keep the CLI's browser flow in a fresh home. Never parse or log OAuth output.
@MainActor
public final class CodexBrowserLogin {
    private var process: Process?
    private var timeout: Task<Void, Never>?
    public init() {}

    public func start(accounts: CodexAccounts, replacing item: CodexAccount?,
                      completion: @escaping @MainActor (Result<Void, Error>) -> Void) throws {
        guard process == nil else { throw AccountFailure.busy }
        let paths = ["/opt/homebrew/bin/codex", "/usr/local/bin/codex",
                     "/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex",
                     "/Applications/Codex.app/Contents/Resources/codex"]
        guard let path = paths.first(where: FileManager.default.isExecutableFile(atPath:)) else { throw AccountFailure.cli }
        let directory = try accounts.store.loginDirectory()
        let cli = Process()
        cli.executableURL = URL(fileURLWithPath: path)
        cli.currentDirectoryURL = directory
        cli.arguments = ["login", "-c", "cli_auth_credentials_store=\"file\""]
        var env = ProcessInfo.processInfo.environment
        env["CODEX_HOME"] = directory.path
        for name in ["OPENAI_API_KEY", "CODEX_API_KEY", "CODEX_ACCESS_TOKEN"] { env.removeValue(forKey: name) }
        cli.environment = env
        cli.standardInput = FileHandle.nullDevice
        cli.standardOutput = FileHandle.nullDevice
        cli.standardError = FileHandle.nullDevice
        cli.terminationHandler = { [weak self] finished in
            Task { @MainActor in
                defer { try? FileManager.default.removeItem(at: directory) }
                guard let self, self.process === finished else { return }
                self.process = nil
                self.timeout?.cancel()
                self.timeout = nil
                completion(Result {
                    guard finished.terminationStatus == 0 else { throw AccountFailure.login }
                    try accounts.store.importLogin(from: directory, replacing: item)
                })
            }
        }
        do { try cli.run() } catch {
            try? FileManager.default.removeItem(at: directory)
            throw AccountFailure.cli
        }
        process = cli
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(300)) } catch { return }
            self?.cancel()
        }
    }

    public func cancel() {
        if let process, process.isRunning { process.terminate() }
    }
}
