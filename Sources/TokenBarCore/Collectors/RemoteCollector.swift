import Foundation
import Darwin

/// Safe subprocess execution with concurrent stdin/stdout/stderr piping and an
/// enforced wall-clock timeout so hung network processes can never stall scans.
public enum ProcessRunner {
    public struct Output {
        public var status: Int32
        public var stdout: Data
        public var stderr: Data
    }

    public enum RunError: LocalizedError, Equatable {
        case launchFailed(String)
        case timedOut(TimeInterval)

        public var errorDescription: String? {
            switch self {
            case .launchFailed(let msg): return msg
            case .timedOut(let seconds): return "命令执行超时（\(Int(seconds.rounded())) 秒）"
            }
        }
    }

    public static func run(
        executable: String,
        arguments: [String],
        stdinData: Data? = nil,
        timeout: TimeInterval = 60
    ) -> Result<Output, RunError> {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }

        do {
            try process.run()
        } catch {
            try? stdinPipe.fileHandleForWriting.close()
            try? stdoutPipe.fileHandleForReading.close()
            try? stderrPipe.fileHandleForReading.close()
            return .failure(.launchFailed(error.localizedDescription))
        }

        // A descendant can inherit the pipes and keep them open after the direct
        // child exits. Apply one deadline to all descriptors and child termination.
        let input = stdinPipe.fileHandleForWriting
        let output = stdoutPipe.fileHandleForReading
        let error = stderrPipe.fileHandleForReading
        defer { try? input.close(); try? output.close(); try? error.close() }
        let deadline = DispatchTime.now() + max(0.05, timeout)
        var fds = [pollfd(fd: input.fileDescriptor, events: Int16(POLLOUT), revents: 0),
                   pollfd(fd: output.fileDescriptor, events: Int16(POLLIN), revents: 0),
                   pollfd(fd: error.fileDescriptor, events: Int16(POLLIN), revents: 0)]
        for descriptor in fds {
            let flags = fcntl(descriptor.fd, F_GETFL)
            _ = fcntl(descriptor.fd, F_SETFL, flags | O_NONBLOCK)
        }
        _ = fcntl(input.fileDescriptor, F_SETNOSIGPIPE, 1)
        let data = stdinData ?? Data()
        var written = 0
        var buffers = [Data(), Data()]
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        if data.isEmpty {
            try? input.close()
            fds[0].fd = -1
        }

        while fds.contains(where: { $0.fd >= 0 }) {
            let now = DispatchTime.now()
            guard now < deadline else { break }
            let ms = (deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000
            let ready = poll(&fds, nfds_t(fds.count), Int32(clamping: max(1, ms)))
            if ready <= 0 {
                if ready < 0 && errno == EINTR { continue }
                break
            }
            if fds[0].revents != 0 {
                let n = data.withUnsafeBytes { bytes in
                    Darwin.write(fds[0].fd, bytes.baseAddress! + written, min(chunk.count, data.count - written))
                }
                if n > 0 { written += n }
                if written == data.count || (n < 0 && errno != EINTR && errno != EAGAIN) {
                    try? input.close()
                    fds[0].fd = -1
                }
            }
            for index in 1...2 where fds[index].revents != 0 {
                let n = Darwin.read(fds[index].fd, &chunk, chunk.count)
                if n > 0 {
                    buffers[index - 1].append(contentsOf: chunk.prefix(n))
                } else if n == 0 || (errno != EINTR && errno != EAGAIN) {
                    fds[index].fd = -1
                }
            }
        }

        if fds.allSatisfy({ $0.fd < 0 }), done.wait(timeout: deadline) == .success {
            return .success(Output(status: process.terminationStatus, stdout: buffers[0], stderr: buffers[1]))
        }
        if process.isRunning {
            _ = kill(process.processIdentifier, SIGTERM)
            if done.wait(timeout: .now() + 0.25) == .timedOut, process.isRunning {
                _ = kill(process.processIdentifier, SIGKILL)
            }
        }
        process.waitUntilExit()
        return .failure(.timedOut(timeout))
    }
}

/// Status of the last remote fetch, surfaced in the UI.
public enum RemoteStatus: Equatable {
    case idle
    case fetching
    case ok(Date)
    case offline(String)

    public var isOffline: Bool { if case .offline = self { return true }; return false }
}

/// Gathers usage on the configured machine over SSH.
///
/// The script runs on the remote machine and returns only aggregated buckets.
/// Results are cached per SSH host.
public final class RemoteCollector {
    public static let origin: Origin = .remote
    public static let defaultTimeout: TimeInterval = 60

    private let fetchLock = NSLock()
    private var hostGeneration: UInt64 = 0
    private var _host: String
    private var _ttl: TimeInterval
    private let timeout: TimeInterval
    private let snapshotDirectory: URL?

