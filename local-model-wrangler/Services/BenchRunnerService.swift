import Foundation
import SwiftUI

/// Driver that turns the manual `bench/` workflow (warmup → set bench_slug →
/// N-iteration loop → analyze.sh) into a single in-app button. It toggles
/// `AppSettingsService.benchSlug` while running `ChatService.send`, then finally
/// invokes `BenchAnalyzer` to write the result file. It refuses to start a bench
/// while `chat.isStreaming` is set, and during a bench run the UI locks user input
/// based on `isRunning` (= contention avoidance).
///
/// llama-server's KV cache lives in the same process as the app to preserve
/// warmup, so the app is not restarted. Only `benchSlug` is written out to
/// `settings.yaml` and applied via the hot-reload path in
/// `AgentMetricsLogger.logStreamRound`.
@MainActor
final class BenchRunnerService: ObservableObject {
    static let shared = BenchRunnerService()

    enum Phase: Equatable {
        case idle
        case warmup
        case running(currentRun: Int, totalRuns: Int)
        case analyzing
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var lastResultPath: URL?
    @Published private(set) var lastError: String?
    /// Channel for conveying "bench finished but needs attention, e.g. run-count
    /// mismatch" states. Separating it from `lastError` (= failure alert) lets us
    /// express "result file exists + also show a warning" in one path without
    /// conflicting with the success-completion alert.
    @Published private(set) var lastWarning: String?
    /// Channel holding the running bench's `bench_slug` at runtime.
    /// `AgentMetricsLogger` prefers this value when writing JSONL (the
    /// settings.yaml origin is a fallback for the CLI / yq path). Even if
    /// `writeBenchSlugToDisk` fails and a stale slug remains on disk and revives
    /// via `reloadBenchSlugFromDisk`, this runtime value can override / suppress
    /// it, eliminating mis-tagging on cleanup failure.
    var activeBenchSlug: String?

    var isRunning: Bool {
        phase != .idle
    }

    private var task: Task<Void, Never>?
    private var cancelRequested: Bool = false

