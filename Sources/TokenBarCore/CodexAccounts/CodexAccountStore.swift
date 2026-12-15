import Foundation
import CryptoKit
import Darwin

// Only this non-secret projection leaves the account service for the UI.
public struct CodexAccount: Identifiable, Sendable, Equatable {
    public let id: String
    public let email: String
    public let plan: String
    public let active: Bool
    let revision: Data

    public var label: String { "\(email) · \(id.prefix(6))" }
}

enum AccountFailure: String, LocalizedError {
    case invalid = "无法识别 Codex 登录文件。请检查 ChatGPT 登录状态。"
    case unsupported = "仅支持文件模式的 ChatGPT 登录，未更改现有凭据。"
    case changed = "账号或登录状态有变化，请刷新后重试。"
    case conflict = "已有同一账号的另一份凭据，未覆盖。请检查本机登录。"
    case unsafe = "账号目录或文件权限异常，已停止操作。"
    case busy = "Codex 正在更新登录，请稍后重试。"
    case duplicate = "这是当前账号。请在浏览器里选择另一个账号。"
    case login = "未完成登录，请重试并在浏览器中确认账号。"
    case cli = "找不到本机 Codex CLI。"
    case expired = "登录已失效，请重新登录。"
    case limited = "查询过于频繁，请稍后重试。"
    case offline = "暂时无法读取额度，请检查网络后重试。"
    case mismatched = "额度与所选账号不匹配，请重新登录。"
    case unknown = "服务端没有返回可识别的额度。"
    var errorDescription: String? { rawValue }
}

struct CodexCredential {
    let account: CodexAccount
    let bytes: Data
    let workspace: String
    let user: String
    let accessToken: String

    init(_ bytes: Data, active: Bool) throws {
        guard let doc = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              doc["auth_mode"] as? String == "chatgpt",
              doc["OPENAI_API_KEY"] as? String == nil,
              let tokens = doc["tokens"] as? [String: Any] else { throw AccountFailure.unsupported }
        guard let access = tokens["access_token"] as? String, !access.isEmpty,
              let refresh = tokens["refresh_token"] as? String, !refresh.isEmpty,
              let workspace = tokens["account_id"] as? String, !workspace.isEmpty,
              let jwt = tokens["id_token"] as? String else { throw AccountFailure.invalid }
        // JWT claims are labels only. Check identity against the usage server before switching.
        let parts = jwt.components(separatedBy: ".")
        guard parts.count == 3 else { throw AccountFailure.invalid }
        var encoded = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        encoded += String(repeating: "=", count: (4 - encoded.count % 4) % 4)
        guard let data = Data(base64Encoded: encoded),
              let claims = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let email = claims["email"] as? String, !email.isEmpty,
              let auth = claims["https://api.openai.com/auth"] as? [String: Any],
              auth["chatgpt_account_id"] as? String == workspace,
              let user = (auth["chatgpt_user_id"] ?? auth["user_id"]) as? String, !user.isEmpty
        else { throw AccountFailure.invalid }
        let id = SHA256.hash(data: Data("\(user)\u{0}\(workspace)".utf8)).map { String(format: "%02x", $0) }.joined()
        self.account = CodexAccount(id: id, email: email, plan: auth["chatgpt_plan_type"] as? String ?? "",
                                    active: active, revision: Data(SHA256.hash(data: bytes)))
        self.bytes = bytes
        self.workspace = workspace
        self.user = user
        self.accessToken = access
    }
}

struct CodexAccountStore: Sendable {
    let home: URL
    let vault: URL
    private var fm: FileManager { .default }
    private var live: URL { home.appendingPathComponent("auth.json") }
    private func saved(_ id: String) -> URL { vault.appendingPathComponent(id + ".json") }

