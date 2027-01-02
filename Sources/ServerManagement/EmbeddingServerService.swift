import Foundation
import Model
import Storage
import Utility

public enum EmbeddingServerStatus: Equatable, Sendable {
    case disabled // SemanticSearchState != .enabled
    case modelMissing // model file not yet downloaded
    case downloading(progress: Double)
    case downloadFailed(String)
    case stopped
    case starting
    case running
    case error(String)
}

public enum EmbeddingServerStartError: LocalizedError, Equatable, Sendable {
    case binaryMissing
    case exitedImmediately
    case healthcheckTimeout(Int)
    case startFailed(String)
    case portInUse(ServerPort.Holder)

    /// Localization hook. The app target installs an `L10n`-backed renderer at
    /// launch; this module can't reach the app's string catalog, so it ships the
    /// English text below as the fallback.
    public nonisolated(unsafe) static var messageProvider: (@Sendable (EmbeddingServerStartError) -> String?)?

    public var errorDescription: String? {
        if let localized = Self.messageProvider?(self) { return localized }
        switch self {
        case .binaryMissing: return "Embedding binary is missing"
        case .exitedImmediately: return "Server process exited immediately after launch"
        case let .healthcheckTimeout(sec): return "Server failed to respond to health checks within \(sec) seconds"
        case let .startFailed(msg): return "Failed to start server: \(msg)"
        case let .portInUse(holder): return ServerPort.inUseMessage(holder)
        }
    }
}

/// Lifecycle management for the embeddings-only llama-server process.
///
/// Runs resident on a separate port (8081) from the chat llama.cpp and is
/// called by `SemanticIndexService` via `/v1/embeddings`. If the model file
/// is missing, it is auto-downloaded from HuggingFace.
@MainActor
public final class EmbeddingServerService: ObservableObject {
    public static var shared: EmbeddingServerService {
        get {
            if let instance = _shared { return instance }
            let instance = EmbeddingServerService(settingsProvider: defaultSettingsProvider?())
            _shared = instance
            return instance
        }
        set {
            _shared = newValue
        }
    }

    private static var _shared: EmbeddingServerService?

    /// Settings source used when `shared` has to create the instance itself.
    /// See `ConfigService.defaultSettingsProvider` for why this exists.
    public nonisolated(unsafe) static var defaultSettingsProvider: (@MainActor @Sendable () -> any AppSettingsProviding)?

    public nonisolated static let port = 8081

    @Published public private(set) var status: EmbeddingServerStatus = .disabled
    @Published public private(set) var lastError: String?

    /// Log lines are split out into `logBuffer` so they don't fire the
    /// service's own `@Published`. This keeps upper Views that only care about
    /// status (e.g. during embedding model download) from being re-evaluated
    /// on log flushes.
    public let logBuffer = LogBuffer(flushInterval: 0.15, maxLines: 100)

    private var process: Process?
    private var downloadTask: URLSessionDownloadTask?
    private var downloadDelegate: DownloadDelegate?

    /// The URLSession delegate calls didWriteData at tens of Hz, so publishing
    /// `status = .downloading(progress:)` on every call hammers the
    /// `EmbeddingServerCard` parent grid. Throttle by dropping updates faster
    /// than 100ms, while always letting the final completion value (>= 1.0)
    /// through.
    private var lastProgressPublishAt: Date = .distantPast
    private static let progressPublishInterval: TimeInterval = 0.1

    private let settingsProvider: (any AppSettingsProviding)?

    public init(settingsProvider: (any AppSettingsProviding)? = nil) {
        self.settingsProvider = settingsProvider
        refreshStatus()
    }

    // MARK: - Public API

    public func refreshStatus() {
        let settings = settingsProvider?.settings ?? AppSettings.default
        if settings.semanticSearchState != .enabled {
            status = .disabled
            return
        }
        let modelURL = PathResolver.embeddingModelURL(for: settings)
        if !FileManager.default.fileExists(atPath: modelURL.path) {
            if status != .downloading(progress: 0), case .downloading = status {
                // keep as-is while download is in progress
            } else if case .downloadFailed = status {
                // preserve the failed state
            } else {
                status = .modelMissing
            }
            return
        }
        if process?.isRunning == true {
            status = .running
        } else {
            status = .stopped
        }
    }