    func start(
        config: BenchConfig,
        baseURL: URL,
        modelName: String,
        targets: [ExplorationTarget]
    ) {
        guard !isRunning else { return }
        let chat = ChatService.shared
        guard !chat.isStreaming else {
            lastError = L10n.benchErrorChatRunning
            return
        }
        guard !SemanticIndexService.shared.isIndexing else {
            // During full indexing the embedding server holds the GPU and
            // llama-server is stopped. Keep this consistent with the normal chat
            // send guard.
            lastError = L10n.benchErrorIndexing
            return
        }
        guard !SemanticIndexService.shared.isReindexingIncremental else {
            // During incremental reindex (via the FSEvents janitor), embedding
            // calls are also running and contend for the GPU. It finishes quickly,
            // so block on the assumption the user can retry shortly.
            lastError = L10n.benchErrorReindexing
            return
        }
        cancelRequested = false
        lastError = nil
        lastWarning = nil
        lastResultPath = nil

        // run_id identifying this execution unit. AgentMetricsLogger writes it into
        // the `stream_round` JSONL, and BenchAnalyzer uses this ID to delimit
        // aggregation boundaries.
        let benchRunID = UUID()
        AgentMetricsLogger.shared.currentBenchRunID = benchRunID

        // The bench calls `chat.newSession()` internally each run, so the UI's
        // selected session gets stranded on the last bench session. Snapshot it at
        // start so we can restore the original selection on any path (completion /
        // cancel / failure).
        let originalSessionID = chat.currentSessionID

        // Transition `phase` in the **synchronous section** to set
        // `isRunning = true` immediately. The old code stayed at `phase == .idle`
        // until the Task body set `phase = .warmup`; if `IndexJanitorService.tick`
        // ran during that window it would judge `isRunning` as false and drain
        // dirtyFiles — a race. Setting it synchronously first means the janitor can
        // run at any time before the Task starts and will carry over instead of
        // draining.
        phase = .warmup

        task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                // On every exit path: clear run_id / runtime slug + restore the UI
                // session + reset phase. Always setting `activeBenchSlug` to nil in
                // defer blocks the runtime mis-tagging path for `stream_round` even
                // if the cleanup `setBenchSlug(nil)` throws on a write failure.
                AgentMetricsLogger.shared.currentBenchRunID = nil
                self.activeBenchSlug = nil
                if let originalSessionID, chat.session(id: originalSessionID) != nil {
                    chat.currentSessionID = originalSessionID
                }
                self.phase = .idle
                self.task = nil
            }
            do {
                // 1) Run warmup with bench_slug empty → bench_slug isn't written to
                //    the JSONL → auto-excluded from analyze.sh / BenchAnalyzer
                //    aggregation.
                try await self.setBenchSlug(nil)
                let warmup = config.warmupPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
                if !warmup.isEmpty {
                    self.phase = .warmup
                    try await self.runOneSession(
                        prompt: warmup,
                        chat: chat,
                        baseURL: baseURL,
                        modelName: modelName,
                        targets: targets
                    )
                }
                try self.checkCancel()

                // 2) Set the slug for the main loop
                try await self.setBenchSlug(config.slug)

                // 3) Run each run in a new session (avoid history pollution).
                //    Completion is verified on the `BenchAnalyzer` side via
                //    `expectedRuns vs actual run count`, so we don't retain
                //    individual turnIDs here.
                for runIndex in 1 ... config.iterations {
                    try self.checkCancel()
                    self.phase = .running(currentRun: runIndex, totalRuns: config.iterations)
                    _ = try await self.runOneSession(
                        prompt: config.prompt,
                        chat: chat,
                        baseURL: baseURL,
                        modelName: modelName,
                        targets: targets
                    )
                }

                // 4) Cleanup: reset bench_slug to empty so operational logs aren't
                //    polluted
                try await self.setBenchSlug(nil)

                // 5) Aggregate and write to file. Filtering by run_id avoids being
                //    caught up in past benches or accumulation under a different
                //    slug. An iterations vs actual run-count mismatch is surfaced as
                //    a warning via the lastError path (= the report is still
                //    written, but a caution is shown in the UI).
                self.phase = .analyzing
                let baseDir = AppSettingsService.shared.baseDirectoryURL
                let result = try await BenchAnalyzer.analyzeAndWrite(
                    slug: config.slug,
                    benchRunID: benchRunID,
                    baseDirectoryURL: baseDir,
                    expectedRuns: config.iterations
                )
                self.lastResultPath = result.outURL
                if result.hasMismatch {
                    // A WARNING header at the top of the report alone is "only
                    // visible to whoever opens the result file," so notify the UI
                    // too. But since completion itself succeeded, surface it via the
                    // `lastWarning` path rather than `lastError` (failure) so it
                    // doesn't conflict with the completion alert.
                    self.lastWarning = L10n.benchWarningRunMismatch(config.iterations, result.observedRuns)
                }
            } catch is CancellationError {
                try? await self.setBenchSlug(nil)
            } catch {
                self.lastError = L10n.benchErrorFailed(error.localizedDescription)
                try? await self.setBenchSlug(nil)
            }
        }
    }

    func cancel() {
        guard isRunning else { return }
        cancelRequested = true
        // Abort any in-progress stream immediately (releases runOneSession's wait
        // loop)
        if ChatService.shared.isStreaming {
            ChatService.shared.cancelStreaming()
        }
        // The analysis phase (BenchAnalyzer.analyzeAndWrite) doesn't go through
        // polling; we want Task cancellation to propagate straightforwardly, so
        // cancel the task itself too.
        task?.cancel()
    }

    func clearError() {
        lastError = nil
    }

    func clearWarning() {
        lastWarning = nil
    }

    /// 1 run = new session + send + wait for completion. Returns the `turnID` of
    /// the completed turn (= the ID that should have written `stream_round`).
    /// Returns nil if `send` was rejected by a guard.
    @discardableResult
    private func runOneSession(
        prompt: String,
        chat: ChatService,
        baseURL: URL,
        modelName: String,
        targets: [ExplorationTarget]
    ) async throws -> UUID? {
        let newSessionID = chat.newSession()
        // New sessions are created with empty `targetIDs`, so explicitly bind the
        // targets the bench uses. `ChatService.executeToolCalls` reads
        // session.targetIDs directly to decide the `semantic_search` scope, so
        // without setting it here the run proceeds with "no targets" and the tool
        // whiffs (= the bench prompt can't search code under local-model-wrangler).
        if let session = chat.session(id: newSessionID) {
            session.targetIDs = targets.map(\.id)
        }
        // ChatService.send synchronously sets isStreaming = true before spawning
        // the Task, so a non-nil return means there's no risk the immediately
        // following polling misjudges it as "not started." A nil means send was
        // rejected by a guard (no currentSessionID / already streaming) = this run
        // isn't counted.
        guard let turnID = chat.send(
            message: prompt,
            baseURL: baseURL,
            modelName: modelName,
            targets: targets
        ) else {
            return nil
        }
        // Wait until streaming ends. Thanks to `send` being synchronous, the first
        // poll always sees true.
        while chat.isStreaming {
            try await Task.sleep(nanoseconds: 250_000_000)
            try checkCancel()
        }
        return turnID
    }

    private func setBenchSlug(_ slug: String?) async throws {
        let normalized: String? = (slug?.isEmpty ?? true) ? nil : slug
        // 1) Update the runtime channel first. Even if the disk write fails,
        //    `AgentMetricsLogger` prefers this runtime value, preventing
        //    "cleanup failure → stale disk value revives on reload → mis-tagging."
        activeBenchSlug = normalized
        // 2) Write to disk too. A dedicated path that diff-writes only
        //    settings.yaml's bench_slug. `save()` overwrites all fields from the
        //    in-memory snapshot and can revert other fields edited out-of-band (via
        //    `yq` etc.), so don't use it.
        if !AppSettingsService.shared.writeBenchSlugToDisk(slug) {
            throw NSError(
                domain: "BenchRunner",
                code: 1,
                // Surfaced to the user via `lastError` (wrapped in
                // `bench.error.failed`), so keep the description localized.
                userInfo: [NSLocalizedDescriptionKey: L10n.benchErrorSettingsWriteFailed]
            )
        }
        // AgentMetricsLogger reloads from disk just before logStreamRound, but
        // calling the next send() immediately after saving carries a tiny risk that
        // reload runs before the FS reflects the write, so wait just 50ms (a delay
        // imperceptible to humans).
        try await Task.sleep(nanoseconds: 50_000_000)
    }

    private func checkCancel() throws {
        if cancelRequested || Task.isCancelled { throw CancellationError() }
    }
}

