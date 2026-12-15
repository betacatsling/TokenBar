import Foundation
import Testing
@testable import TokenBarCore
@testable import TokenBarAppUI

@Suite("Codex accounts")
struct CodexAccountTests {
    private func auth(_ workspace: String, user: String = "u", token: String = "example") throws -> Data {
        let payload: [String: Any] = [
            "email": "test@example.invalid",
            "https://api.openai.com/auth": ["chatgpt_account_id": workspace, "chatgpt_user_id": user]
        ]
        let body = try JSONSerialization.data(withJSONObject: payload).base64EncodedString()
            .replacingOccurrences(of: "=", with: "")
        return try JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "OPENAI_API_KEY": NSNull(),
            "tokens": ["account_id": workspace, "id_token": "test.\(body).test",
                       "access_token": token, "refresh_token": "mock", "login_owner_id": "mock"]
        ])
    }

    private func seed(_ data: Data, _ dir: URL) throws {
        let file = dir.appendingPathComponent("auth.json")
        try data.write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    private func fixture(_ run: (CodexAccountStore, URL, URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = CodexAccountStore(home: root, vault: root.appendingPathComponent("vault"))
        let login = try store.loginDirectory()
        try seed(auth("a"), root)
        try seed(auth("b"), login)
        try run(store, root.appendingPathComponent("auth.json"), login)
    }

    @Test @MainActor func silentQuotaRefresh() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = CodexAccountStore(home: root, vault: root.appendingPathComponent("vault"))
        let login = try store.loginDirectory()
        try seed(auth("a"), root)
        try seed(auth("b"), login)
        try store.importLogin(from: login, replacing: nil)
        var now = Date()
        var calls = [String: Int]()
        var failure: AccountFailure?
        let model = CodexPanelModel(service: CodexAccounts(store: store), now: { now }) { account in
            let credential = try store.credential(for: account)
            let key = credential.workspace
            calls[key, default: 0] += 1
            if let failure { throw failure }
            let reset = key == "a" ? 120 : 3600
            let json = #"{"account_id":"\#(key)","user_id":"u","rate_limit":{"primary_window":{"limit_window_seconds":18000,"used_percent":20,"reset_after_seconds":\#(reset)}}}"#
            return try CodexQuota(data: Data(json.utf8), credential: credential, now: now)
        }
        for _ in 0..<5 { model.refreshIfNeeded() }
        await model.waitForRefresh()
        #expect(calls == ["a": 1, "b": 1])
        let current = try #require(model.accounts.first)
        let other = try #require(model.accounts.last)
        now.addTimeInterval(90)
        model.refreshIfNeeded()
        await model.waitForRefresh()
        #expect(calls == ["a": 1, "b": 1])
        now.addTimeInterval(31)
        model.refreshIfNeeded()
        #expect(model.results[current.id] == nil)
        await model.waitForRefresh()
        #expect(calls == ["a": 2, "b": 1])
        now.addTimeInterval(180)
        let old = try model.results[other.id]?.get().checkedAt
        model.refreshIfNeeded()
        model.refreshIfNeeded()
        #expect(!model.busy)
        #expect(try model.results[other.id]?.get().checkedAt == old)
        await model.waitForRefresh()
        #expect(calls == ["a": 3, "b": 2])
        #expect(try model.results[other.id]?.get().checkedAt == now)
        let lastSuccess = now
        now.addTimeInterval(301)
        failure = .offline
        model.refreshIfNeeded()
        #expect(!model.busy)
        await model.waitForRefresh()
        #expect(model.stale.contains(other.id))
        #expect(try model.results[other.id]?.get().checkedAt == lastSuccess)
        model.refreshIfNeeded()
        await model.waitForRefresh()
        #expect(calls == ["a": 4, "b": 3])
        now.addTimeInterval(61)
        failure = .expired
        model.refreshIfNeeded()
        await model.waitForRefresh()
        #expect(model.stale.isEmpty)
        #expect(throws: AccountFailure.expired) { _ = try model.results[other.id]?.get() }
        failure = nil
        try seed(auth("a", token: "renewed"), root)
        model.refreshIfNeeded()
        await model.waitForRefresh()
        #expect(calls == ["a": 6, "b": 4])
        now.addTimeInterval(301)
        model.refreshIfNeeded()
        model.remove(other)
        await model.waitForRefresh()
        #expect(!model.busy)
        #expect(model.results[other.id] == nil)
        #expect(model.accounts.count == 1)
    }

    @MainActor private final class Desktop: CodexDesktopClient {
        enum Mode: CaseIterable { case normal, stopped, declined, conflict, launchFailed }
        let mode: Mode
        let store: CodexAccountStore
        var events: [String] = []
        var lock: FileHandle?

        init(_ mode: Mode, store: CodexAccountStore) {
            self.mode = mode
            self.store = store
        }

        func quitIfRunning() async throws -> Bool {
            events.append("quit")
            if mode == .declined { throw DesktopSwitchError.stillRunning }
            if mode == .conflict {
                let file = try FileHandle(forWritingTo: store.home.appendingPathComponent("auth.lock"))
                lock = file
                #expect(flock(file.fileDescriptor, LOCK_EX | LOCK_NB) == 0)
            }
            return mode != .stopped
        }

        func open() async throws {
            events.append("open")
            if mode == .launchFailed { throw DesktopSwitchError.reopen }
        }
    }

    @Test @MainActor func desktopSwitchOrderAndRecovery() async throws {
        for mode in Desktop.Mode.allCases {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let store = CodexAccountStore(home: root, vault: root.appendingPathComponent("vault"))
            let login = try store.loginDirectory()
            try seed(auth("a"), root)
            try seed(auth("b"), login)
            try store.importLogin(from: login, replacing: nil)
            let accounts = try store.list()
            let target = try #require(accounts.last)
            let body = #"{"account_id":"b","user_id":"u","rate_limit":null}"#
            // Keep the simulated check inside the reuse window, away from its clock boundary.
            let verified = try CodexQuota(data: Data(body.utf8), credential: store.credential(for: target),
                                          now: Date().addingTimeInterval(-5))
            let client = Desktop(mode, store: store)
            defer { try? client.lock?.close() }
            do {
                try await CodexDesktopSwitch.run(target, current: accounts.first, quota: verified,
                                                 service: CodexAccounts(store: store), client: client)
                #expect(mode == .normal || mode == .stopped)
            } catch let error as DesktopSwitchError {
                #expect((mode == .declined && error == .stillRunning) || (mode == .launchFailed && error == .reopen))
            } catch let error as AccountFailure {
                #expect(mode == .conflict && error == .busy, "mode \(mode), failure \(error)")
            }
            let final = try store.list()
            #expect(client.events == (mode == .declined ? ["quit"] : ["quit", "open"]))
            #expect(final.count == 2)
            if mode == .declined || mode == .conflict {
                #expect(final == accounts)
            } else {
                #expect(final.first?.id == target.id)
            }
        }
    }

    @Test func roundTripSameEmailAndPermissions() throws {
        try fixture { store, file, login in
            let original = try Data(contentsOf: file)
            let incoming = try Data(contentsOf: login.appendingPathComponent("auth.json"))
            try store.importLogin(from: login, replacing: nil)
            #expect(try Data(contentsOf: file) == original)
            let before = try store.list()
            #expect(before.count == 2)
            let a = try #require(before.first)
            let b = try #require(before.last)
            #expect(a.email == b.email && a.id != b.id)
            try store.activate(b, current: a)
            #expect(try Data(contentsOf: file) == incoming)
            let after = try store.list()
            #expect(after.first?.id == b.id)
            for entry in after {
                let url = entry.active ? file : store.vault.appendingPathComponent(entry.id + ".json")
                let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
                #expect(attrs[.posixPermissions] as? Int == 0o600)
            }
            let old = try #require(after.last)
            try store.activate(old, current: after.first)
            #expect(try Data(contentsOf: file) == original)
            try store.remove(b)
            #expect(try store.list() == [a])
            #expect(throws: AccountFailure.changed) { try store.remove(a) }
        }
    }

    @Test func staleSelectionAndReauthentication() throws {
        try fixture { store, file, login in
            try store.importLogin(from: login, replacing: nil)
            let accounts = try store.list()
            let item = try #require(accounts.last)
            try seed(auth("c"), login)
            #expect(throws: AccountFailure.changed) { try store.importLogin(from: login, replacing: item) }
            try seed(auth("b", token: "updated"), login)
            try store.importLogin(from: login, replacing: item)
            #expect(throws: AccountFailure.changed) { try store.activate(item, current: accounts.first) }
            let updated = try #require(store.list().last)
            let external = try auth("a", token: "external")
            try seed(external, store.home)
            #expect(throws: AccountFailure.changed) { try store.activate(updated, current: accounts.first) }
            #expect(try Data(contentsOf: file) == external)
        }
    }

    @Test func unsafeAuthAndStorageMode() throws {
        try fixture { store, file, login in
            try seed(auth("a"), login)
            #expect(throws: AccountFailure.duplicate) { try store.importLogin(from: login, replacing: nil) }
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
            #expect(throws: AccountFailure.unsafe) { _ = try store.list() }
            try FileManager.default.removeItem(at: file)
            try FileManager.default.createSymbolicLink(at: file, withDestinationURL: login.appendingPathComponent("auth.json"))
            #expect(throws: AccountFailure.unsafe) { _ = try store.list() }
            try "cli_auth_credentials_store = \"keyring\"".write(to: store.home.appendingPathComponent("config.toml"), atomically: true, encoding: .utf8)
            #expect(throws: AccountFailure.unsupported) { _ = try store.list() }
        }
    }

    @Test func concurrentWriter() throws {
        try fixture { store, file, login in
            try store.importLogin(from: login, replacing: nil)
            let accounts = try store.list()
            let item = try #require(accounts.last)
            let lock = try FileHandle(forWritingTo: store.home.appendingPathComponent("auth.lock"))
            defer { try? lock.close() }
            #expect(flock(lock.fileDescriptor, LOCK_EX | LOCK_NB) == 0)
            #expect(throws: AccountFailure.busy) { try store.activate(item, current: accounts.first) }
            #expect(try store.list() == accounts)
        }
    }

    @Test func quotaWindowsAndIdentity() throws {
        let identity = try CodexCredential(auth("a"), active: true)
        let weekly = #"{"used_percent":26,"limit_window_seconds":604800,"reset_at":1893456000}"#
        let short = #"{"used_percent":100,"limit_window_seconds":18000,"reset_after_seconds":60}"#
        func quota(_ secondary: String, user: String = "u") throws -> CodexQuota {
            let body = #"{"account_id":"a","user_id":"\#(user)","rate_limit":{"primary_window":\#(weekly),"secondary_window":\#(secondary)}}"#
            return try CodexQuota(data: Data(body.utf8), credential: identity)
        }
        let one = try quota("null")
        #expect(one.windows.map(\.title) == ["每周"])
        #expect(one.windows.map(\.remaining) == [74])
        let both = try quota(short)
        #expect(both.windows.map(\.title) == ["5 小时", "每周"])
        #expect(both.windows.map(\.remaining) == [0, 74])
        #expect(both.windows.first?.reset == both.checkedAt.addingTimeInterval(60))
        #expect(throws: AccountFailure.mismatched) { _ = try quota(short, user: "other") }
        #expect(throws: AccountFailure.expired) { try CodexAccounts.validateStatus(401) }
        #expect(throws: AccountFailure.limited) { try CodexAccounts.validateStatus(429) }
        #expect(throws: AccountFailure.offline) { try CodexAccounts.validateStatus(302) }
    }
}