    private var cachedBuckets: [UsageBucket] = []
    private var lastFetch: Date?
    private var _status: RemoteStatus = .idle
    private let lock = NSLock()
    private var _diagnostics: [String] = []
    private var savedDate: Date?

    public var host: String { lock.lock(); defer { lock.unlock() }; return _host }
    public var ttl: TimeInterval { lock.lock(); defer { lock.unlock() }; return _ttl }
    public var status: RemoteStatus { lock.lock(); defer { lock.unlock() }; return _status }
    public var diagnostics: [String] { lock.lock(); defer { lock.unlock() }; return _diagnostics }

    public init(host: String = "",
                ttl: TimeInterval = 600,
                timeout: TimeInterval = RemoteCollector.defaultTimeout,
                snapshotDirectory: URL? = nil) {
        self._host = host
        self._ttl = ttl
        self.timeout = timeout
        self.snapshotDirectory = snapshotDirectory
        restoreSnapshot(host: host)
    }

    public func reconfigure(host: String, ttl: TimeInterval) {
        lock.lock()
        defer { lock.unlock() }
        _ttl = ttl
        if _host != host {
            hostGeneration &+= 1
            _host = host
            lastFetch = nil
            cachedBuckets = []
            _diagnostics = []
            savedDate = nil
            _status = .idle
            restoreSnapshot(host: host)
        }
    }

    public var lastKnownBuckets: [UsageBucket] {
        lock.lock(); defer { lock.unlock() }
        return cachedBuckets
    }

    public var lastKnownDate: Date? {
        lock.lock(); defer { lock.unlock() }
        return lastFetch ?? savedDate
    }

