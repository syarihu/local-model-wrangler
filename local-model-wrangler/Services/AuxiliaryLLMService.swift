import Darwin
import Foundation

enum AuxiliaryServerStatus: Equatable {
    case disabled // AuxiliaryLLMState != .enabled
    case modelMissing // model file not yet downloaded
    case downloading(progress: Double)
    case downloadFailed(String)
    case stopped
    case starting
    /// Carries the dynamically obtained port in `running` so `currentBaseURL()` can build
    /// `127.0.0.1:port`. Required since it's not a fixed 8082 (codex review H4).
    case running(port: Int)
    case error(String)
    /// State where restart is suppressed due to consecutive start failures. `refreshStatus()`
    /// skips auto start until `until` has passed (codex review M4).
    case backoffCoolingDown(until: Date)
}

/// Lifecycle management of the llama-server process dedicated to the auxiliary LLM
/// (title generation etc.).
///
/// A third server independent from the main chat (port 8080) and semantic search (port 8081).
/// CPU-only startup (`--n-gpu-layers 0`) guarantees zero interference with the main chat's
/// GPU and KV cache. Following the `EmbeddingServerService` pattern, plus:
///
/// - **Dynamic port probe** (8082-8090): if in use, auto-avoids to another port and does
///   not `kill -9` other processes (codex review H4).
/// - **backoff**: on consecutive start failures, enters cooldown to prevent an infinite
///   restart loop (codex review M4).
/// - **`--jinja` + `--alias`**: takes Gemma 3's chat template from model metadata and fixes
///   the `model: gemma-3-4b-it` string via alias (codex review M3).
///
/// "copy-first, extract-later" policy: duplication with `EmbeddingServerService` is
/// intentionally tolerated. When the third utility appears, extract a common base of
/// `ProcessLauncher` / `ModelDownloader` / `HealthCheck`.
@MainActor
class AuxiliaryLLMService: ObservableObject {
    static let shared = AuxiliaryLLMService()

    /// Search range for the dynamic port probe. 8082 is the first candidate, falling back
    /// through 8090. If all are occupied, stop with `.error` (don't kill other processes).
    static let portProbeRange: ClosedRange<Int> = 8082 ... 8090

    /// Threshold for consecutive start failures and the cooldown duration.
    /// 3 consecutive failures → 1 hour backoff.
    private static let backoffFailureThreshold = 3
    private static let backoffDuration: TimeInterval = 3600

    @Published private(set) var status: AuxiliaryServerStatus = .disabled
    @Published private(set) var lastError: String?

    /// Log lines are split out into `logBuffer` so they don't fire the service's own
    /// `@Published`. Same reason as Embedding (suppress re-evaluation of the parent UI grid).
    let logBuffer = LogBuffer(flushInterval: 0.15, maxLines: 100)

    private var process: Process?
    private var processPort: Int?
    private var downloadTask: URLSessionDownloadTask?
    private var downloadDelegate: AuxiliaryDownloadDelegate?

    /// A "start generation" token assigned a new UUID each time `startServer()` starts.
    /// Health-check Tasks that may run concurrently carry a generation; if their generation
    /// no longer matches `process` / `processPort`, they skip state writes.
    /// codex review (observation 8) flagged a race where a stale health-check re-establishes
    /// `.running` after stop, and a race where a variant switch starts a new process while
    /// the old one lingers, so identify by generation to prevent them.
    private var currentStartGeneration: UUID?

    /// Recent consecutive start failure count (in-memory). Reset to 0 when `startServer()`
    /// succeeds. Not persisted (the count is forgotten on app restart). What is persisted is
    /// `auxiliaryStartBackoffUntil`, which is the basis for refreshStatus returning
    /// `.backoffCoolingDown` until the backoff deadline passes.
    private var consecutiveStartFailures: Int = 0

    /// Retry limit for re-probing the next port without adding "instant death from port
    /// contention" cases to the backoff count. For the local loop within `startServer()`.
    /// codex review (observation 2): a race where another process grabs the port in the
    /// probe → close → llama-server bind window isn't a misconfiguration, so avoid overreacting.
    private static let portRaceRetryLimit = 3
    private static let portRaceEarlyExitThreshold: TimeInterval = 2.0

    /// Publish throttling for when URLSession's delegate calls didWriteData frequently.
    /// Same 100ms throttle as Embedding.
    private var lastProgressPublishAt: Date = .distantPast
    private static let progressPublishInterval: TimeInterval = 0.1

