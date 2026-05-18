import Darwin
import Foundation

enum AuxiliaryServerStatus: Equatable {
    case disabled // AuxiliaryLLMState != .enabled
    case modelMissing // モデルファイルが未ダウンロード
    case downloading(progress: Double)
    case downloadFailed(String)
    case stopped
    case starting
    /// 動的に取得したポートを `running` に同梱して、`currentBaseURL()` で
    /// `127.0.0.1:port` を組み立てられるようにする。固定 8082 ではないので
    /// 必須 (codex review H4)。
    case running(port: Int)
    case error(String)
    /// 連続起動失敗で再起動が抑制されている状態。`until` を過ぎるまで
    /// `refreshStatus()` は自動 start を skip する (codex review M4)。
    case backoffCoolingDown(until: Date)
}

/// 補助 LLM (タイトル生成等) 専用 llama-server プロセスのライフサイクル管理。
///
/// メインチャット (port 8080) と意味検索 (port 8081) とは独立した第 3 のサーバー。
/// CPU 専用起動 (`--n-gpu-layers 0`) でメインチャットの GPU と KV cache に一切
/// 干渉しないことを保証する。`EmbeddingServerService` のパターンを踏襲しつつ:
///
/// - **動的ポート probe** (8082-8090): 既使用なら別ポートに自動回避し、他プロセスを
///   `kill -9` で殺さない (codex review H4)。
/// - **backoff**: 連続起動失敗時はクールダウンに入り、無限再起動ループを防ぐ
///   (codex review M4)。
/// - **`--jinja` + `--alias`**: Gemma 3 の chat template を model metadata から取り、
///   `model: gemma-3-4b-it` の文字列は alias で固定する (codex review M3)。
///
/// 「copy-first, extract-later」方針: `EmbeddingServerService` との重複は意図的に
/// 許容する。3 本目の utility が出るタイミングで `ProcessLauncher` /
/// `ModelDownloader` / `HealthCheck` の共通基底を抽出する。
@MainActor
class AuxiliaryLLMService: ObservableObject {
    static let shared = AuxiliaryLLMService()

    /// 動的ポート probe の探索範囲。8082 を第一候補に、8090 までフォールバック。
    /// 全部塞がっていたら `.error` で停止する (他プロセスは殺さない)。
    static let portProbeRange: ClosedRange<Int> = 8082 ... 8090

    /// 連続起動失敗の閾値とクールダウン期間。
    /// 3 回連続失敗 → 1 時間 backoff。
    private static let backoffFailureThreshold = 3
    private static let backoffDuration: TimeInterval = 3600

    @Published private(set) var status: AuxiliaryServerStatus = .disabled
    @Published private(set) var lastError: String?

    /// log 行は service 本体の `@Published` を発火させないよう `logBuffer` 側に
    /// 切り出している。Embedding と同じ理由 (UI 親グリッドの再評価を抑制)。
    let logBuffer = LogBuffer(flushInterval: 0.15, maxLines: 100)

    private var process: Process?
    private var processPort: Int?
    private var downloadTask: URLSessionDownloadTask?
    private var downloadDelegate: AuxiliaryDownloadDelegate?

    /// `startServer()` が起動するたびに新しい UUID を割り当てる「起動世代」トークン。
    /// 同時に走り得る health-check Task に世代を持たせて、自分の世代が `process` /
    /// `processPort` と一致しないなら状態書き込みを skip する。
    /// codex review (observation 8) で、停止後に古い health-check が
    /// `.running` を立て直すレース、変種切替で旧プロセスが残ったまま新プロセスを
    /// 立てるレースが指摘されたので、世代で識別して防ぐ。
    private var currentStartGeneration: UUID?

    /// 直近の連続起動失敗回数 (in-memory)。`startServer()` が成功すると 0 にリセット。
    /// 永続化はしない (アプリ再起動時はカウントを忘れる)。永続化されるのは
    /// `auxiliaryStartBackoffUntil` の方で、こちらは backoff 期限が経過するまで
    /// refreshStatus が `.backoffCoolingDown` を返す根拠になる。
    private var consecutiveStartFailures: Int = 0

