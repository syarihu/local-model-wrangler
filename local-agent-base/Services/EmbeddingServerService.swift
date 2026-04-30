import Foundation

enum EmbeddingServerStatus: Equatable {
    case disabled // SemanticSearchState != .enabled
    case modelMissing // モデルファイルが未ダウンロード
    case downloading(progress: Double)
    case downloadFailed(String)
    case stopped
    case starting
    case running
    case error(String)
}

/// 埋め込みサーバーの GPU/CPU 切替モード。
/// 普段は `.cpu` で常駐し (チャット側 GPU と取り合わない)、フルインデックス
/// 実行時のみ `.gpu` に昇格させて高速化する。
enum EmbeddingMode {
    case cpu
    case gpu
}

/// 埋め込み専用 llama-server プロセスのライフサイクル管理。
///
/// チャット用 llama.cpp とは別ポート (8081) で常駐し、`/v1/embeddings` 経由
/// で `SemanticIndexService` から呼ばれる。モデルファイルが無ければ
/// HuggingFace から自動ダウンロードする。
@MainActor
class EmbeddingServerService: ObservableObject {
    static let shared = EmbeddingServerService()

    static let port = 8081

    @Published private(set) var status: EmbeddingServerStatus = .disabled
    @Published private(set) var mode: EmbeddingMode = .cpu
    @Published private(set) var lastError: String?
    @Published private(set) var logLines: [String] = []

    private var process: Process?
    private var downloadTask: URLSessionDownloadTask?
    private var downloadDelegate: DownloadDelegate?

    private let appSettings = AppSettingsService.shared

    init() {
        refreshStatus()
    }

    // MARK: - Public API