    /// Called when the user approves "enable". Switches state to `.enabled`
    /// and immediately starts downloading if the model is missing.
    /// Called when the user approves "enable". Switches state to `.enabled`
    /// and immediately starts downloading if the model is missing.
    public func enable() async {
        if let settingsProvider {
            settingsProvider.settings.semanticSearchState = .enabled
            settingsProvider.save()
        }
        refreshStatus()
        if case .modelMissing = status {
            await downloadModel()
        }
    }

    /// Called when the user chooses "don't use".
    public func decline() {
        stopServer()
        if let settingsProvider {
            settingsProvider.settings.semanticSearchState = .declined
            settingsProvider.save()
        }
        status = .disabled
    }

    /// Switches the model variant. If the new variant's file is missing,
    /// prompts a download.
    public func setVariant(_ variant: EmbeddingModelVariant) async {
        let wasRunning = (status == .running)
        if wasRunning { stopServer() }
        if let settingsProvider {
            settingsProvider.settings.embeddingModelVariant = variant
            settingsProvider.save()
        }
        refreshStatus()
        if case .modelMissing = status {
            await downloadModel()
        }
        if wasRunning, case .stopped = status {
            startServer()
        }
    }

    /// Switches between GPU and CPU, restarting the server if it is running.
    public func setDevice(_ device: EmbeddingDevice) {
        guard let settingsProvider, settingsProvider.settings.embeddingDevice != device else { return }
        let wasRunning = (status == .running)
        if wasRunning { stopServer() }
        settingsProvider.settings.embeddingDevice = device
        settingsProvider.save()
        if wasRunning { startServer() }
    }

    public func cancelDownload() {
        downloadTask?.cancel()
        downloadTask = nil
        downloadDelegate = nil
        refreshStatus()
    }

    public func deleteModel() {
        stopServer()
        let settings = settingsProvider?.settings ?? AppSettings.default
        let url = PathResolver.embeddingModelURL(for: settings)
        try? FileManager.default.removeItem(at: url)
        refreshStatus()
    }

    // MARK: - Download