    private let appSettings = AppSettingsService.shared

    init() {
        refreshStatus()
    }

    // MARK: - Public API

    func refreshStatus() {
        let settings = appSettings.settings
        if settings.auxiliaryLLMState != .enabled {
            status = .disabled
            return
        }
        // During the backoff period, suppress auto start and show the cooldown in the UI too.
        if let until = settings.auxiliaryStartBackoffUntil, until > Date() {
            status = .backoffCoolingDown(until: until)
            return
        }
        let modelURL = PathResolver.auxiliaryModelURL(for: settings)
        if !FileManager.default.fileExists(atPath: modelURL.path) {
            if case .downloading = status {
                // keep as-is while in progress
            } else if case .downloadFailed = status {
                // preserve the failed state
            } else {
                status = .modelMissing
            }
            return
        }
        if process?.isRunning == true, let port = processPort {
            status = .running(port: port)
        } else {
            status = .stopped
        }
    }

    /// When the user approves "enable". Switches the state to `.enabled` and downloads
    /// immediately if the model is missing, or starts immediately if present.
    func enable() async {
        appSettings.settings.auxiliaryLLMState = .enabled
        // The moment the user explicitly opts in, clear past backoff. Allow one set of retries.
        appSettings.settings.auxiliaryStartBackoffUntil = nil
        appSettings.settings.auxiliaryLastStartFailureReason = nil
        appSettings.save()
        consecutiveStartFailures = 0
        refreshStatus()
        if case .modelMissing = status {
            await downloadModel()
        } else if case .stopped = status {
            startServer()
        }
    }

    /// When the user chooses "don't use".
    func decline() {
        stopServer()
        appSettings.settings.auxiliaryLLMState = .declined
        appSettings.save()
        status = .disabled
    }

    /// Switches the model variant. If the new variant's file is missing, prompt a download.
    /// **Definitely wait** for the old process to terminate via `stopServerSync()`: codex
    /// review (observation 8) flagged a race where starting a new process without waiting for
    /// `stopServer()`'s async termination leaves the old process lingering.
    func setVariant(_ variant: AuxiliaryModelVariant) async {
        let wasRunning = if case .running = status { true } else { false }
        if wasRunning { stopServerSync() }
        appSettings.settings.auxiliaryModelVariant = variant
        // A variant switch has a clear "motivation to start using", so reset backoff too.
        appSettings.settings.auxiliaryStartBackoffUntil = nil
        appSettings.settings.auxiliaryLastStartFailureReason = nil
        appSettings.save()
        consecutiveStartFailures = 0
        refreshStatus()
        if case .modelMissing = status {
            await downloadModel()
        }
        if wasRunning, case .stopped = status {
            startServer()
        }
    }

    func cancelDownload() {
        downloadTask?.cancel()
        downloadTask = nil
        downloadDelegate = nil
        refreshStatus()
    }

    func deleteModel() {
        stopServer()
        let url = PathResolver.auxiliaryModelURL(for: appSettings.settings)
        try? FileManager.default.removeItem(at: url)
        refreshStatus()
    }

    /// Manually resets the backoff. Called from the "retry now" button in the UI.
    /// A manual escape for the "risk of never recovering" raised by codex review M4.
    func resetBackoff() {
        appSettings.settings.auxiliaryStartBackoffUntil = nil
        appSettings.settings.auxiliaryLastStartFailureReason = nil
        appSettings.save()
        consecutiveStartFailures = 0
        refreshStatus()
        if case .stopped = status {
            startServer()
        }
    }

    /// Non-nil only when `.running(port:)`. Used by ChatService etc. to build the
    /// destination URL for title generation requests.
    func currentBaseURL() -> URL? {
        guard case let .running(port) = status else { return nil }
        return URL(string: "http://127.0.0.1:\(port)/v1/chat/completions")
    }

    /// The "usable model name". The value passed to the `model` field of
    /// `/v1/chat/completions`. Matches llama-server's `--alias`.
    func currentModelAlias() -> String {
        appSettings.settings.auxiliaryModelVariant.serverAlias
    }

    // MARK: - Download