/// Parameters for one bench run, configured in the bench-start dialog. `prompt`
/// has a default preset per slug, but the user may edit it. Empty `warmupPrompt`
/// = skip warmup (for when you want to measure including cold start).
struct BenchConfig: Equatable {
    var slug: String
    var iterations: Int
    var prompt: String
    var warmupPrompt: String
    /// Target IDs bound to the new session at bench time. If empty,
    /// `semantic_search` etc. run without a scope, so the dialog requires selecting
    /// at least one to guarantee the default prompt's behavior.
    var targetIDs: [UUID]

    static let defaultSlug = "bench-medium"

    static let presetSlugs: [String] = [
        "bench-shallow-fixed",
        "bench-shallow-explore",
        "bench-medium",
        "bench-path-trace"
    ]

    static func defaultPrompt(for slug: String) -> String {
        switch slug {
        case "bench-shallow-fixed":
            return """
            local-model-wrangler/Services/AgentMetricsLogger.swift の logTurnSummary 関数を読んで、JSONL に出してるフィールドを箇条書きで列挙して。コード変更不要。簡潔に、追加の探索は不要。
            """
        case "bench-shallow-explore":
            return """
            local-model-wrangler の AgentMetricsLogger.logTurnSummary 関数が JSONL に出すフィールドを、コードを参照して教えて。

            - 必須フィールド一覧
            - 条件付きフィールド (set されないことがあるもの) の判別条件
            - 出力先ファイルパス

            回答は箇条書きで簡潔に。コード変更は不要。
            """
        case "bench-medium":
            return """
            local-model-wrangler で empty_response auto-retry がどう動くか、関連コードを引用しながら時系列で説明して:

            1. 検出条件 (どのフィールドを見て「空応答」と判定するか)
            2. nudge メッセージの生成 (system role / transportRoleOverride の役割)
            3. nudge 削除のタイミング
            4. autoRetryEvents の生成 〜 turn_summary 連携
            5. retry exhausted 後の挙動

            section 分けして 800 文字以内。コード変更は不要。
            """
        case "bench-path-trace":
            return """
            local-model-wrangler で preassembly テキストが「組み立てられて」「LLM に送られる」までの経路を、関数呼び出しチェーンで順を追って説明して。

            開始点: GlobalContextIndexService と SemanticIndexService から関連チャンクを引いてくる箇所
            終着点: streamOnce が body の messages として llama-server に POST する箇所

            各ステップで:
            - どの関数 / メソッドが呼ばれるか (シグネチャ込み)
            - どのデータ構造を経由するか (PreassemblyResult / ChatMessage.payloadContentOverride 等)
            - ターンを跨いで残る部分・破棄される部分の境界

            を簡潔に列挙する。最後に「なぜ payloadContentOverride という形式に落ち着いたか」(KV cache prefix 保護) を 2-3 行で総括。回答全体で 1500 文字以内。コード変更は不要。
            """
        default:
            return ""
        }
    }

    static let defaultWarmupPrompt: String = """
    local-model-wrangler の README.md を読んで、このプロジェクトが何をするツールか 2 行で要約して。コード変更不要。
    """
}
