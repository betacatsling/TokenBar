import SwiftUI
import AppKit
import TokenBarCore
import TokenBarAppUI

enum PopoverOpener {
    static let notificationName = Notification.Name("com.local.tokenbar.openPopover")
    private static var observerInstalled = false

    static func installListener() {
        guard !observerInstalled else { return }
        observerInstalled = true
        DistributedNotificationCenter.default().addObserver(
            forName: notificationName,
            object: nil,
            queue: .main
        ) { _ in
            DispatchQueue.main.async {
                clickStatusBarButton()
            }
        }
    }

    private static func findButton(in view: NSView?) -> NSButton? {
        guard let view else { return nil }
        if let btn = view as? NSButton {
            return btn
        }
        for sub in view.subviews {
            if let found = findButton(in: sub) {
                return found
            }
        }
        return nil
    }

    static func clickStatusBarButton() {
        NSApplication.shared.activate(ignoringOtherApps: true)
        for window in NSApplication.shared.windows {
            let className = String(describing: type(of: window))
            guard className.contains("StatusBar") else { continue }
            if let btn = findButton(in: window.contentView) ?? findButton(in: window.contentView?.superview),
               let action = btn.action {
                _ = NSApp.sendAction(action, to: btn.target, from: btn)
                return
            }
            // macOS 26/27 MenuBarExtra uses NSSceneStatusItem (button.action == nil).
            // Guard with `responds(to:)` instead of unsafe KVC `value(forKey:)`, which
            // throws an uncatchable NSUndefinedKeyException if Apple renames the property.
            let statusItemSel = Selector(("statusItem"))
            let expandSel = Selector(("_requestExpandedInterfaceSession"))
            if window.responds(to: statusItemSel),
               let item = window.perform(statusItemSel)?.takeUnretainedValue(),
               item.responds(to: expandSel) {
                _ = item.perform(expandSel)
                return
            }
            if let btn = findButton(in: window.contentView) ?? findButton(in: window.contentView?.superview) {
                btn.performClick(nil)
                return
            }
        }
    }

    static func triggerFromCLI() {
        let running = NSWorkspace.shared.runningApplications.contains {
            $0.processIdentifier != ProcessInfo.processInfo.processIdentifier && $0.bundleIdentifier == "local.tokenbar"
        }
        if !running {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            proc.arguments = ["-a", "/Applications/TokenBar.app", WidgetUsageSnapshot.detailURL.absoluteString]
            guard (try? proc.run()) != nil else { return }
            proc.waitUntilExit()
            return
        }
        DistributedNotificationCenter.default().postNotificationName(
            notificationName,
            object: nil,
            userInfo: nil,
            deliverImmediately: true
        )
    }
}

final class TokenBarAppDelegate: NSObject, NSApplicationDelegate {
    var onWillTerminate: (() -> Void)?

    func application(_ application: NSApplication, open urls: [URL]) {
        guard urls.contains(WidgetUsageSnapshot.detailURL) else { return }
        DispatchQueue.main.async {
            PopoverOpener.clickStatusBarButton()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        onWillTerminate?()
    }
}

/// Production macOS menu bar application entry point.
///
/// Only ships production CLI entry points (`--open-popover` and `--dump-json`)
/// required by Raycast and local integrations; developer verification and render
/// diagnostics live in the separate `tokenbar-cli` target, and all tests live in
/// `Tests/TokenBarTests/`.
@main
struct TokenBarApp: App {
    @NSApplicationDelegateAdaptor(TokenBarAppDelegate.self) private var appDelegate
    @StateObject private var model: AppModel

    init() {
        if CommandLine.arguments.contains("--open-popover") {
            PopoverOpener.triggerFromCLI()
            exit(0)
        }
        if CommandLine.arguments.contains("--dump-json") {
            DumpJSON.run()
            exit(0)
        }
        PopoverOpener.installListener()
        let appModel = AppModel()
        _model = StateObject(wrappedValue: appModel)
        appDelegate.onWillTerminate = { [weak appModel] in
            appModel?.flushCache()
        }
    }

    var body: some Scene {
        MenuBarExtra {
            PopoverView(model: model)
        } label: {
            let title = model.menuBarTitle
            if let title {
                Text(title)
            } else {
                Image(systemName: "chart.bar.fill")
            }
        }
        .menuBarExtraStyle(.window)
    }
}
