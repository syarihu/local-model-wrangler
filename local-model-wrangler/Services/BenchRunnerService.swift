import Foundation
import SwiftUI

/// `bench/` 配下の手動運用 (warmup → bench_slug 設定 → N 回ループ → analyze.sh) を
/// アプリ内で 1 ボタン化するための駆動役。`AppSettingsService.benchSlug` を切り替え
/// つつ `ChatService.send` を回し、最後に `BenchAnalyzer` を叩いて結果ファイルに
/// 出力する。chat.isStreaming が立っている間はベンチ開始を拒否し、ベンチ実行中は
/// `isRunning` を見て UI 側でユーザー入力をロックする (= 競合回避)。
///
/// llama-server の KV cache は warmup を維持するためにアプリと同居しているため、
/// アプリは再起動しない。`benchSlug` だけは `settings.yaml` に書き出して
/// `AgentMetricsLogger.logStreamRound` のホットリロード経路で反映する。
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
    /// 「ベンチは完走したけど run 数不一致など要注意の状態」を伝えるチャネル。
    /// `lastError` (= 失敗 alert) と分けることで、成功完了 alert と競合させずに
    /// 「結果ファイルはある + 警告も出す」を 1 経路で表現できる。
    @Published private(set) var lastWarning: String?
    /// ベンチ実行中の `bench_slug` を runtime で持つチャネル。`AgentMetricsLogger`
    /// がこの値を優先して JSONL に乗せる (settings.yaml 由来は CLI / yq 経路の
    /// フォールバック)。`writeBenchSlugToDisk` が失敗して disk に古い slug が
    /// 残ったまま `reloadBenchSlugFromDisk` 経由で復活しても、こちらの runtime
    /// 値で上書き / 抑止できる設計にして、cleanup 失敗時の誤タグ付けを潰す。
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
            lastError = "チャット実行中はベンチを開始できません"
            return
        }
        guard !SemanticIndexService.shared.isIndexing else {
            // フル indexing 中は埋め込みサーバーが GPU を握っており llama-server は
            // 停止状態。通常チャットの送信ガードと整合させる。
            lastError = "インデックス処理中はベンチを開始できません"
            return
        }
        guard !SemanticIndexService.shared.isReindexingIncremental else {
            // 差分 reindex (FSEvents janitor 経由) 中も embedding 呼び出しが
            // 走っていて GPU が競合する。短時間で終わる処理なのでユーザーは
            // すぐリトライできる前提でブロックする。
            lastError = "差分インデックス処理中です (数秒待って再実行してください)"
            return
        }
        cancelRequested = false
        lastError = nil
        lastWarning = nil
        lastResultPath = nil

        // この実行単位を識別する run_id。AgentMetricsLogger が `stream_round` の
        // JSONL に乗せて、BenchAnalyzer がこの ID で集計境界を切る。
        let benchRunID = UUID()
        AgentMetricsLogger.shared.currentBenchRunID = benchRunID

        // ベンチは内部で `chat.newSession()` を毎 run 呼ぶので、UI の選択セッションが
        // 最後の bench session に取り残される。完走 / 中断 / 失敗どのパスでも
        // 元の選択に戻すため、開始時のスナップショットを取っておく。
        let originalSessionID = chat.currentSessionID

        // **同期部で `phase` を遷移**させて `isRunning = true` を即時に立てる。
        // 旧コードは Task 本体が `phase = .warmup` を立てるまで `phase == .idle`
        // のままで、その間に `IndexJanitorService.tick` が走ると `isRunning` を
        // false と判断して dirtyFiles を drain してしまう race があった。
        // 同期で先に立てておけば、Task 起動前の任意のタイミングで janitor が
        // 走っても drain せず持ち越せる。
        phase = .warmup

        task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                // どの経路で抜けても run_id / runtime slug クリア + UI セッション
                // 復元 + phase リセット。`activeBenchSlug` を defer で必ず nil に
                // することで、cleanup 側 `setBenchSlug(nil)` が write 失敗で
                // throw されても、`stream_round` 誤タグ付けの runtime 経路を遮断する。
                AgentMetricsLogger.shared.currentBenchRunID = nil
                self.activeBenchSlug = nil
                if let originalSessionID, chat.session(id: originalSessionID) != nil {
                    chat.currentSessionID = originalSessionID
                }
                self.phase = .idle
                self.task = nil
            }
            do {
                // 1) warmup は bench_slug 空のまま回す → JSONL に bench_slug が乗らない
                //    → analyze.sh / BenchAnalyzer の集計対象から自動除外。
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

                // 2) 本番ループ用の slug をセット
                try await self.setBenchSlug(config.slug)

                // 3) 各 run は新規セッションで実行 (履歴汚染を避ける)。完走の検証は
                //    `BenchAnalyzer` 側で `expectedRuns vs 実 run 数` を見るので、
                //    ここでは個別の turnID を保持しない。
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

                // 4) 後始末: 運用ログを汚さないように bench_slug を空に戻す
                try await self.setBenchSlug(nil)

                // 5) 集計してファイルに書き出し。run_id でフィルタするので
                //    過去ベンチや別 slug の累積に巻き込まれない。
                //    iterations vs 実 run 数の不一致は警告として lastError 経路で
                //    surface する (= レポート自体は出力するが、UI には注意を出す)。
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
                    // レポート冒頭の WARNING ヘッダだけだと「結果ファイルを開いた人にしか
                    // 見えない」ので、UI にも通知する。ただし完走自体は成功なので
                    // `lastError` (失敗系) ではなく `lastWarning` 経路に出して、
                    // 完了 alert と競合しないようにする。
                    self.lastWarning = "期待 \(config.iterations) run / 実 \(result.observedRuns) run (一部 run が JSONL に書かれていない可能性)"
                }
            } catch is CancellationError {
                try? await self.setBenchSlug(nil)
            } catch {
                self.lastError = "ベンチ失敗: \(error.localizedDescription)"
                try? await self.setBenchSlug(nil)
            }
        }
    }

    func cancel() {
        guard isRunning else { return }
        cancelRequested = true
        // 進行中ストリームがあれば即時中断 (runOneSession の wait ループが解ける)
        if ChatService.shared.isStreaming {
            ChatService.shared.cancelStreaming()
        }
        // 分析フェーズ (BenchAnalyzer.analyzeAndWrite) は polling を介さず Task の
        // cancellation を素直に伝播させたいので task 自体も cancel する。
        task?.cancel()
    }

    func clearError() {
        lastError = nil
    }

    func clearWarning() {
        lastWarning = nil
    }

    /// 1 run = 新規セッション + send + 完了待ち。完走したターンの `turnID` を返す
    /// (= `stream_round` を書いたはずの ID)。`send` が guard で弾かれた場合は nil。
    @discardableResult
    private func runOneSession(
        prompt: String,
        chat: ChatService,
        baseURL: URL,
        modelName: String,
        targets: [ExplorationTarget]
    ) async throws -> UUID? {
        let newSessionID = chat.newSession()
        // 新規セッションは `targetIDs` が空で作られるので、ベンチで使う target を
        // 明示的に紐付ける。`ChatService.executeToolCalls` は session.targetIDs を
        // 直接見て `semantic_search` の scope を決めているので、ここで設定しない
        // と「対象なし」状態で走って tool が空振りする (= ベンチプロンプトが
        // local-model-wrangler 配下のコードを探せない)。
        if let session = chat.session(id: newSessionID) {
            session.targetIDs = targets.map(\.id)
        }
        // ChatService.send は同期的に isStreaming = true を立ててから Task を spawn
        // するので、戻り値が non-nil なら直後の polling が「未開始」と誤判定する
        // 心配はない。nil の場合は send が guard (currentSessionID 不在 / 既に
        // streaming 中) で弾いた = この run は数えない。
        guard let turnID = chat.send(
            message: prompt,
            baseURL: baseURL,
            modelName: modelName,
            targets: targets
        ) else {
            return nil
        }
        // streaming 終了まで待機。`send` 同期化で最初の polling は必ず true を見る。
        while chat.isStreaming {
            try await Task.sleep(nanoseconds: 250_000_000)
            try checkCancel()
        }
        return turnID
    }

    private func setBenchSlug(_ slug: String?) async throws {
        let normalized: String? = (slug?.isEmpty ?? true) ? nil : slug
        // 1) runtime channel を先に更新する。disk write が失敗しても、
        //    `AgentMetricsLogger` はこの runtime 値を優先するので「cleanup
        //    失敗 → 古い disk 値が reload で復活 → 誤タグ付け」を防げる。
        activeBenchSlug = normalized
        // 2) disk にも書く。settings.yaml の bench_slug だけを差分書き込みする
        //    専用経路。`save()` だと in-memory snapshot で全フィールドを上書きして
        //    裏で `yq` 等で編集された他フィールドを巻き戻す事故が起きるので使わない。
        if !AppSettingsService.shared.writeBenchSlugToDisk(slug) {
            throw NSError(
                domain: "BenchRunner",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "settings.yaml への保存に失敗"]
            )
        }
        // AgentMetricsLogger は logStreamRound 直前に disk から再読込する設計だが、
        // 保存直後にすぐ次の send() を呼ぶと FS 反映前に reload が走るリスクが
        // ほんのわずかにあるので 50ms だけ待つ (人間には感知できない遅延)。
        try await Task.sleep(nanoseconds: 50_000_000)
    }

    private func checkCancel() throws {
        if cancelRequested || Task.isCancelled { throw CancellationError() }
    }
}

/// ベンチ開始ダイアログで設定する 1 回分のパラメータ。`prompt` は default を slug
/// 毎にプリセットしておくが、ユーザーが書き換えても可。`warmupPrompt` 空 = warmup
/// スキップ (cold start を含めて測りたい時用)。
struct BenchConfig: Equatable {
    var slug: String
    var iterations: Int
    var prompt: String
    var warmupPrompt: String
    /// ベンチ実行時に新規セッションへ紐付ける target ID 群。空だと
    /// `semantic_search` などが scope なしで走るので、デフォルトプロンプトの
    /// 動作を担保するためダイアログ側で 1 件以上選ばせる前提。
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