    init(home: URL? = nil, vault: URL? = nil) {
        let fm = FileManager.default
        let env = ProcessInfo.processInfo.environment
        let base = env["CODEX_HOME"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
        self.home = home ?? base ?? fm.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
        self.vault = vault ?? fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("TokenBar/CodexAccounts")
    }

    private func checkMode() throws {
        let config = home.appendingPathComponent("config.toml")
        guard fm.fileExists(atPath: config.path) else { return }
        let text = try String(contentsOf: config, encoding: .utf8)
        for line in text.components(separatedBy: .newlines) {
            let key = line.prefix { $0 != "#" }.filter { !$0.isWhitespace }
            if key.hasPrefix("cli_auth_credentials_store="),
               !["cli_auth_credentials_store=\"file\"", "cli_auth_credentials_store='file'"].contains(key) {
                throw AccountFailure.unsupported
            }
        }
    }

    private func checkVault(create: Bool) throws -> Bool {
        if !fm.fileExists(atPath: vault.path) {
            guard create else { return false }
            try fm.createDirectory(at: vault, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        var info = stat()
        guard lstat(vault.path, &info) == 0, info.st_uid == getuid(),
              info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o077 == 0 else { throw AccountFailure.unsafe }
        return true
    }

    private func read(_ url: URL, active: Bool = false) throws -> CodexCredential? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 && errno == ENOENT { return nil }
        guard fd >= 0 else { throw AccountFailure.unsafe }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_nlink == 1,
              info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o077 == 0,
              info.st_size <= 1_048_576 else { throw AccountFailure.unsafe }
        return try CodexCredential(handle.readToEnd() ?? Data(), active: active)
    }

    func list() throws -> [CodexAccount] {
        try checkMode()
        let current = try read(live, active: true)?.account
        var accounts = [current].compactMap { $0 }
        if try checkVault(create: false) {
            for file in try fm.contentsOfDirectory(at: vault, includingPropertiesForKeys: nil)
                where file.pathExtension == "json" && file.lastPathComponent.count == 69 {
                guard let item = try read(file)?.account, file.lastPathComponent == item.id + ".json"
                else { throw AccountFailure.changed }
                if item.id == current?.id {
                    guard item.revision == current?.revision else { throw AccountFailure.conflict }
                    continue
                }
                accounts.append(item)
            }
        }
        return accounts.sorted { $0.active != $1.active ? $0.active : $0.label < $1.label }
    }

    func credential(for item: CodexAccount) throws -> CodexCredential {
        try checkMode()
        if !item.active { _ = try checkVault(create: false) }
        guard let found = try read(item.active ? live : saved(item.id), active: item.active),
              found.account == item else { throw AccountFailure.changed }
        return found
    }

    // Coordinate with Codex's file storage writer and re-read the exact revisions the user saw.
    private func locked<T>(_ body: () throws -> T) throws -> T {
        try checkMode()
        _ = try checkVault(create: true)
        try fm.createDirectory(at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let fd = open(home.appendingPathComponent("auth.lock").path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw AccountFailure.unsafe }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw AccountFailure.busy }
        return try body()
    }

    private func write(_ credential: CodexCredential) throws {
        let temp = vault.appendingPathComponent(UUID().uuidString + ".tmp")
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw AccountFailure.unsafe }
        defer { _ = unlink(temp.path) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try handle.write(contentsOf: credential.bytes)
        try handle.synchronize()
        try handle.close()
        guard try read(temp)?.bytes == credential.bytes,
              rename(temp.path, saved(credential.account.id).path) == 0 else { throw AccountFailure.unsafe }
    }

    func loginDirectory() throws -> URL {
        _ = try checkVault(create: true)
        let url = vault.appendingPathComponent("login-" + UUID().uuidString)
        try fm.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return url
    }

    func importLogin(from directory: URL, replacing expected: CodexAccount?) throws {
        try locked {
            guard let incoming = try read(directory.appendingPathComponent("auth.json")) else { throw AccountFailure.login }
            let id = incoming.account.id
            guard try read(live)?.account.id != id else { throw AccountFailure.duplicate }
            guard expected?.id == nil || expected?.id == id,
                  try read(saved(id))?.account == expected else { throw AccountFailure.changed }
            try write(incoming)
        }
    }

    func remove(_ item: CodexAccount) throws {
        try locked {
            guard !item.active, try read(live)?.account.id != item.id else { throw AccountFailure.changed }
            _ = try credential(for: item)
            try fm.removeItem(at: saved(item.id))
        }
    }

    func activate(_ item: CodexAccount, current: CodexAccount?) throws {
        try locked {
            guard !item.active, current?.id != item.id else { throw AccountFailure.changed }
            _ = try credential(for: item)
            let old = try read(live, active: true)
            guard old?.account == current else { throw AccountFailure.changed }
            if let old {
                if let backup = try read(saved(old.account.id)) {
                    guard backup.bytes == old.bytes else { throw AccountFailure.conflict }
                } else {
                    try write(old)
                }
            }
            guard try read(live, active: true)?.account == current,
                  try read(saved(item.id))?.account == item else { throw AccountFailure.changed }
            // A single rename publishes the new login without leaving a stale second copy in the vault.
            guard rename(saved(item.id).path, live.path) == 0 else { throw AccountFailure.unsafe }
        }
    }
}
