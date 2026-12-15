import Foundation
import Testing
@testable import TokenBarCore

struct RemoteMachinesTests {
    @Test func freshInstallIsLocalOnly() {
        var machines = RemoteMachines()
        #expect(machines.hosts.isEmpty)
        #expect(machines.selected.isEmpty)
        machines.setEnabled(true)
        #expect(!machines.enabled)
        let local = Presentation.remoteStatusSummary(scannedAt: Date(), isScanning: true,
            remoteEnabled: false, remoteHost: "", remoteStatus: .idle, hasRemoteData: false,
            includeOfflineDetail: true)
        #expect(local == "扫描中…")
    }

    @Test func migrateSelectDisableRemoveAndReload() throws {
        let suite = "test.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        func read() -> Settings { Settings(defaults: defaults, persistToDisk: false) }
        #expect(!read().remoteEnabled)
        defaults.set("build-box", forKey: "remoteHost")
        defaults.set(true, forKey: "remoteEnabled")
        let settings = read()
        #expect(settings.machines.hosts == ["build-box"])
        #expect(settings.remoteEnabled)
        settings.selectRemote(" dev@lab.example ")
        settings.selectRemote("dev@lab.example")
        #expect(read().machines.hosts == ["build-box", "dev@lab.example"])
        settings.remoteEnabled = false
        #expect(!read().remoteEnabled)
        #expect(read().remoteHost == "dev@lab.example")
        settings.selectRemote("build-box")
        #expect(read().remoteEnabled)
        settings.removeRemote("build-box")
        #expect(read().remoteHost.isEmpty)
        #expect(!read().remoteEnabled)
        #expect(read().machines.hosts == ["dev@lab.example"])
        settings.selectRemote("dev@lab.example")
        settings.removeRemote("dev@lab.example")
        #expect(read().machines == RemoteMachines())
    }

    @Test func validateDestinations() {
        for bad in ["", "  ", "-oProxyCommand=id", "ssh build-box", "dev@", "a@b@c",
                    "user@-bad", "name:2222", "ssh://host", "host;cmd", "bad\nhost"] {
            #expect(RemoteMachines.destination(bad) == nil)
        }
        for host in ["build-box", "user@lab.example", "192.0.2.10", "2001:db8::1"] {
            #expect(RemoteMachines.destination(host) == host)
        }
    }
}