    func downloadModel() async {
        let settings = appSettings.settings
        let variant = settings.auxiliaryModelVariant
        let destinationURL = PathResolver.auxiliaryModelURL(for: settings)

        let dir = PathResolver.auxiliaryModelsDirectoryURL(for: settings)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        lastProgressPublishAt = .distantPast
        status = .downloading(progress: 0)
        appendLog("Downloading \(variant.fileName) from \(variant.downloadURL.host ?? "")")

        await withCheckedContinuation { continuation in
            let delegate = AuxiliaryDownloadDelegate(
                destinationURL: destinationURL,
                onProgress: { [weak self] progress in
                    Task { @MainActor in
                        self?.publishDownloadProgress(progress)
                    }
                },
                onComplete: { [weak self] result in
                    Task { @MainActor in
                        guard let self else {
                            continuation.resume()
                            return
                        }
                        switch result {
                        case .success:
                            self.appendLog("Download complete: \(destinationURL.lastPathComponent)")
                            self.refreshStatus()
                            self.startServer()
                        case let .failure(failure):
                            let msg = failure.description
                            self.appendLog("Download failed: \(msg)")
                            self.status = .downloadFailed(msg)
                        }
                        self.downloadTask = nil
                        self.downloadDelegate = nil
                        continuation.resume()
                    }
                }
            )
            downloadDelegate = delegate
            let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
            let task = session.downloadTask(with: variant.downloadURL)
            downloadTask = task
            task.resume()
        }
    }

    // MARK: - Server lifecycle

    func startServer() {
        guard process?.isRunning != true else { return }
        let settings = appSettings.settings
        guard settings.auxiliaryLLMState == .enabled else { return }

        // Don't auto-start during backoff. Unless intentionally overridden via
        // `resetBackoff()`, give up here.
        if let until = settings.auxiliaryStartBackoffUntil, until > Date() {
            status = .backoffCoolingDown(until: until)
            return
        }

        let modelURL = PathResolver.auxiliaryModelURL(for: settings)
        guard FileManager.default.fileExists(atPath: modelURL.path) else {
            status = .modelMissing
            return
        }

        let serverURL = CommandLineBuilder.llamaServerPath
        guard FileManager.default.fileExists(atPath: serverURL.path) else {
            recordStartFailure(reason: L10n.serverStartErrorBinaryMissing)
            return
        }

        // Port-race retry loop (codex review observation 2):
        // For cases where another process grabbed the port right after `findFreePort`
        // secured it, detect it using the property that the start-failure time is markedly
        // early (< 2s), and re-probe the next port within the same `startServer()` without
        // advancing the backoff count. Up to 3 times.
        var triedPorts: Set<Int> = []
        for _ in 0 ..< Self.portRaceRetryLimit {
            guard let port = Self.findFreePort(in: Self.portProbeRange, excluding: triedPorts) else {
                let msg = L10n.serverStartErrorNoFreePort(
                    Self.portProbeRange.lowerBound,
                    Self.portProbeRange.upperBound
                )
                recordStartFailure(reason: msg)
                return
            }
            triedPorts.insert(port)
            let raceOutcome = attemptStart(modelURL: modelURL, serverURL: serverURL, port: port)
            switch raceOutcome {
            case .startedAwaitingHealth:
                return // hand off to the health-check Task
            case .portRaceLost:
                appendLog("[server] port \(port) was taken between probe and bind, retrying with a different port")
                continue // retry with the next port
            case .hardFailure:
                return // recordStartFailure already done, don't retry
            }
        }
        // Reaching here means losing the port race 3 times in a row. That's a configuration
        // anomaly, so add to backoff and report it.
        recordStartFailure(reason: L10n.serverStartErrorPortRaceLost(Self.portRaceRetryLimit))
    }

    /// Result of one local attempt within `startServer()`. Instant death from a port race
    /// does not call `recordStartFailure`, so the caller decides whether to retry.
    private enum AttemptStartOutcome {
        case startedAwaitingHealth // proc started, handed off to the health-check Task
        case portRaceLost // proc died within 2 seconds, possible port contention
        case hardFailure // start failed, recordStartFailure already done
    }

