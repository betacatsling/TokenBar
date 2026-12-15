import Combine
import Foundation
import Testing
@testable import TokenBarCore
@testable import TokenBarAppUI

@Suite("Reliability: ProcessRunner Pipes/Timeouts, Thread-Safe Dates & AppModel Init")
struct ReliabilityTests {
    @Test("ProcessRunner handles large stdin into early-exiting process without SIGPIPE crash or deadlock")
    func processRunnerLargeStdinEarlyExit() {
        let largePayload = Data(repeating: UInt8(ascii: "x"), count: 256 * 1024)
        let result = ProcessRunner.run(
            executable: "/usr/bin/false",
            arguments: [],
            stdinData: largePayload,
            timeout: 5
        )
        switch result {
        case .success(let output):
            #expect(output.status != 0)
        case .failure(let error):
            Issue.record("Expected clean non-zero exit, got error: \(error)")
        }
    }

    @Test("ProcessRunner enforces wall-clock timeout and kills hung child process")
    func processRunnerEnforcesTimeout() {
        let start = Date()
        let result = ProcessRunner.run(
            executable: "/bin/sleep",
            arguments: ["30"],
            stdinData: nil,
            timeout: 0.25
        )
        let elapsed = Date().timeIntervalSince(start)
        #expect(elapsed < 3.0)
        switch result {
        case .failure(.timedOut):
            break
        default:
            Issue.record("Expected .timedOut, got \(result)")
        }
    }

    @Test("RemoteCollector builds safe SSH args with -- separator and rejects flag-like hostnames")
    func remoteCollectorSafeHostAndArgs() {
        let args = RemoteCollector.sshArguments(host: "build-box", timeZoneIdentifier: "UTC;invalid")
        #expect(args.contains("--"))
        if let sepIdx = args.firstIndex(of: "--") {
            #expect(args[sepIdx + 1] == "build-box")
        }
        #expect(args.last?.contains(";") == false)
        #expect(args.last?.hasSuffix("python3 - --db-cache") == true)

        let badRemote = RemoteCollector(host: "-oProxyCommand=id", ttl: 0, timeout: 2)
        _ = badRemote.fetchIfNeeded(force: true)
        #expect(badRemote.status.isOffline)
    }

    @Test("DayFormatter, ISO8601Parser, and Fmt are thread-safe under heavy concurrency")
    func dateAndFormattersConcurrentSafety() async {
        await withTaskGroup(of: Bool.self) { group in
            for worker in 0..<12 {
                group.addTask {
                    for i in 0..<150 {
                        let iso = "2026-11-\(String(format: "%02d", (i % 28) + 1))T12:34:56.789Z"
                        guard let dh = DayFormatter.dayAndHour(fromISO: iso),
                              dh.day.count == 10,
                              DayFormatter.parseDay(dh.day) != nil else {
                            return false
                        }
                        let formatted = Fmt.grouped(1_000_000 + worker * 100 + i)
                        if formatted.isEmpty { return false }
                        let short = Fmt.shortDay(dh.day)
                        if !short.contains("/") { return false }
                    }
                    return true
                }
            }
            for await ok in group {
                #expect(ok)
            }
        }
    }