    func refreshStatus() {
        let settings = appSettings.settings
        if settings.semanticSearchState != .enabled {
            status = .disabled
            return
        }
        let modelURL = PathResolver.embeddingModelURL(for: settings)
        if !FileManager.default.fileExists(atPath: modelURL.path) {
            if status != .downloading(progress: 0), case .downloading = status {
                // 進捗中はそのまま
            } else if case .downloadFailed = status {
                // 失敗状態は維持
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

    /// ユーザーが「有効化」を承認したときに呼ぶ。状態を `.enabled` に切り替えて
    /// モデルが無ければ即ダウンロードを開始する。
    func enable() async {
        appSettings.settings.semanticSearchState = .enabled
        appSettings.save()
        refreshStatus()
        if case .modelMissing = status {
            await downloadModel()
        }
    }

    /// ユーザーが「使わない」を選んだとき。
    func decline() {
        stopServer()
        appSettings.settings.semanticSearchState = .declined
        appSettings.save()
        status = .disabled
    }

    /// モデル variant を切り替える。新 variant のファイルが無ければダウンロードを促す。
    func setVariant(_ variant: EmbeddingModelVariant) async {
        let wasRunning = (status == .running)
        if wasRunning { stopServer() }
        appSettings.settings.embeddingModelVariant = variant
        appSettings.save()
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
        let url = PathResolver.embeddingModelURL(for: appSettings.settings)
        try? FileManager.default.removeItem(at: url)
        refreshStatus()
    }

    // MARK: - Download

    func downloadModel() async {
        let settings = appSettings.settings
        let variant = settings.embeddingModelVariant
        let destinationURL = PathResolver.embeddingModelURL(for: settings)

        let dir = PathResolver.embeddingsDirectoryURL(for: settings)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        status = .downloading(progress: 0)
        appendLog("Downloading \(variant.fileName) from \(variant.downloadURL.host ?? "")")

        await withCheckedContinuation { continuation in
            let delegate = DownloadDelegate(
                destinationURL: destinationURL,
                onProgress: { [weak self] progress in
                    Task { @MainActor in
                        self?.status = .downloading(progress: progress)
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
                            // 完了したらすぐ起動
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

    func startServer(mode: EmbeddingMode = .cpu) {
        guard process?.isRunning != true else { return }
        let settings = appSettings.settings
        guard settings.semanticSearchState == .enabled else { return }

        let modelURL = PathResolver.embeddingModelURL(for: settings)
        guard FileManager.default.fileExists(atPath: modelURL.path) else {
            status = .modelMissing
            return
        }

        let serverURL = CommandLineBuilder.llamaServerPath
        guard FileManager.default.fileExists(atPath: serverURL.path) else {
            status = .error("llama-server バイナリが見つかりません。サーバー管理から llama.cpp をビルドしてください")
            return
        }

        clearPort(Self.port)

        // モード別の `--n-gpu-layers`。GPU モードは Metal にフル offload して
        // フルインデックスを高速化、CPU モードはチャット側 Metal と取り合わない。
        let nGpuLayers: String = (mode == .gpu) ? "999" : "0"
        self.mode = mode

        let proc = Process()
        proc.executableURL = serverURL
        proc.arguments = [
            "-m", modelURL.path,
            "--port", String(Self.port),
            "--embeddings",
            "--threads", "4",
            "--n-gpu-layers", nGpuLayers,
            "--ctx-size", "8192"
        ]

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
            appendLog("[server] starting on port \(Self.port) with \(modelURL.lastPathComponent) (mode: \(mode == .gpu ? "GPU" : "CPU"))")

            // 軽くヘルスチェックして running に遷移
            Task { @MainActor in
                for _ in 0 ..< 30 {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    if await self.checkHealth() {
                        self.status = .running
                        self.appendLog("[server] running")
                        return
                    }
                    if proc.isRunning == false {
                        self.status = .error("起動直後にプロセスが終了しました")
                        self.process = nil
                        return
                    }
                }
                self.status = .error("起動から 15 秒経ってもヘルスチェックが通りませんでした")
            }
        } catch {
            status = .error("起動に失敗しました: \(error.localizedDescription)")
            process = nil
        }
    }

    /// 指定モードへの切替が必要な場合のみ stop → start し、ヘルスチェックが通る
    /// (もしくはエラー確定する) まで await する。フルインデックス開始/終了の
    /// タイミングで `SemanticIndexService` から呼ぶ。
    func restartInMode(_ mode: EmbeddingMode, healthTimeout: TimeInterval = 30) async {
        let needsRestart = (process?.isRunning != true) || self.mode != mode
        if !needsRestart { return }

        if process?.isRunning == true {
            stopServer()
            // stopServer() は内部で async dispatch して terminate するので、
            // 子プロセスが実際に消えるまで少し待つ。port が握られたままだと
            // 直後の startServer の bind が失敗する。
            try? await Task.sleep(nanoseconds: 800_000_000)
        }

        startServer(mode: mode)

        let deadline = Date().addingTimeInterval(healthTimeout)
        while Date() < deadline {
            try? await Task.sleep(nanoseconds: 300_000_000)
            if status == .running { return }
            if case .error = status { return }
        }
    }

    func stopServer() {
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

    /// 同期版 — `applicationWillTerminate` 等、戻る前に確実に子プロセスを
    /// 終了させたい場面用。`stopServer` の async dispatch だとアプリ終了に
    /// レースで負けて孤立プロセスが残るリスクがあるため。
    func stopServerSync(timeout: TimeInterval = 2.0) {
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
        let lines = text.components(separatedBy: .newlines)
        for line in lines where !line.isEmpty {
            logLines.append(line)
        }
        if logLines.count > 100 {
            logLines = Array(logLines.suffix(100))
        }
    }

    private func clearPort(_ port: Int) {
        let proc = Process()
        proc.executableURL = URL(filePath: "/bin/bash")
        proc.arguments = ["-c", "lsof -ti :\(port) | xargs kill -9 2>/dev/null; echo cleared"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        try? proc.run()
        proc.waitUntilExit()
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