    public func downloadModel() async {
        let settings = settingsProvider?.settings ?? AppSettings.default
        let variant = settings.embeddingModelVariant
        let destinationURL = PathResolver.embeddingModelURL(for: settings)

        let dir = PathResolver.embeddingsDirectoryURL(for: settings)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        // Reset the throttler when starting a new download so the first
        // progress event isn't dropped.
        lastProgressPublishAt = .distantPast
        status = .downloading(progress: 0)
        appendLog("Downloading \(variant.fileName) from \(variant.downloadURL.host ?? "")")

        await withCheckedContinuation { continuation in
            let delegate = DownloadDelegate(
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

    nonisolated static func launchArguments(modelPath: String, device: EmbeddingDevice) -> [String] {
        let gpuLayers = switch device {
        case .gpu: "99"
        case .cpu: "0"
        }
        return [
            "-m", modelPath,
            "--port", String(port),
            "--embeddings",
            "--threads", "4",
            "--n-gpu-layers", gpuLayers,
            "--ctx-size", "8192",
            // llama-server's default batch / ubatch is 2048 / 512, and input
            // longer than the latter is rejected with 500 ("input (N) is too
            // large to process. increase the physical batch size"). Our chunks
            // reach `maxChunkChars=12*1024` ≈ ~2k tokens, so broaden these to
            // match ctx-size and guarantee one chunk is always processed in
            // one batch.
            "--batch-size", "8192",
            "--ubatch-size", "8192"
        ]
    }

    public func startServer() {
        guard process?.isRunning != true else { return }
        let settings = settingsProvider?.settings ?? AppSettings.default
        guard settings.semanticSearchState == .enabled else { return }

        let modelURL = PathResolver.embeddingModelURL(for: settings)
        guard FileManager.default.fileExists(atPath: modelURL.path) else {
            status = .modelMissing
            return
        }

        let serverURL = CommandLineBuilder.llamaServerPath
        guard FileManager.default.fileExists(atPath: serverURL.path) else {
            status = .error(EmbeddingServerStartError.binaryMissing.errorDescription ?? "Binary missing")
            return
        }

        // Keeps the health task of an exited server from overwriting what follows.
        process = nil
        if let holder = ServerPort.reclaim(Self.port) {
            let error = EmbeddingServerStartError.portInUse(holder)
            let message = error.errorDescription ?? ServerPort.inUseMessage(holder)
            status = .error(message)
            appendLog("[server] \(message)")
            return
        }

        let proc = Process()
        proc.executableURL = serverURL
        proc.arguments = Self.launchArguments(modelPath: modelURL.path, device: settings.embeddingDevice)
        proc.environment = ServerPort.environment(for: Self.port)

        let queue = DispatchQueue(label: "embedding-server-pipe", attributes: .concurrent)
        let stdout = Pipe()
        let stderr = Pipe()
        proc.standardOutput = stdout
        proc.standardError = stderr

        observePipe(stdout, queue: queue)
        observePipe(stderr, queue: queue)

        do {
            try proc.run()
            process = proc
            status = .starting
            appendLog("[server] starting on port \(Self.port) with \(modelURL.lastPathComponent)")

            Task { @MainActor in
                for _ in 0 ..< 30 {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    // Stopped or replaced: the result is no longer this task's.
                    guard self.process === proc else { return }
                    let healthy = await self.checkHealth()
                    guard self.process === proc else { return }
                    // Another server may be answering if this one lost the port.
                    if healthy, proc.isRunning {
                        self.status = .running
                        self.appendLog("[server] running")
                        return
                    }
                    if proc.isRunning == false {
                        self.status = .error(EmbeddingServerStartError.exitedImmediately.errorDescription ?? "Exited immediately")
                        self.process = nil
                        return
                    }
                }
                guard self.process === proc else { return }
                self.status = .error(EmbeddingServerStartError.healthcheckTimeout(15).errorDescription ?? "Healthcheck timeout")
            }
        } catch {
            status = .error(EmbeddingServerStartError.startFailed(error.localizedDescription).errorDescription ?? error.localizedDescription)
            process = nil
        }
    }

    public func stopServer() {
        guard let proc = process else {
            if case .running = status { status = .stopped }
            return
        }
        process = nil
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

    /// Synchronous variant — for cases like `applicationWillTerminate` where we
    /// must reliably terminate the child process before returning. `stopServer`'s
    /// async dispatch risks losing the race against app exit and leaving an
    /// orphaned process.
    public func stopServerSync(timeout: TimeInterval = 2.0) {
        guard let proc = process else { return }
        process = nil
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

    private func checkHealth() async -> Bool {
        guard let url = URL(string: "http://127.0.0.1:\(Self.port)/health") else { return false }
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

    /// Throttles progress publishing. Drops updates within 100ms, but always
    /// lets completion (>= 1.0) through.
    private func publishDownloadProgress(_ progress: Double) {
        let now = Date()
        let elapsed = now.timeIntervalSince(lastProgressPublishAt)
        if progress >= 1.0 || elapsed >= Self.progressPublishInterval {
            status = .downloading(progress: progress)
            lastProgressPublishAt = now
        }
    }
}

// MARK: - Download delegate

private final class DownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    let destinationURL: URL
    let onProgress: @Sendable (Double) -> Void
    let onComplete: @Sendable (Result<Void, DownloadFailure>) -> Void

    init(
        destinationURL: URL,
        onProgress: @escaping @Sendable (Double) -> Void,
        onComplete: @escaping @Sendable (Result<Void, DownloadFailure>) -> Void
    ) {
        self.destinationURL = destinationURL
        self.onProgress = onProgress
        self.onComplete = onComplete
    }

    func urlSession(
        _: URLSession,
        downloadTask _: URLSessionDownloadTask,
        didWriteData _: Int64,
        totalBytesWritten written: Int64,
        totalBytesExpectedToWrite expected: Int64
    ) {
        if expected > 0 {
            onProgress(Double(written) / Double(expected))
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
            onComplete(.failure(.message(error.localizedDescription)))
        }
    }

    func urlSession(_: URLSession, task _: URLSessionTask, didCompleteWithError error: Error?) {
        if let error = error as NSError?, error.code != NSURLErrorCancelled {
            onComplete(.failure(.message(error.localizedDescription)))
        }
    }
}

private enum DownloadFailure: Error {
    case message(String)

    var description: String {
        switch self {
        case let .message(s): return s
        }
    }
}

extension Result where Failure == DownloadFailure {
    var failureMessage: String? {
        if case let .failure(f) = self {
            switch f {
            case let .message(s): return s
            }
        }
        return nil
    }
}