    /// Actually runs proc.run() on one port candidate and starts the health check.
    /// Refreshes the start generation token `currentStartGeneration` so subsequent
    /// health-check Tasks can check whether they match their own generation
    /// (codex review observation 8).
    private func attemptStart(modelURL: URL, serverURL: URL, port: Int) -> AttemptStartOutcome {
        let alias = appSettings.settings.auxiliaryModelVariant.serverAlias
        let logFileURL = auxiliaryServerLogURL()

        let proc = Process()
        proc.executableURL = serverURL
        proc.arguments = [
            "-m", modelURL.path,
            "--port", String(port),
            "--threads", "4",
            "--n-gpu-layers", "0", // CPU-only so it doesn't contend with the main chat's GPU
            "--ctx-size", "2048", // title generation only. Expand separately when adding summarization uses later
            "--parallel", "1",
            // TODO: template fallback. The plan is to use the model metadata's
            // chat template via `--jinja`, but if template resolution fails on Gemma 3, add a
            // path that detects "template" errors in stderr and restarts once with
            // `--chat-template-file`. Not implemented yet since there's no bundled template file.
            "--jinja",
            "--alias", alias,
            "--log-file", logFileURL.path,
            "--metrics" // observability: expose the /metrics endpoint
        ]

        let queue = DispatchQueue(label: "auxiliary-server-pipe", attributes: .concurrent)
        let stdout = Pipe()
        let stderr = Pipe()
        proc.standardOutput = stdout
        proc.standardError = stderr

        observePipe(stdout, queue: queue)
        // stderr is streamed to logBuffer and also accumulated into an accumulator for
        // diagnosing the cause of death right after startup (codex review fix 6). It doesn't
        // go through `observePipe` because reading the same FileHandle from two places
        // creates a first-come-first-served contention.
        let stderrAccumulator = StderrAccumulator()
        observeStderrForFailureAnalysis(stderr, queue: queue, accumulator: stderrAccumulator)

        let generation = UUID()
        let startedAt = Date()

        do {
            try proc.run()
        } catch {
            recordStartFailure(reason: L10n.serverStartErrorStartFailed(error.localizedDescription))
            return .hardFailure
        }

        // If the process is already dead right after a successful try (rare), it can't be
        // definitively attributed to a port race, so treat it as a hard failure.
        // Note: the "death within 2 seconds" determination is easier to grasp on the
        //   health-check Task side, so here we just end the sync once proc has started.
        process = proc
        processPort = port
        currentStartGeneration = generation
        status = .starting
        appendLog("[server] starting on port \(port) with \(modelURL.lastPathComponent) (gen=\(generation.uuidString.prefix(8)))")

        // Run the health check on a separate Task. The timeout is set long, 30 seconds
        // (= 0.5s * 60), to account for loading a 4B model.
        Task { @MainActor in
            await self.runHealthCheck(
                proc: proc,
                port: port,
                generation: generation,
                startedAt: startedAt
            )
        }
        // Synchronously, it's not yet known whether this attempt lands as "success / early
        // death". Wait 50ms; if proc.isRunning is then false, it's an early death.
        // Diagnose the cause via stderr: a bind conflict → `.portRaceLost` to the next port;
        // anything else (lack of execute permission, corrupt model, argument error, etc.) →
        // `.hardFailure`, adding to the backoff counter (codex review fix 6).
        Thread.sleep(forTimeInterval: 0.05)
        // The accumulator is no longer needed in any branch, so always disable it before
        // returning to avoid holding the long-running server's stderr history
        // (codex review fix 8). `disable()` turns append into a no-op and frees the internal
        // Data. Forwarding to the UI log (`appendLog`) is a separate path, so it's unaffected.
        defer { stderrAccumulator.disable() }

        if !proc.isRunning {
            // stderr output may not be flushed yet, so wait one more beat.
            // ~50ms is enough for llama-server to flush most early errors.
            Thread.sleep(forTimeInterval: 0.05)
            let elapsed = Date().timeIntervalSince(startedAt)
            let stderrText = stderrAccumulator.snapshotText()
            currentStartGeneration = nil
            process = nil
            processPort = nil

            if Self.isBindRaceFailure(stderr: stderrText) {
                appendLog("[server] port \(port) bind race lost in \(String(format: "%.3f", elapsed))s — retrying with another port")
                return .portRaceLost
            }
            // A genuine start failure. Use the last non-empty stderr line (or terminationStatus) as the reason.
            let reason = Self.summarizeStartFailure(
                stderr: stderrText,
                terminationStatus: proc.terminationStatus,
                elapsed: elapsed
            )
            recordStartFailure(reason: reason)
            return .hardFailure
        }
        return .startedAwaitingHealth
    }