    @Test("AppModel initializes lastScanInputs so switching time range triggers zero rescans")
    @MainActor
    func appModelRangeSwitchDoesNotRescan() async throws {
        let settings = Settings.scratch(suiteName: "local.tokenbar.test.\(UUID().uuidString)")
        settings.remoteEnabled = false
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tokenbar-appmodel-\(UUID().uuidString)")
        let cache = ScanCache(url: dir.appendingPathComponent("cache.sqlite"))
        let releaseFirstScan = DispatchSemaphore(value: 0)
        let scanCountLock = NSLock()
        var scanCalls = 0
        let aggregator = Aggregator(
            cache: cache,
            remote: RemoteCollector(host: "test-host", ttl: 600),
            localScanner: { _, includeSidechain, _ in
                let call = scanCountLock.withLock { () -> Int in
                    scanCalls += 1
                    return scanCalls
                }
                if call == 1 {
                    _ = releaseFirstScan.wait(timeout: .now() + 5)
                }
                let bucket = UsageBucket(
                    origin: .local,
                    cli: .codex,
                    model: "gpt-5",
                    day: DayFormatter.dayString(from: Date()),
                    tokens: TokenCounts(input: includeSidechain ? 200 : 100),
                    isSidechain: includeSidechain
                )
                return ([bucket], 0.001)
            }
        )
        defer { try? FileManager.default.removeItem(at: dir) }

        let model = AppModel(settings: settings, autoScan: false, aggregator: aggregator)

        // Switching range or menu-bar count visibility must NOT trigger a scan-input refresh.
        model.setRange(.week)
        settings.showCountInMenuBar.toggle()
        model.handleSettingsChanged()
        #expect(!model.isScanning)
        #expect(scanCountLock.withLock { scanCalls } == 0)

        // Changing includeSidechain IS a scan input and MUST trigger a refresh.
        settings.includeSidechain.toggle()
        model.handleSettingsChanged()
        #expect(model.isScanning)
        let startDeadline = ContinuousClock.now + .seconds(5)
        while scanCountLock.withLock({ scanCalls }) == 0 && ContinuousClock.now < startDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(scanCountLock.withLock { scanCalls } == 1)

        // Enqueue clear + coalesced refresh while the first scan is deterministically in flight.
        let beforeClear = cache.generation
        model.clearCacheAndRescan()
        model.refresh(forceRemote: false)
        releaseFirstScan.signal()

        let deadline = ContinuousClock.now + .seconds(5)
        while model.isScanning && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!model.isScanning)
        #expect(scanCountLock.withLock { scanCalls } == 2)
        #expect(cache.generation > beforeClear)
        #expect(model.snapshot.includeSidechain)
        #expect(model.snapshot.totalTokens == 200)
    }

    @Test("Toggling showCountInMenuBar notifies AppModel observers immediately without rescanning")
    @MainActor
    func appModelMenuBarTogglePublishesWithoutRescan() {
        let settings = Settings.scratch(suiteName: "local.tokenbar.test.\(UUID().uuidString)")
        settings.remoteEnabled = false
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tokenbar-menubar-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        var scanCalls = 0
        let aggregator = Aggregator(
            cache: ScanCache(url: dir.appendingPathComponent("cache.sqlite")),
            remote: RemoteCollector(host: "test-host", ttl: 600, snapshotDirectory: dir),
            localScanner: { _, _, _ in
                scanCalls += 1
                let now = DayFormatter.dayAndHour(from: Date())
                return ([UsageBucket(origin: .local, cli: .codex, model: "gpt-5",
                                     day: now.day, tokens: TokenCounts(input: 2_500), hour: now.hour)], 0.001)
            }
        )
        let model = AppModel(settings: settings, autoScan: false, aggregator: aggregator)
        model.scanBlocking(includeRemote: false)
        #expect(scanCalls == 1)
        #expect(model.menuBarTitle == "2.5K")

        var changeCount = 0
        let cancellable = model.objectWillChange.sink { changeCount += 1 }
        defer { cancellable.cancel() }

        settings.showCountInMenuBar = false
        #expect(changeCount == 1)
        #expect(model.menuBarTitle == nil)
        #expect(scanCalls == 1)

        settings.showCountInMenuBar = true
        #expect(changeCount == 2)
        #expect(model.menuBarTitle == "2.5K")
        #expect(scanCalls == 1)
    }

    @Test("LineReader and LineScanner handle directory paths safely without throwing ObjC NSException")
    func lineStreamingHandlesDirectoryWithoutCrash() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tokenbar-dirread-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        if var reader = LineReader(path: dir.path, chunkSize: 64) {
            #expect(reader.nextLine() == nil)
            reader.close()
        }
        var seenLines = 0
        let scanResult = LineScanner.scan(path: dir.path, from: 0, chunkSize: 64) { _ in seenLines += 1 }
        #expect(scanResult == nil)
        #expect(seenLines == 0)
    }

    @Test("Fmt.usd, Fmt.detailedUSD, and Fmt.percent guard NaN, infinity, and huge values")
    func formattingGuardsNonFiniteValues() {
        for bad in [Double.nan, .infinity, -.infinity] {
            #expect(Fmt.usd(bad) == "$0")
            #expect(Fmt.detailedUSD(bad) == "$0")
            #expect(Fmt.percent(bad) == "0%")
        }
        #expect(Fmt.percent(1e30) == "\(Int.max)%")
        #expect(Fmt.percent(-0.2) == "0%")
        #expect(Fmt.percent(0.004) == "<1%")
        #expect(Fmt.percent(0.604) == "60%")
        #expect(Fmt.usd(0.005) == "$0.005")
        #expect(Fmt.usd(-12.5) == "−$12.50")
    }

    @Test("intValue rejects JSON booleans, NaN, and overflowing doubles while preserving exact ints")
    func intValueHandlesBooleansAndEdgeNumbers() throws {
        let obj = try #require(
            JSONSerialization.jsonObject(with: Data(#"{"bTrue":true,"bFalse":false,"n":42,"neg":-7,"f":12.9,"huge":1e30}"#.utf8))
                as? [String: Any]
        )
        #expect(intValue(obj["bTrue"]) == 0)
        #expect(intValue(obj["bFalse"]) == 0)
        #expect(intValue(obj["n"]) == 42)
        #expect(intValue(obj["neg"]) == -7)
        #expect(intValue(obj["f"]) == 12)
        #expect(intValue(obj["huge"]) == 0)
        #expect(intValue(Double.nan) == 0)
        #expect(intValue(Double.infinity) == 0)
        #expect(intValue(-Double.infinity) == 0)
        #expect(intValue(Int.max) == Int.max)
        #expect(intValue(Int.min) == Int.min)
    }

    @Test("RemoteCollector rejects future snapshot mtimes instead of freezing TTL refresh on clock step-back")
    func remoteCollectorFutureSnapshotDoesNotFreezeTTL() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tokenbar-remote-ttl-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let host = "clock-test-host"
        let encodedHost = Data(host.utf8).base64EncodedString().replacingOccurrences(of: "/", with: "_")
        let snapURL = dir.appendingPathComponent("remote-\(encodedHost).json")
        let legacy = #"{"version":4,"host":"clock-test-host","buckets":[]}"#
        try Data(legacy.utf8).write(to: snapURL)
        #expect(RemoteCollector(host: host, ttl: 600, snapshotDirectory: dir).status.isOffline)

        let payload = #"{"version":5,"host":"clock-test-host","buckets":[]}"#
        try Data(payload.utf8).write(to: snapURL)

        // Future mtime (+1 hour) simulates wall clock stepping backward: must NOT treat snapshot as fresh .ok.
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(3600)],
            ofItemAtPath: snapURL.path
        )
        let futureCollector = RemoteCollector(host: host, ttl: 600, snapshotDirectory: dir)
        #expect(futureCollector.status.isOffline)

        // Normal recent mtime (-10 seconds) within 600s TTL restores as .ok.
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-10)],
            ofItemAtPath: snapURL.path
        )
        let freshCollector = RemoteCollector(host: host, ttl: 600, snapshotDirectory: dir)
        if case .ok = freshCollector.status {
            // Expected
        } else {
            Issue.record("Expected fresh snapshot to restore as .ok, got \(freshCollector.status)")
        }
    }
}
