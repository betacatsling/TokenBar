import Foundation
import Combine

public final class Settings: ObservableObject {
    private enum Key {
        static let refreshInterval = "refreshInterval"
        static let showCountInMenuBar = "showCountInMenuBar"
        static let includeSidechain = "includeSidechain"
        static let remoteEnabled = "remoteEnabled"
        static let remoteHost = "remoteHost"
        static let remoteHosts = "remoteHosts"
        static let remoteTTL = "remoteTTL"
        static let defaultRange = "defaultRange"
    }

    private struct DiskSettings: Codable {
        var refreshInterval: TimeInterval?
        var showCountInMenuBar: Bool?
        var includeSidechain: Bool?
        var remoteEnabled: Bool?
        var remoteHost: String?
        var remoteHosts: [String]?
        var remoteTTL: TimeInterval?
        var defaultRange: String?
    }

    public static var fileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("TokenBar/settings.json")
    }

    private let defaults: UserDefaults
    private let persistToDisk: Bool

    @Published public var refreshInterval: TimeInterval {
        didSet { defaults.set(refreshInterval, forKey: Key.refreshInterval); saveToDisk() }
    }

    @Published public var showCountInMenuBar: Bool {
        didSet { defaults.set(showCountInMenuBar, forKey: Key.showCountInMenuBar); saveToDisk() }
    }

    @Published public var includeSidechain: Bool {
        didSet { defaults.set(includeSidechain, forKey: Key.includeSidechain); saveToDisk() }
    }

    @Published public private(set) var machines: RemoteMachines {
        didSet {
            defaults.set(machines.hosts, forKey: Key.remoteHosts)
            defaults.set(machines.selected, forKey: Key.remoteHost)
            defaults.set(machines.enabled, forKey: Key.remoteEnabled)
            saveToDisk()
        }
    }

    public var remoteHost: String { machines.selected }
    public var remoteEnabled: Bool {
        get { machines.enabled }
        set { machines.setEnabled(newValue) }
    }

    public func selectRemote(_ host: String, enabled: Bool = true) {
        machines.select(host, enabled: enabled)
    }

    public func removeRemote(_ host: String) {
        machines.remove(host)
    }

    @Published public var remoteTTL: TimeInterval {
        didSet { defaults.set(remoteTTL, forKey: Key.remoteTTL); saveToDisk() }
    }

    @Published public var defaultRange: TimeRange {
        didSet { defaults.set(defaultRange.rawValue, forKey: Key.defaultRange); saveToDisk() }
    }

    public init(defaults: UserDefaults = .standard, persistToDisk: Bool = true) {
        self.defaults = defaults
        self.persistToDisk = persistToDisk

        defaults.register(defaults: [
            Key.refreshInterval: 60.0,
            Key.showCountInMenuBar: true,
            Key.includeSidechain: false,
            Key.remoteEnabled: false,
            Key.remoteTTL: 600.0,
            Key.defaultRange: TimeRange.today.rawValue,
        ])

        let disk: DiskSettings? = persistToDisk
            ? (try? Data(contentsOf: Self.fileURL)).flatMap { try? JSONDecoder().decode(DiskSettings.self, from: $0) }
            : nil

        refreshInterval = disk?.refreshInterval ?? defaults.double(forKey: Key.refreshInterval)
        showCountInMenuBar = disk?.showCountInMenuBar ?? defaults.bool(forKey: Key.showCountInMenuBar)
        includeSidechain = disk?.includeSidechain ?? defaults.bool(forKey: Key.includeSidechain)
        machines = RemoteMachines(
            hosts: disk?.remoteHosts ?? defaults.stringArray(forKey: Key.remoteHosts) ?? [],
            selected: disk?.remoteHost ?? defaults.string(forKey: Key.remoteHost) ?? "",
            enabled: disk?.remoteEnabled ?? defaults.bool(forKey: Key.remoteEnabled)
        )
        remoteTTL = disk?.remoteTTL ?? defaults.double(forKey: Key.remoteTTL)
        defaultRange = TimeRange(rawValue: disk?.defaultRange ?? defaults.string(forKey: Key.defaultRange) ?? "") ?? .today
    }

    private func saveToDisk() {
        guard persistToDisk else { return }
        let payload = DiskSettings(
            refreshInterval: refreshInterval,
            showCountInMenuBar: showCountInMenuBar,
            includeSidechain: includeSidechain,
            remoteEnabled: remoteEnabled,
            remoteHost: remoteHost,
            remoteHosts: machines.hosts,
            remoteTTL: remoteTTL,
            defaultRange: defaultRange.rawValue
        )
        let url = Self.fileURL
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(payload) {
            try? data.write(to: url, options: .atomic)
        }
    }

    public static func scratch(suiteName: String = "local.tokenbar.harness") -> Settings {
        let defaults = UserDefaults(suiteName: suiteName) ?? .standard
        defaults.removePersistentDomain(forName: suiteName)
        return Settings(defaults: defaults, persistToDisk: false)
    }
}