    /// True if stderr contains an "address conflict" type message.
    /// llama-server's (via libsocket) output is OS-dependent, but `address already in use`
    /// or `bind: ... address in use` is observed on both macOS/Linux. Determine via a
    /// case-insensitive substring match just in case.
    private static func isBindRaceFailure(stderr: String) -> Bool {
        let lower = stderr.lowercased()
        return lower.contains("address already in use") ||
            lower.contains("address in use") ||
            lower.contains("eaddrinuse")
    }

    /// Report string for a hard failure. Picks `stderr`'s last non-empty line as the "main
    /// cause", falling back to the termination status if absent. Truncates overly long output at 240 chars.
    private static func summarizeStartFailure(
        stderr: String,
        terminationStatus: Int32,
        elapsed: TimeInterval
    ) -> String {
        let lastLine: String? = stderr
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .reversed()
            .first(where: { !$0.isEmpty })
        let detail: String
        if let lastLine, !lastLine.isEmpty {
            detail = lastLine.count > 240 ? String(lastLine.prefix(240)) + "…" : lastLine
        } else {
            detail = "no stderr (exit=\(terminationStatus))"
        }
        return L10n.serverStartErrorExitedImmediatelyDetail(elapsed, detail)
    }

    /// Same "read fileHandle on a background queue" pattern as `observePipe`, but dedicated
    /// to stderr it does both sinks: **accumulating into `StderrAccumulator`** and into
    /// `logBuffer`. To avoid two readers contending over the same FileHandle, for stderr
    /// specifically use this instead of calling `observePipe(stderr:)`.
    private func observeStderrForFailureAnalysis(
        _ pipe: Pipe,
        queue: DispatchQueue,
        accumulator: StderrAccumulator
    ) {
        let handle = pipe.fileHandleForReading
        queue.async {
            while true {
                let data = handle.availableData
                if data.isEmpty { break }
                accumulator.append(data)
                if let text = String(data: data, encoding: .utf8) {
                    Task { @MainActor in
                        self.appendLog(text)
                    }
                }
            }
        }
    }

    /// Health-check loop for the process started by `attemptStart()`.
    /// Touches `status` / `process` / `processPort` only while the start generation token is
    /// current (`currentStartGeneration == generation`). Prevents an old-generation task from
    /// overwriting new state after a stop or variant switch.
    private func runHealthCheck(proc: Process, port: Int, generation: UUID, startedAt: Date) async {
        for _ in 0 ..< 60 {
            try? await Task.sleep(nanoseconds: 500_000_000)
            // Exit immediately if our generation has been invalidated (after stop / variant switch).
            guard currentStartGeneration == generation else {
                appendLog("[server] health-check task for gen=\(generation.uuidString.prefix(8)) is stale, exiting")
                return
            }
            if await checkHealth(port: port) {
                guard currentStartGeneration == generation else { return }
                status = .running(port: port)
                appendLog("[server] running on port \(port)")
                consecutiveStartFailures = 0
                // On success, clear backoff / failure reason.
                appSettings.settings.auxiliaryStartBackoffUntil = nil
                appSettings.settings.auxiliaryLastStartFailureReason = nil
                appSettings.save()
                return
            }
            if proc.isRunning == false {
                guard currentStartGeneration == generation else { return }
                let elapsed = Date().timeIntervalSince(startedAt)
                // Death within 2 seconds still leaves port-race suspicion, but `attemptStart()`
                // should have already caught it via the 50ms sync check, so reaching here is a
                // different problem.
                process = nil
                processPort = nil
                currentStartGeneration = nil
                recordStartFailure(reason: L10n.serverStartErrorExitedImmediatelyElapsed(elapsed))
                return
            }
        }
        // 30-second timeout — the process is alive but /health isn't responding.
        // To avoid leaving a half-broken state, **kill** the process before tearing down
        // the state (codex review observation 8).
        guard currentStartGeneration == generation else { return }
        let pid = proc.processIdentifier
        proc.terminate()
        try? await Task.sleep(nanoseconds: 200_000_000)
        if proc.isRunning {
            kill(pid, SIGKILL)
        }
        process = nil
        processPort = nil
        currentStartGeneration = nil
        recordStartFailure(reason: L10n.serverStartErrorHealthcheckTimeout(30))
    }

