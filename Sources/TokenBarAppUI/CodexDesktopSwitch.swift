import AppKit
import TokenBarCore

enum DesktopSwitchError: String, Error {
    case missing = "找不到 ChatGPT 应用。"
    case ambiguous = "有多个 ChatGPT 实例，请先退出。"
    case stillRunning = "ChatGPT 未退出，账号未切换。"
    case reopen = "已切换，请手动打开 ChatGPT。"
    case restore = "切换失败，请手动打开 ChatGPT。"
}

@MainActor
protocol CodexDesktopClient {
    func quitIfRunning() async throws -> Bool
    func open() async throws
}

@MainActor
struct ChatGPTClient: CodexDesktopClient {
    let id: String
    let url: URL

    init(id: String = "com.openai.codex", url: URL = URL(fileURLWithPath: "/Applications/ChatGPT.app")) {
        self.id = id
        self.url = url
    }

    private var instances: [NSRunningApplication] {
        NSRunningApplication.runningApplications(withBundleIdentifier: id).filter { !$0.isTerminated }
    }

    private func matches(_ app: NSRunningApplication) -> Bool {
        app.bundleIdentifier == id && app.bundleURL?.resolvingSymlinksInPath().path == url.resolvingSymlinksInPath().path
    }

    func quitIfRunning() async throws -> Bool {
        guard Bundle(url: url)?.bundleIdentifier == id else { throw DesktopSwitchError.missing }
        let running = instances
        guard let app = running.first else { return false }
        guard running.count == 1, matches(app) else { throw DesktopSwitchError.ambiguous }
        guard app.terminate() || app.isTerminated else { throw DesktopSwitchError.stillRunning }
        let deadline = ContinuousClock.now + .seconds(12)
        while !app.isTerminated && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        guard app.isTerminated, instances.isEmpty else { throw DesktopSwitchError.stillRunning }
        return true
    }

    func open() async throws {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        let app = try await NSWorkspace.shared.openApplication(at: url, configuration: config)
        guard matches(app), !app.isTerminated else { throw DesktopSwitchError.reopen }
    }
}

@MainActor
enum CodexDesktopSwitch {
    static func run(_ item: CodexAccount, current: CodexAccount?, quota: CodexQuota?,
                    service: CodexAccounts, client: any CodexDesktopClient) async throws {
        var closed = false
        do {
            try await service.activate(item, current: current, verifiedBy: quota) {
                closed = try await client.quitIfRunning()
            }
        } catch {
            if closed {
                do { try await client.open() }
                catch { throw DesktopSwitchError.restore }
            }
            throw error
        }
        // Credentials have committed. Never overwrite a new login just because Launch Services failed.
        do { try await client.open() }
        catch { throw DesktopSwitchError.reopen }
    }
}