    /// Builds sanitized SSH arguments (using `--` before host so a leading `-`
    /// can never be interpreted as an SSH flag).
    public static func sshArguments(host: String, timeZoneIdentifier: String = TimeZone.autoupdatingCurrent.identifier) -> [String] {
        let safeTZ = timeZoneIdentifier.filter {
            $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "/" || $0 == "_" || $0 == "-" || $0 == "+" || $0 == ".")
        }
        let tz = safeTZ.isEmpty ? "UTC" : safeTZ
        return [
            "-o", "BatchMode=yes",
            "-o", "ConnectTimeout=10",
            "-o", "ServerAliveInterval=15",
            "-o", "ServerAliveCountMax=2",
            "--",
            host,
            "env TZ=\(tz) python3 - --db-cache",
        ]
    }

    @discardableResult
    public func fetchIfNeeded(force: Bool = false) -> [UsageBucket] {
        fetchLock.lock(); defer { fetchLock.unlock() }
        lock.lock()
        if !force, let last = lastFetch {
            let elapsed = Date().timeIntervalSince(last)
            if elapsed >= 0, elapsed < _ttl {
                let cached = cachedBuckets
                lock.unlock()
                return cached
            }
        }
        _status = .fetching
        let generation = hostGeneration
        let scanHost = _host
        lock.unlock()

        let result = runRemote(host: scanHost)

        lock.lock()
        defer { lock.unlock() }
        guard hostGeneration == generation else { return cachedBuckets }
        switch result {
        case .success(let (buckets, diagnostics, data)):
            let now = Date()
            _diagnostics = diagnostics
            persistSnapshot(data, host: scanHost)
            cachedBuckets = mergeBuckets(buckets)
            lastFetch = now
            savedDate = now
            _status = .ok(now)
            return cachedBuckets
        case .failure(let error):
            _status = .offline(error.localizedDescription)
            return cachedBuckets
        }
    }

    private enum FetchError: LocalizedError {
        case scriptMissing
        case invalidHost
        case failed(String)

        var errorDescription: String? {
            switch self {
            case .scriptMissing: return "远端采集脚本缺失"
            case .invalidHost: return "SSH 主机名无效"
            case .failed(let msg): return msg
            }
        }
    }

    private func runRemote(host: String) -> Result<([UsageBucket], [String], Data), Error> {
        guard let trimmedHost = RemoteMachines.destination(host) else {
            return .failure(FetchError.invalidHost)
        }
        guard let script = RemoteCollector.scriptURL,
              let scriptData = try? Data(contentsOf: script) else {
            return .failure(FetchError.scriptMissing)
        }

        let runResult = ProcessRunner.run(
            executable: "/usr/bin/ssh",
            arguments: Self.sshArguments(host: trimmedHost),
            stdinData: scriptData,
            timeout: timeout
        )

        let output: ProcessRunner.Output
        switch runResult {
        case .success(let out):
            output = out
        case .failure(let error):
            switch error {
            case .launchFailed(let msg):
                return .failure(FetchError.failed("无法启动 ssh：\(msg)"))
            case .timedOut(let seconds):
                return .failure(FetchError.failed("远端采集超时（\(Int(seconds.rounded())) 秒）"))
            }
        }

        guard output.status == 0 else {
            let msg = String(data: output.stderr, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return .failure(FetchError.failed(msg.isEmpty ? "ssh 退出码 \(output.status)" : msg))
        }

        do {
            let envelope = try RemotePayload.decodeEnvelope(output.stdout)
            let buckets = RemotePayload.buckets(from: envelope, origin: Self.origin)
            return .success((buckets, envelope.diagnostics ?? [], output.stdout))
        } catch {
            return .failure(FetchError.failed("远端返回无法解析：\(error.localizedDescription)"))
        }
    }

    private func snapshotURL(host: String) -> URL {
        let name = Data(host.utf8).base64EncodedString().replacingOccurrences(of: "/", with: "_")
        let dir = snapshotDirectory ?? ScanCache.defaultURL.deletingLastPathComponent()
        return dir.appendingPathComponent("remote-\(name).json")
    }

    private func persistSnapshot(_ data: Data, host: String) {
        let url = snapshotURL(host: host)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    private func restoreSnapshot(host: String) {
        guard RemoteMachines.destination(host) != nil else { return }
        let url = snapshotURL(host: host)
        guard let data = try? Data(contentsOf: url),
              let envelope = try? JSONDecoder().decode(RemotePayload.Envelope.self, from: data) else { return }
        cachedBuckets = RemotePayload.buckets(from: envelope, origin: Self.origin)
        _diagnostics = envelope.diagnostics ?? []
        savedDate = FileStatInfo.read(at: url.path).map { Date(timeIntervalSince1970: $0.mtime) }
        // Older snapshots lack T3 provider rollouts. Keep them for offline use,
        // but always attempt a fresh scan on upgrade.
        if envelope.version >= 5, let savedDate {
            let elapsed = Date().timeIntervalSince(savedDate)
            if elapsed >= 0, elapsed < _ttl {
                lastFetch = savedDate
                _status = .ok(savedDate)
                return
            }
        }
        lastFetch = nil
        _status = .offline("已加载上次保存的汇总，等待刷新")
    }

    public static var scriptURL: URL? {
        BundledResource.url(named: "remote_collect", ext: "py", devAnchor: #filePath)
    }
}

/// Wire format between `remote_collect.py` and the app.
public enum RemotePayload {
    public struct Envelope: Codable {
        public var version: Int
        public var host: String
        public var buckets: [Row]
        public var diagnostics: [String]?
    }

    public struct Row: Codable {
        public var cli: String
        public var model: String
        public var day: String
        public var input: Int
        public var output: Int
        public var cacheRead: Int
        public var cacheWrite: Int
        public var sidechain: Bool
        public var cacheWrite1h: Int?
        public var provider: String?
        public var reportedCostUSD: Double?
        public var costSource: String?
        public var pricingTier: String?
        public var serviceTier: String?
        public var speed: String?
        public var inferenceGeo: String?
        public var viaT3: Bool?
        public var hour: Int?
    }

    public enum DecodeError: LocalizedError {
        case badEnvelope(String)
        public var errorDescription: String? {
            switch self { case .badEnvelope(let s): return s }
        }
    }

    public static func decodeEnvelope(_ data: Data) throws -> Envelope {
        guard !data.isEmpty else { throw DecodeError.badEnvelope("空响应") }
        return try JSONDecoder().decode(Envelope.self, from: data)
    }

    public static func decode(_ data: Data) throws -> [UsageBucket] {
        buckets(from: try decodeEnvelope(data), origin: RemoteCollector.origin)
    }

    public static func buckets(from env: Envelope, origin: Origin) -> [UsageBucket] {
        env.buckets.compactMap { row -> UsageBucket? in
            guard let cli = CLIKind(rawValue: row.cli) else { return nil }
            return UsageBucket(
                origin: origin, cli: cli, model: row.model, day: row.day,
                tokens: TokenCounts(input: row.input, output: row.output,
                                    cacheRead: row.cacheRead, cacheWrite: row.cacheWrite,
                                    cacheWrite1h: row.cacheWrite1h ?? 0),
                isSidechain: row.sidechain,
                provider: row.provider, reportedCostUSD: row.reportedCostUSD,
                costSource: row.costSource, pricingTier: row.pricingTier,
                serviceTier: row.serviceTier, speed: row.speed, inferenceGeo: row.inferenceGeo,
                viaT3: row.viaT3 == true ? true : nil,
                hour: row.hour
            )
        }
    }
}