    func stopServer() {
        guard let proc = process else {
            if case .running = status { status = .stopped }
            return
        }
        process = nil
        processPort = nil
        // Invalidate the generation token to prevent a race where an in-progress
        // health-check Task re-establishes `.running` (codex review observation 8).
        currentStartGeneration = nil
        let pid = proc.processIdentifier
        DispatchQueue.global(qos: .userInitiated).async {
            guard proc.isRunning else { return }
            proc.terminate()
            var countdown = 50
            while proc.isRunning, countdown > 0 {
                Thread.sleep(forTimeInterval: 0.1)
                countdown -= 1
            }
            if proc.isRunning {
                kill(pid, SIGKILL)
            }
        }
        status = .stopped
        appendLog("[server] stopped")
    }

    /// Synchronous version — for situations like `applicationWillTerminate` or
    /// `setVariant()` where the child process must definitely be terminated before returning.
    func stopServerSync(timeout: TimeInterval = 2.0) {
        guard let proc = process else { return }
        process = nil
        processPort = nil
        // Generation token invalidation is the same as `stopServer()`.
        currentStartGeneration = nil
        status = .stopped
        let pid = proc.processIdentifier
        guard proc.isRunning else { return }
        proc.terminate()
        let deadline = Date().addingTimeInterval(timeout)
        while proc.isRunning, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        if proc.isRunning {
            kill(pid, SIGKILL)
        }
    }

    // MARK: - Health

    private func checkHealth(port: Int) async -> Bool {
        guard let url = URL(string: "http://127.0.0.1:\(port)/health") else { return false }
        var req = URLRequest(url: url)
        req.timeoutInterval = 1.0
        do {
            let (_, response) = try await URLSession.shared.data(for: req)
            if let http = response as? HTTPURLResponse {
                return (200 ... 299).contains(http.statusCode)
            }
        } catch {
            return false
        }
        return false
    }

    // MARK: - Failure tracking

    /// Records a start failure and transitions status to `.error` or `.backoffCoolingDown`.
    /// On reaching the threshold, set `.backoffCoolingDown` immediately so "why it won't
    /// start" is visible right there in the UI (codex review observation 3).
    /// Callers don't overwrite `status` with another value afterward (status is finalized here).
    private func recordStartFailure(reason: String) {
        consecutiveStartFailures += 1
        appSettings.settings.auxiliaryLastStartFailureReason = reason
        if consecutiveStartFailures >= Self.backoffFailureThreshold {
            let until = Date().addingTimeInterval(Self.backoffDuration)
            appSettings.settings.auxiliaryStartBackoffUntil = until
            appendLog("[server] entering backoff until \(until) after \(consecutiveStartFailures) failures")
            status = .backoffCoolingDown(until: until)
        } else {
            status = .error(reason)
        }
        appSettings.save()
    }

    // MARK: - Port probe

    /// Returns the first port in the given range that can bind to TCP/127.0.0.1.
    /// Bind succeeds → immediately close to release → llama-server is expected to rebind
    /// right after. This probe-then-bind has a short race window, but it's plenty practical
    /// under the single-user assumption of a local dev machine. Unlike `clearPort`-style
    /// killing of other processes, it has zero side effects (codex review H4).
    private static func findFreePort(in range: ClosedRange<Int>, excluding: Set<Int> = []) -> Int? {
        for port in range where !excluding.contains(port) && isPortFree(port) {
            return port
        }
        return nil
    }

    private static func isPortFree(_ port: Int) -> Bool {
        let sock = socket(AF_INET, SOCK_STREAM, 0)
        guard sock >= 0 else { return false }
        defer { close(sock) }

        var reuse: Int32 = 1
        _ = setsockopt(
            sock, SOL_SOCKET, SO_REUSEADDR,
            &reuse, socklen_t(MemoryLayout<Int32>.size)
        )

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(port).bigEndian
        // 127.0.0.1 (INADDR_LOOPBACK) in network byte order.
        addr.sin_addr = in_addr(s_addr: in_addr_t(0x7F00_0001).bigEndian)

        let len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let result = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(sock, sa, len)
            }
        }
        return result == 0
    }

    // MARK: - Log helpers

    private func observePipe(_ pipe: Pipe, queue: DispatchQueue) {
        let handle = pipe.fileHandleForReading
        queue.async {
            while true {
                let data = handle.availableData
                if data.isEmpty { break }
                if let text = String(data: data, encoding: .utf8) {
                    Task { @MainActor in
                        self.appendLog(text)
                    }
                }
            }
        }
    }

    private func appendLog(_ text: String) {
        logBuffer.append(text)
    }

    private func publishDownloadProgress(_ progress: Double) {
        let now = Date()
        let elapsed = now.timeIntervalSince(lastProgressPublishAt)
        if progress >= 1.0 || elapsed >= Self.progressPublishInterval {
            status = .downloading(progress: progress)
            lastProgressPublishAt = now
        }
    }

    private func auxiliaryServerLogURL() -> URL {
        let logsDir = PathResolver.baseDirectoryURL(for: appSettings.settings)
            .appendingPathComponent("logs")
        if !FileManager.default.fileExists(atPath: logsDir.path) {
            try? FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)
        }
        return logsDir.appendingPathComponent("auxiliary-server.log")
    }
}

