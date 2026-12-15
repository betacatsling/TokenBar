import Foundation
import Combine
import OSLog
import SwiftUI
import WidgetKit
import TokenBarCore

/// Owns the scan loop and publishes the snapshot the popover renders.
@MainActor
public final class AppModel: ObservableObject {
    @Published public private(set) var snapshot: UsageSnapshot = .empty
    @Published public private(set) var isScanning = false
    @Published public var range: TimeRange

    public let settings: TokenBarCore.Settings
    private let aggregator: Aggregator
    private let codexPanel: CodexPanelModel?
    private var timer: AnyCancellable?
    private var wakeObserver: AnyCancellable?
    private var pendingForce: Bool?
    private var clearOnNextScan = false
    private var settingsObserver: AnyCancellable?
    private var menuBarTitleObserver: AnyCancellable?
    private var localBuckets: [UsageBucket] = []
    private var remoteBuckets: [UsageBucket] = []
    private var lastScanInputs: ScanInputs
    private var activeRefreshInterval: TimeInterval = 0
    private var publishedWidgetDays: [DayStack]?
    private var publishedWidgetHours: [DayStack]?
    private var widgetReloadPending = false
    private var lastWidgetReload: Date?
    private static let widgetLog = Logger(subsystem: "local.tokenbar", category: "DesktopWidget")