    /// 「ポート競合で即死」したケースを backoff カウントに積まずに、次のポートで
    /// 再 probe するためのリトライ上限。`startServer()` 内のローカルループ用。
    /// codex review (observation 2): probe → close → llama-server bind の窓で
    /// 他プロセスが奪うレースは構成不備ではないので、過剰反応を避ける。
    private static let portRaceRetryLimit = 3
    private static let portRaceEarlyExitThreshold: TimeInterval = 2.0

    /// URLSession の delegate が高頻度で didWriteData を呼ぶときの publish 抑制。
    /// Embedding と同じ 100ms スロットル。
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
        // backoff 期間中は自動 start を抑制し、UI 上にもクールダウンを見せる。
        if let until = settings.auxiliaryStartBackoffUntil, until > Date() {
            status = .backoffCoolingDown(until: until)
            return
        }
        let modelURL = PathResolver.auxiliaryModelURL(for: settings)
        if !FileManager.default.fileExists(atPath: modelURL.path) {
            if case .downloading = status {
                // 進捗中はそのまま
            } else if case .downloadFailed = status {
                // 失敗状態は維持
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

    /// ユーザーが「有効化」を承認したとき。状態を `.enabled` に切り替えて
    /// モデルが無ければ即ダウンロード、あれば即起動する。
    func enable() async {
        appSettings.settings.auxiliaryLLMState = .enabled
        // 「使う」を明示した時点で過去のバックオフはクリア。再試行 1 セットを許す。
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

    /// ユーザーが「使わない」を選んだとき。
    func decline() {
        stopServer()
        appSettings.settings.auxiliaryLLMState = .declined
        appSettings.save()
        status = .disabled
    }

    /// モデル variant を切り替える。新 variant のファイルが無ければダウンロードを促す。
    /// 旧プロセスは `stopServerSync()` で**確実に終了を待つ**: codex review
    /// (observation 8) で、`stopServer()` の非同期終了を待たずに新プロセスを起動
    /// すると旧プロセスが残留するレースが指摘されたため。
    func setVariant(_ variant: AuxiliaryModelVariant) async {
        let wasRunning = if case .running = status { true } else { false }
        if wasRunning { stopServerSync() }
        appSettings.settings.auxiliaryModelVariant = variant
        // variant 切替は「使い始める動機」が明確なので backoff もリセット。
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

    /// バックオフを手動でリセットする。UI 上の「今すぐ再試行」ボタンから呼ぶ。
    /// codex review M4 の指摘した「永遠に復帰しないリスク」への手動エスケープ。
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

    /// `.running(port:)` のときだけ非 nil。ChatService 等がタイトル生成リクエストの
    /// 宛先 URL を組み立てるのに使う。
    func currentBaseURL() -> URL? {
        guard case let .running(port) = status else { return nil }
        return URL(string: "http://127.0.0.1:\(port)/v1/chat/completions")
    }

    /// 「使えるモデル名」。`/v1/chat/completions` の `model` フィールドに渡す値。
    /// llama-server の `--alias` と一致させる。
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

    func startServer() {
        guard process?.isRunning != true else { return }
        let settings = appSettings.settings
        guard settings.auxiliaryLLMState == .enabled else { return }

        // backoff 中は自動起動しない。`resetBackoff()` 経由で意図的に override されない
        // 限り、ここで諦める。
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
            recordStartFailure(reason: "llama-server バイナリが見つかりません。サーバー管理から llama.cpp をビルドしてください")
            return
        }

        // ポートレース再試行ループ (codex review observation 2):
        // `findFreePort` で確保した直後に他プロセスが奪ったケースは、起動失敗時刻
        // が著しく早い (< 2s) という性質を使って検出し、backoff カウントを進めず
        // に同一 `startServer()` 内で次ポートへ再 probe する。最大 3 回まで。
        var triedPorts: Set<Int> = []
        for _ in 0 ..< Self.portRaceRetryLimit {
            guard let port = Self.findFreePort(in: Self.portProbeRange, excluding: triedPorts) else {
                let msg = "ポート \(Self.portProbeRange.lowerBound)-\(Self.portProbeRange.upperBound) に空きがありません"
                recordStartFailure(reason: msg)
                return
            }
            triedPorts.insert(port)
            let raceOutcome = attemptStart(modelURL: modelURL, serverURL: serverURL, port: port)
            switch raceOutcome {
            case .startedAwaitingHealth:
                return // health-check Task に引き継ぐ
            case .portRaceLost:
                appendLog("[server] port \(port) was taken between probe and bind, retrying with a different port")
                continue // 次の port で再試行
            case .hardFailure:
                return // recordStartFailure 済み、リトライしない
            }
        }
        // ここまで来たら 3 回連続でポート race に負けた。これは構成異常なので
        // backoff に積んで報告する。
        recordStartFailure(reason: "ポート確保のレースが \(Self.portRaceRetryLimit) 回連続で失敗しました")
    }

    /// `startServer()` 1 回分のローカル試行結果。port race による即死は
    /// `recordStartFailure` を呼ばないので、呼び出し側でリトライ判断する。
    private enum AttemptStartOutcome {
        case startedAwaitingHealth // proc が起動、health-check Task に引き継いだ
        case portRaceLost // proc が 2 秒以内に死亡、ポート競合の可能性
        case hardFailure // 起動失敗、recordStartFailure 済み
    }

    /// 1 つのポート候補で実際に proc.run() してヘルスチェックを起動する。
    /// 起動世代トークン `currentStartGeneration` を新調して、後続の
    /// health-check Task が自分の世代と一致するかを判定できるようにする
    /// (codex review observation 8)。
    private func attemptStart(modelURL: URL, serverURL: URL, port: Int) -> AttemptStartOutcome {
        let alias = appSettings.settings.auxiliaryModelVariant.serverAlias
        let logFileURL = auxiliaryServerLogURL()

        let proc = Process()
        proc.executableURL = serverURL
        proc.arguments = [
            "-m", modelURL.path,
            "--port", String(port),
            "--threads", "4",
            "--n-gpu-layers", "0", // CPU 専用でメインチャットの GPU と取り合わない
            "--ctx-size", "2048", // タイトル生成専用。将来要約用途を増やす際は別途拡張
            "--parallel", "1",
            // TODO: template fallback。`--jinja` で model metadata の
            // chat template を使う方針だが、Gemma 3 系で template 解決が失敗する
            // ケースがあれば、stderr に "template" 系エラーを検知して
            // `--chat-template-file` 付きで 1 回だけ再起動する経路を入れる。
            // 現状は同梱 template ファイルが無いので未実装。
            "--jinja",
            "--alias", alias,
            "--log-file", logFileURL.path,
            "--metrics", // 観測性: /metrics エンドポイントを生やす
        ]

        let queue = DispatchQueue(label: "auxiliary-server-pipe", attributes: .concurrent)
        let stdout = Pipe()
        let stderr = Pipe()
        proc.standardOutput = stdout
        proc.standardError = stderr

        observePipe(stdout, queue: queue)
        // stderr は logBuffer に流すと同時に、起動直後の死因判別用 accumulator
        // にも貯める (codex review 修正 6)。`observePipe` を経由しないのは、
        // 同じ FileHandle を 2 箇所から読むと早い者勝ちで取り合うため。
        let stderrAccumulator = StderrAccumulator()
        observeStderrForFailureAnalysis(stderr, queue: queue, accumulator: stderrAccumulator)

        let generation = UUID()
        let startedAt = Date()

        do {
            try proc.run()
        } catch {
            recordStartFailure(reason: "起動に失敗しました: \(error.localizedDescription)")
            return .hardFailure
        }

        // try 成功直後にプロセスが死んでいる場合 (めったに起きないが) は
        // port race とは断定できないので hard failure 扱いにする。
        // ※ 「2 秒以内死亡」判定は health-check Task 側で行う方が状況を把握
        //   しやすいので、ここでは proc が起動した時点で sync は終わらせる。
        process = proc
        processPort = port
        currentStartGeneration = generation
        status = .starting
        appendLog("[server] starting on port \(port) with \(modelURL.lastPathComponent) (gen=\(generation.uuidString.prefix(8)))")

        // ヘルスチェックを別 Task で回す。タイムアウトは 4B モデルのロードを
        // 考慮して 30 秒 (= 0.5s * 60 回) と長めに取る。
        Task { @MainActor in
            await self.runHealthCheck(
                proc: proc,
                port: port,
                generation: generation,
                startedAt: startedAt
            )
        }
        // 同期的にはこの試行が「成功 / 早期死亡」のどちらに転ぶかまだ分からない。
        // 50ms 待って proc.isRunning が false になっているなら早期死亡。
        // 死因は stderr を読んで判別する: bind 競合なら `.portRaceLost` で次ポートへ、
        // それ以外 (実行権限不備・モデル破損・引数エラー等) は `.hardFailure` で
        // backoff カウンタに積む (codex review 修正 6)。
        Thread.sleep(forTimeInterval: 0.05)
        // どの分岐でも accumulator は不要になるので、戻る前に必ず disable して
        // long-running サーバーの stderr 履歴を抱え込まないようにする
        // (codex review 修正 8)。`disable()` は append を no-op に倒し、内部
        // Data も解放する。UI ログへの転送 (`appendLog`) は別経路なので影響しない。
        defer { stderrAccumulator.disable() }

        if !proc.isRunning {
            // stderr 出力がまだ flush されていない可能性があるので、もう一拍待つ。
            // 50ms 程度で llama-server 早期エラーは大体吐き切る。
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
            // 本当の起動失敗。stderr の最後の非空行 (or terminationStatus) を理由に。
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

    /// stderr の中に「アドレス競合」系メッセージが含まれていれば true。
    /// llama-server (経由する libsocket) の出力は OS 依存だが、macOS/Linux 双方で
    /// `address already in use` ないし `bind: ... address in use` が観測される。
    /// 念のため大小文字を無視した部分一致で判定する。
    private static func isBindRaceFailure(stderr: String) -> Bool {
        let lower = stderr.lowercased()
        return lower.contains("address already in use") ||
            lower.contains("address in use") ||
            lower.contains("eaddrinuse")
    }

    /// hard failure 時のレポート文字列。`stderr` の最後の非空行を「主因」として
    /// 拾い、無ければ termination status を出す。長すぎる出力は 240 字で切る。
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
        return "起動直後に終了しました (経過: \(String(format: "%.2f", elapsed))s, 詳細: \(detail))"
    }

    /// `observePipe` と同じ「fileHandle を background queue で読む」パターンだが、
    /// stderr 専用に **`StderrAccumulator` への蓄積** と `logBuffer` への両 sink を
    /// 行う。同じ FileHandle を 2 つの reader で取り合うのを避けるため、stderr に
    /// 限っては `observePipe(stderr:)` を呼ばずにこちらを使う。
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

    /// `attemptStart()` で起動したプロセスの health-check ループ。
    /// 起動世代トークンが現役 (`currentStartGeneration == generation`) のときだけ
    /// `status` / `process` / `processPort` を触る。停止後や variant 切替後の
    /// 旧世代 task が新しい状態を上書きしないようにする。
    private func runHealthCheck(proc: Process, port: Int, generation: UUID, startedAt: Date) async {
        for _ in 0 ..< 60 {
            try? await Task.sleep(nanoseconds: 500_000_000)
            // 自分の世代が無効化されていたら即終了 (停止 / variant 切替後)。
            guard currentStartGeneration == generation else {
                appendLog("[server] health-check task for gen=\(generation.uuidString.prefix(8)) is stale, exiting")
                return
            }
            if await checkHealth(port: port) {
                guard currentStartGeneration == generation else { return }
                status = .running(port: port)
                appendLog("[server] running on port \(port)")
                consecutiveStartFailures = 0
                // 成功時は backoff / 失敗理由をクリア。
                appSettings.settings.auxiliaryStartBackoffUntil = nil
                appSettings.settings.auxiliaryLastStartFailureReason = nil
                appSettings.save()
                return
            }
            if proc.isRunning == false {
                guard currentStartGeneration == generation else { return }
                let elapsed = Date().timeIntervalSince(startedAt)
                // 2 秒以内死亡はポート race の疑いが残るが、`attemptStart()` 側で
                // 50ms 同期検査で既に拾われているはずなので、ここに来たら別の問題。
                process = nil
                processPort = nil
                currentStartGeneration = nil
                recordStartFailure(reason: "起動直後にプロセスが終了しました (経過: \(String(format: "%.2f", elapsed))s)")
                return
            }
        }
        // 30 秒タイムアウト — プロセスは生きているが /health が応答しない。
        // 半壊状態を残さないよう、プロセスを **kill** してから状態を倒す
        // (codex review observation 8)。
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
        recordStartFailure(reason: "起動から 30 秒経ってもヘルスチェックが通りませんでした")
    }

    func stopServer() {
        guard let proc = process else {
            if case .running = status { status = .stopped }
            return
        }
        process = nil
        processPort = nil
        // 世代トークンを無効化して、進行中の health-check Task が `.running` を
        // 立て直すレースを防ぐ (codex review observation 8)。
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

    /// 同期版 — `applicationWillTerminate` や `setVariant()` 等、戻る前に確実に
    /// 子プロセスを終了させたい場面用。
    func stopServerSync(timeout: TimeInterval = 2.0) {
        guard let proc = process else { return }
        process = nil
        processPort = nil
        // 世代トークン無効化は `stopServer()` と同様。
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

    /// 起動失敗を記録し、status を `.error` か `.backoffCoolingDown` に遷移させる。
    /// 閾値到達時は `.backoffCoolingDown` を即時設定して、UI 上で「なぜ起動しない
    /// のか」がその場で見えるようにする (codex review observation 3)。
    /// 呼び出し側はこの後で `status` を別の値に上書きしない (status はここで確定)。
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

    /// 指定範囲内で TCP/127.0.0.1 にバインドできる最初のポートを返す。
    /// バインド成功 → 即 close で解放 → 直後に llama-server が再バインドする想定。
    /// この probe-then-bind は短い race window があるが、ローカル開発機の単一
    /// ユーザー前提では十分実用的。`clearPort` 系の他プロセス kill とは違って
    /// 副作用ゼロ (codex review H4)。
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
        // 127.0.0.1 (INADDR_LOOPBACK) をネットワークバイト順で。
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

/// `attemptStart()` 内で、起動直後にプロセスが死んだ場合の **死因判別** に使う
/// stderr 蓄積バッファ。`address already in use` 系のメッセージを含めば
/// `.portRaceLost`、それ以外 (実行権限不備・モデル破損・引数エラー等) は
/// `.hardFailure` に分岐する (codex review 修正 6)。
///
/// 並行性: stderr pipe 読み取りは background DispatchQueue で走るので、append
/// と read は別スレッド。`NSLock` で原子性を確保する。
///
/// 寿命: `attemptStart()` の 100ms 死因判別が終わったら `disable()` を呼び、
/// 以後の `append(_:)` は no-op で内部 `Data` も解放する。これをしないと
/// long-running な llama-server の stderr 履歴を全量抱え込んでメモリが単調増加
/// する (codex review 修正 8)。`disable()` を呼んだあとも reader ループは
/// `appendLog(text)` 側で UI ログには流れ続けるので UX には影響しない。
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

    /// 起動判定が終わった時点で呼ぶ。以後の `append` を捨てて、既に貯めた
    /// `Data` も解放する。`isActive()` で外から状態を確認できる。
    func disable() {
        lock.lock()
        active = false
        data = Data()
        lock.unlock()
    }
}

// MARK: - Download delegate

/// EmbeddingServerService 配下の `DownloadDelegate` と機能的に同じだが、
/// 「copy-first, extract-later」方針 (codex review M1) で別クラスとして置く。
/// 3 本目の utility が出るタイミングで `ModelDownloader` として共通化する想定。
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
        case let .moveFailed(msg): "ファイル移動に失敗: \(msg)"
        case let .networkError(msg): "ネットワークエラー: \(msg)"
        }
    }
}