// MARK: - Stderr accumulator

/// An stderr accumulation buffer used within `attemptStart()` to **diagnose the cause of
/// death** when the process dies right after startup. If it contains an
/// `address already in use` type message → `.portRaceLost`; otherwise (lack of execute
/// permission, corrupt model, argument error, etc.) → `.hardFailure` (codex review fix 6).
///
/// Concurrency: stderr pipe reading runs on a background DispatchQueue, so append and read
/// are on separate threads. Atomicity is ensured with `NSLock`.
///
/// Lifetime: once `attemptStart()`'s 100ms diagnosis is done, call `disable()`, after which
/// `append(_:)` is a no-op and the internal `Data` is freed too. Without this, the
/// long-running llama-server's full stderr history is retained and memory grows monotonically
/// (codex review fix 8). Even after `disable()`, the reader loop keeps streaming to the UI
/// log via `appendLog(text)`, so UX is unaffected.
private final class StderrAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private var active = true

    func append(_ chunk: Data) {
        lock.lock()
        if active {
            data.append(chunk)
        }
        lock.unlock()
    }

    func snapshotText() -> String {
        lock.lock()
        let snapshot = data
        lock.unlock()
        return String(data: snapshot, encoding: .utf8) ?? ""
    }

    /// Call once the startup determination is done. Discards subsequent `append`s and frees
    /// the already-accumulated `Data`. State can be checked externally via `isActive()`.
    func disable() {
        lock.lock()
        active = false
        data = Data()
        lock.unlock()
    }
}

// MARK: - Download delegate

/// Functionally the same as `DownloadDelegate` under EmbeddingServerService, but placed as a
/// separate class per the "copy-first, extract-later" policy (codex review M1). Intended to
/// be unified as `ModelDownloader` when the third utility appears.
private final class AuxiliaryDownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    let destinationURL: URL
    let onProgress: @Sendable (Double) -> Void
    let onComplete: @Sendable (Result<Void, AuxiliaryDownloadFailure>) -> Void

    init(
        destinationURL: URL,
        onProgress: @escaping @Sendable (Double) -> Void,
        onComplete: @escaping @Sendable (Result<Void, AuxiliaryDownloadFailure>) -> Void
    ) {
        self.destinationURL = destinationURL
        self.onProgress = onProgress
        self.onComplete = onComplete
    }

    func urlSession(
        _: URLSession,
        downloadTask _: URLSessionDownloadTask,
        didWriteData _: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        if totalBytesExpectedToWrite > 0 {
            onProgress(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
        }
    }

    func urlSession(
        _: URLSession,
        downloadTask _: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        do {
            if FileManager.default.fileExists(atPath: destinationURL.path) {
                try FileManager.default.removeItem(at: destinationURL)
            }
            try FileManager.default.moveItem(at: location, to: destinationURL)
            onComplete(.success(()))
        } catch {
            onComplete(.failure(.moveFailed(error.localizedDescription)))
        }
    }

    func urlSession(
        _: URLSession,
        task _: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        if let error {
            onComplete(.failure(.networkError(error.localizedDescription)))
        }
    }
}

enum AuxiliaryDownloadFailure: Error {
    case moveFailed(String)
    case networkError(String)

    var description: String {
        switch self {
        case let .moveFailed(msg): L10n.auxDownloadErrorMoveFailed(msg)
        case let .networkError(msg): L10n.auxDownloadErrorNetwork(msg)
        }
    }
}