    public init(settings: TokenBarCore.Settings = TokenBarCore.Settings(), autoScan: Bool = true, aggregator: Aggregator? = nil) {
        self.settings = settings
        self.codexPanel = autoScan ? .shared : nil
        self.range = settings.defaultRange
        self.lastScanInputs = ScanInputs(
            host: settings.remoteHost,
            ttl: settings.remoteTTL,
            remoteEnabled: settings.remoteEnabled,
            includeSidechain: settings.includeSidechain
        )
        self.aggregator = aggregator ?? Aggregator(
            remote: RemoteCollector(host: settings.remoteHost, ttl: settings.remoteTTL)
        )
        startTimer()
        wakeObserver = NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.automaticRefresh() }
        observeSettings()
        if autoScan {
            automaticRefresh()
        }
    }

    // Reuse the normal scan clock and wake notifications. Opening the panel is read-only.
    private func automaticRefresh() {
        codexPanel?.refreshIfNeeded()
        refresh(forceRemote: false)
    }

    private func observeSettings() {
        settingsObserver = settings.objectWillChange
            .debounce(for: .milliseconds(400), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                self?.handleSettingsChanged()
            }
        menuBarTitleObserver = settings.$showCountInMenuBar
            .dropFirst()
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
    }

    internal func handleSettingsChanged() {
        let desiredInterval = max(15, settings.refreshInterval)
        if desiredInterval != activeRefreshInterval {
            startTimer()
        }
        let scanRelevant = ScanInputs(
            host: settings.remoteHost,
            ttl: settings.remoteTTL,
            remoteEnabled: settings.remoteEnabled,
            includeSidechain: settings.includeSidechain
        )
        guard scanRelevant != lastScanInputs else { return }
        lastScanInputs = scanRelevant
        let hostChanged = aggregator.remote.host != scanRelevant.host
        aggregator.remote.reconfigure(host: scanRelevant.host, ttl: scanRelevant.ttl)
        if hostChanged || !scanRelevant.remoteEnabled {
            remoteBuckets = scanRelevant.remoteEnabled
                ? aggregator.remote.lastKnownBuckets : []
            rebuild(duration: snapshot.scanDuration)
        }
        refresh(forceRemote: true)
    }

    private struct ScanInputs: Equatable {
        var host: String
        var ttl: TimeInterval
        var remoteEnabled: Bool
        var includeSidechain: Bool
    }

    private func startTimer() {
        let interval = max(15, settings.refreshInterval)
        activeRefreshInterval = interval
        timer = Timer.publish(every: interval, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in
                self?.automaticRefresh()
            }
    }

    /// Rescan. `forceRemote` bypasses the server-side TTL cache.
    public func refresh(forceRemote: Bool = true) {
        if isScanning {
            pendingForce = (pendingForce ?? false) || forceRemote
            return
        }
        isScanning = true

        let clear = clearOnNextScan
        clearOnNextScan = false
        let host = settings.remoteHost
        let includeSidechain = settings.includeSidechain
        let remoteEnabled = settings.remoteEnabled
        let aggregator = self.aggregator

        Task.detached(priority: .utility) { [weak self] in
            let (buckets, duration, remote) = autoreleasepool { () -> ([UsageBucket], TimeInterval, [UsageBucket]) in
                if clear { aggregator.clearCache() }
                let (b, d) = aggregator.scanLocal(includeSidechain: includeSidechain)
                let r = remoteEnabled ? aggregator.scanRemoteIfNeeded(force: forceRemote) : []
                return (b, d, r)
            }

            await MainActor.run { [weak self] in
                guard let self else { return }
                if self.settings.remoteHost == host && self.settings.remoteEnabled == remoteEnabled
                    && self.settings.includeSidechain == includeSidechain && !self.clearOnNextScan {
                    self.localBuckets = buckets
                    self.remoteBuckets = remote
                    self.rebuild(duration: duration)
                    self.publishWidgetSnapshot()
                }
                self.isScanning = false
                if let force = self.pendingForce {
                    self.pendingForce = nil
                    self.refresh(forceRemote: force)
                }
            }
        }
    }

    private func rebuild(duration: TimeInterval) {
        snapshot = aggregator.snapshot(
            range: range,
            includeSidechain: settings.includeSidechain,
            localBuckets: localBuckets,
            remoteBuckets: remoteBuckets,
            duration: duration,
            remoteEnabled: settings.remoteEnabled
        )
    }

    private func publishWidgetSnapshot() {
        guard #available(macOS 14.0, *),
              let plugins = Bundle.main.builtInPlugInsURL,
              FileManager.default.fileExists(atPath: plugins.appendingPathComponent("TokenBarWidget.appex").path)
        else { return }

        let update = WidgetUsageSnapshot(
            scannedAt: snapshot.scannedAt,
            days: snapshot.dailyStacks(days: WidgetUsageSnapshot.dayCount),
            hours: snapshot.hourlyStacks(hours: WidgetUsageSnapshot.hourCount)
        )
        if publishedWidgetDays != update.days || publishedWidgetHours != update.hours {
            do {
                try update.save()
                publishedWidgetDays = update.days
                publishedWidgetHours = update.hours
                widgetReloadPending = true
            } catch {
                Self.widgetLog.error("Unable to write widget totals: \(error.localizedDescription, privacy: .public)")
                return
            }
        }
        if widgetReloadPending, lastWidgetReload.map({ update.scannedAt.timeIntervalSince($0)
            >= WidgetUsageSnapshot.reloadInterval }) ?? true {
            WidgetCenter.shared.reloadTimelines(ofKind: WidgetUsageSnapshot.kind)
            lastWidgetReload = update.scannedAt
            widgetReloadPending = false
        }
    }

    public func setRange(_ newRange: TimeRange) {
        guard range != newRange else { return }
        range = newRange
        settings.defaultRange = newRange
        snapshot.range = newRange
    }

    public func clearCacheAndRescan() {
        clearOnNextScan = true
        refresh(forceRemote: true)
    }

    public func flushCache() {
        aggregator.flushCache()
    }

    /// Text for the menu bar button (rolling 24-hour total).
    public var menuBarTitle: String? {
        guard settings.showCountInMenuBar else { return nil }
        let total = snapshot.rolling24HourTokens
        guard total > 0 else { return nil }
        return Fmt.compact(total)
    }

    /// Synchronous one-shot scan used by the `--render` CLI harness.
    public func scanBlocking(includeRemote: Bool = true) {
        let (buckets, duration) = aggregator.scanLocal(includeSidechain: settings.includeSidechain)
        localBuckets = buckets
        remoteBuckets = includeRemote && settings.remoteEnabled ? aggregator.scanRemoteIfNeeded(force: true) : []
        rebuild(duration: duration)
    }
}
