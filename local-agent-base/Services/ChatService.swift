import Combine
import CryptoKit
import Foundation

@MainActor
class ChatService: ObservableObject {
    static let shared = ChatService()

    @Published var sessions: [ChatSession] = []
    @Published var currentSessionID: UUID?
    @Published var isStreaming: Bool = false
    @Published var lastError: String?

    /// `AuxiliaryLLMService.status` を購読して、`.running` に遷移したタイミングで
    /// `.queued` で保留中のセッション群を一括 backfill する。codex review (H2) の
    /// 「未起動で取りこぼしたタイトル生成を後追いで補完する」設計の本体。
    private var auxiliaryStatusSubscription: AnyCancellable?

    private var streamTask: Task<Void, Never>?
    /// 進行中ターンの世代 ID。`cancelStreaming()` でキャンセルした旧ターンが
    /// 非同期に走り続けて、新しく開始したターンの session 状態
    /// (`awaitingFirstByteSince` / `currentTurnStartedAt` / `lastTurnElapsed`)
    /// や `isStreaming` を上書きするのを防ぐためのトークン。各ターン開始時に
    /// 新しい UUID を割り当て、cleanup 系書き込みは「自分のターンと一致する時」
    /// だけ実行する。キャンセル時は `nil` にして旧ターンの defer を無効化する。
    private var activeTurnID: UUID?
    /// ターン内で発行済みのツール呼び出し署名 → 結果テキスト。同じ呼び出しを
    /// 何度も繰り返してコンテキストを溶かす挙動を抑止するための per-turn dedup
    /// テーブル。ローカル LLM は失敗したり空振りした call を平気で再試行するので
    /// (実測: list_directory 空結果 4 回 / search_files "No matches" 7 回)、
    /// 2 回目以降は実行せずに「すでに呼んだ」エラーを返してモデルに進路変更を
    /// 促す。`startTurn()` で新しい turnID 用エントリを作り、`finishTurn()` で
    /// 削除して長寿命会話でもメモリが膨らまないようにする。
    private var toolCallHistory: [UUID: [String: String]] = [:]
    /// 1 ターン (ユーザー発話 → 最終回答) で許容するツール呼び出しラウンド数。
    /// `AppSettings.maxToolRounds` から都度読む — 設定変更が即時反映される。
    /// ローカル LLM のクセに合わせて手動で広げたり縮めたりできるようにする。
    var maxToolRounds: Int {
        AppSettingsService.shared.settings.maxToolRounds
    }

    init() {
        // 補助 LLM (タイトル生成等) のステータス監視。`.running` 遷移時に保留中の
        // タイトルを後追い生成する。コールは `MainActor` で行うので、購読側も
        // RunLoop.main scheduling は不要 ($status は @MainActor 隔離下で発火)。
        auxiliaryStatusSubscription = AuxiliaryLLMService.shared.$status
            .sink { [weak self] status in
                guard let self else { return }
                if case .running = status {
                    self.backfillQueuedTitles()
                }
            }
    }

    @discardableResult
    func newSession(mode: SessionMode? = nil) -> UUID {
        // mode が明示で渡されればそれを使い、無ければ AppSettings から既定値を
        // **このタイミングだけ** snapshot する。`runConversation` や `ChatView`
        // からは絶対に `defaultSessionMode` を直接読まないこと: 設定変更が既存
        // セッションへ retroactive に効くと、進行中の prompt cache prefix と
        // 権限境界を同時に壊して TTFT スパイクを生む。
        let resolvedMode = mode ?? AppSettingsService.shared.settings.defaultSessionMode
        let session = ChatSession(
            id: UUID(),
            title: "新しいチャット",
            createdAt: Date(),
            messages: [],
            targetIDs: [],
            mode: resolvedMode
        )
        sessions.insert(session, at: 0)
        currentSessionID = session.id
        return session.id
    }

    func session(id: UUID) -> ChatSession? {
        sessions.first(where: { $0.id == id })
    }

    func deleteSession(id: UUID) {
        sessions.removeAll(where: { $0.id == id })
        if currentSessionID == id {
            currentSessionID = sessions.first?.id
        }
        // Release any approval continuation suspended on behalf of this
        // session so its Task can finish (otherwise the LLM stream is left
        // waiting on a panel the user can no longer reach).
        WriteApprovalService.shared.cancelPending(sessionID: id)
    }

    func toggleTarget(sessionID: UUID, targetID: UUID) {
        guard let session = session(id: sessionID) else { return }
        if let tIdx = session.targetIDs.firstIndex(of: targetID) {
            session.targetIDs.remove(at: tIdx)
        } else {
            session.targetIDs.append(targetID)
        }
    }

    func clearTargets(sessionID: UUID) {
        guard let session = session(id: sessionID) else { return }
        session.targetIDs.removeAll()
    }

    func cancelStreaming() {
        streamTask?.cancel()
        streamTask = nil
        // 旧ターンが非同期に走ってる間に新ターンが開始されると、defer の
        // cleanup が新ターンの状態を上書きしうる。activeTurnID を nil にして
        // 旧ターンの defer 内ガード (`activeTurnID == turnID`) を不成立にする。
        activeTurnID = nil
        isStreaming = false
        // mutating ツール実行中だった場合、承認パネルで suspend 中の Task が
        // 残っているので拒否扱いで解放する (Task.cancel 経由で onCancel が
        // 起きるはずだが、念のため明示)。
        if let sid = currentSessionID {
            WriteApprovalService.shared.cancelPending(sessionID: sid)
        }
    }

    /// アプリ終了時に SSE 用 URLSession の接続・内部キューを明示的に解放する。
    /// 他の長寿命リソース (子プロセス・埋め込みサーバー等) は
    /// `applicationWillTerminate` で停止しているので、SSE セッションだけ
    /// ライフサイクル管理から漏れないようにここで揃える。
    nonisolated func shutdown() {
        Self.sseSession.invalidateAndCancel()
    }

    @discardableResult
    func send(
        message: String,
        displayContent: String? = nil,
        baseURL: URL,
        modelName: String,
        targets: [ExplorationTarget]
    ) -> UUID? {
        guard let sessionID = currentSessionID, !isStreaming else { return nil }

        appendUserMessage(sessionID: sessionID, content: message, displayContent: displayContent)
        let turnID = startTurn(sessionID: sessionID)

        // Task 起動より先に isStreaming を立てる。runConversation が走り出すまでの
        // 隙間で外部 (BenchRunnerService 等) が isStreaming を polling しても
        // 「未開始」と誤判定しないようにするため。`runConversation` 側でも冒頭で
        // `isStreaming = true` するが、MainActor 同期下では単に冪等な代入になる。
        isStreaming = true
        lastError = nil

        streamTask = Task { @MainActor [weak self] in
            await self?.runConversation(
                sessionID: sessionID,
                turnID: turnID,
                baseURL: baseURL,
                modelName: modelName,
                targets: targets
            )
        }
        return turnID
    }

    @discardableResult
    func continueConversation(baseURL: URL, modelName: String, targets: [ExplorationTarget]) -> UUID? {
        guard let sessionID = currentSessionID, !isStreaming else { return nil }

        let turnID = startTurn(sessionID: sessionID)

        isStreaming = true
        lastError = nil

        streamTask = Task { @MainActor [weak self] in
            await self?.runConversation(
                sessionID: sessionID,
                turnID: turnID,
                baseURL: baseURL,
                modelName: modelName,
                targets: targets
            )
        }
        return turnID
    }

    private func setPendingContinuation(sessionID: UUID, value: Bool) {
        guard let session = session(id: sessionID) else { return }
        session.turnState.pendingContinuation = value
    }

    @discardableResult
    private func startTurn(sessionID: UUID) -> UUID {
        let turnID = UUID()
        activeTurnID = turnID
        toolCallHistory[turnID] = [:]
        guard let session = session(id: sessionID) else { return turnID }
        session.turnState.currentTurnStartedAt = Date()
        session.turnState.lastTurnElapsed = nil
        BackendStatsService.shared.startTurn()
        return turnID
    }

    /// 自分のターンと一致する時だけ cleanup を実行する。キャンセルされた旧ターンの
    /// defer や、新ターンに切り替わったあとの遅延書き込みが現在の状態を壊さないように
    /// するためのガード。
    private func finishTurn(sessionID: UUID, turnID: UUID) {
        // dedup テーブルだけは「自分のターンが活きてるか」関係なく必ず掃除する。
        // キャンセル経由で activeTurnID が nil になった場合でも、その旧 turnID 用
        // エントリは長寿命会話の度に積み残るとリークになる。
        toolCallHistory.removeValue(forKey: turnID)
        guard activeTurnID == turnID else { return }
        guard let session = session(id: sessionID) else { return }
        if let startedAt = session.turnState.currentTurnStartedAt {
            session.turnState.lastTurnElapsed = Date().timeIntervalSince(startedAt)
        }
        session.turnState.currentTurnStartedAt = nil
        activeTurnID = nil
    }

    private func failConversation(sessionID: UUID, content: String) {
        guard let msg = appendAssistantPlaceholder(sessionID: sessionID) else { return }
        msg.content = content
        msg.completedAt = Date()
        lastError = content
    }

    // MARK: - Message helpers

    private func appendUserMessage(sessionID: UUID, content: String, displayContent: String? = nil) {
        guard let session = session(id: sessionID) else { return }
        let msg = ChatMessage(
            id: UUID(),
            role: .user,
            content: content,
            createdAt: Date(),
            displayContent: displayContent
        )
        session.messages.append(msg)

        if session.messages.filter({ $0.role == .user }).count == 1 {
            session.title = String((displayContent ?? content).prefix(40))
        }
    }

    /// 初回ターン完走時に呼ばれる、サイドバー用タイトル生成のディスパッチャ。
    ///
    /// 状態遷移は `TitleGenerationState` で管理する。
    /// - `.done` / `.inFlight` / `.failed` のセッションは即 return (terminal)
    /// - 補助 LLM が `.running` でないセッションは `.queued` に遷移して保留
    /// - 起動済みなら `.inFlight` にしてリクエストを発行
    ///
    /// `.failed` は **terminal** にした (codex review observation 5): 失敗後に毎ターン
    /// 自動再試行されると、補助 LLM が壊れているケースで定期的にリクエストが流れ続け
    /// て副作用が見えにくい。再試行したいときは `resetTitleGenerationState(sessionID:)`
    /// で明示的に `.idle` に戻す UI を通る設計にする。
    ///
    /// メインチャットサーバー (port 8080) には**一切**触らない: タイトル生成は
    /// 補助 LLM サーバー (`AuxiliaryLLMService`) 経由で別プロセス・別ポートで処理
    /// され、メインチャットの KV cache を汚染しない (codex review M2)。
    func generateSessionTitleIfNeeded(sessionID: UUID) {
        guard let session = session(id: sessionID) else { return }
        switch session.titleGenerationState {
        case .done, .inFlight, .failed: return
        case .idle, .queued: break
        }
        guard let firstUser = session.messages.first(where: { $0.role == .user }) else { return }
        let userContent = firstUser.displayContent ?? firstUser.content
        let trimmed = userContent.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        // 補助 LLM 未起動なら保留 (codex review H2)。起動完了通知を受け取ったら
        // `backfillQueuedTitles()` が再エントリして実際に発行する。
        guard let baseURL = AuxiliaryLLMService.shared.currentBaseURL() else {
            session.titleGenerationState = .queued
            return
        }
        let modelAlias = AuxiliaryLLMService.shared.currentModelAlias()
        // 同期的に `.inFlight` に上げて、Task が起動するまでの間に
        // `regenerateSessionTitle` 等で重複ディスパッチされないようにする。
        session.titleGenerationState = .inFlight

        Task { @MainActor [weak self] in
            await self?.executeTitleRequest(
                sessionID: sessionID,
                baseURL: baseURL,
                modelAlias: modelAlias,
                userMessage: trimmed
            )
        }
    }

    /// 補助 LLM サーバーが `.running` に遷移した時に呼ばれる。`.queued` で保留中の
    /// セッションを **逐次** に拾って実際の生成リクエストを発行する。失敗時は
    /// `.failed` に落ちるだけで、起動完了するたびに無限リトライしない (`.failed` は
    /// `generateSessionTitleIfNeeded` の入り口で terminal なので、明示的に
    /// `resetTitleGenerationState(sessionID:)` で `.idle` に戻されない限り再試行
    /// されない)。
    ///
    /// 直列化の理由 (codex review observation: backfill burst): llama-server は
    /// 既定で `--parallel 1` 相当なので、`.queued` が複数溜まっている起動直後に
    /// 一斉発火するとサーバー側で詰まってタイムアウト / 失敗率が上がる。順次
    /// `await` でリクエスト完了を待ってから次へ進めることで負荷を平準化する。
    func backfillQueuedTitles() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let queuedIDs = self.sessions
                .filter { $0.titleGenerationState == .queued }
                .map(\.id)
            for sessionID in queuedIDs {
                // 途中で他経路 (manual regenerate 等) が状態を進めている可能性が
                // あるので、各 iteration で `.queued` のままか再検査する。
                guard let session = self.session(id: sessionID) else { continue }
                guard session.titleGenerationState == .queued else { continue }
                guard let firstUser = session.messages.first(where: { $0.role == .user }) else { continue }
                let userContent = firstUser.displayContent ?? firstUser.content
                let trimmed = userContent.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                // backfill 中にユーザーが補助 LLM を `decline()` する等でサーバーが
                // 止まる可能性があるので毎回 base URL を再取得する。
                guard let baseURL = AuxiliaryLLMService.shared.currentBaseURL() else { return }
                let modelAlias = AuxiliaryLLMService.shared.currentModelAlias()
                session.titleGenerationState = .inFlight
                await self.executeTitleRequest(
                    sessionID: sessionID,
                    baseURL: baseURL,
                    modelAlias: modelAlias,
                    userMessage: trimmed
                )
            }
        }
    }

    /// 実リクエスト送信と結果反映だけを担う内部 helper。entry-state ガードは
    /// 呼び出し側で済ませる前提で、`.inFlight` 中に await で suspend する。
    ///
    /// 失敗時のタイトル扱い (codex review 2 nd pass で「破壊的すぎる」と指摘された
    /// ため改修):
    /// - `lastGeneratedTitle` が残っていれば、それを再採用する (= 過去に LLM が
    ///   付けた綺麗なタイトルが一時的な再生成失敗で消えるのを防ぐ)
    /// - 一度も成功していないセッションは、初回 user message の `prefix(40)` を
    ///   フォールバックとして当てる
    /// 失敗自体は `.failed` 状態 + `SessionRow` 側のバッジで視覚通知される。
    private func executeTitleRequest(
        sessionID: UUID,
        baseURL: URL,
        modelAlias: String,
        userMessage: String
    ) async {
        let generated = await Self.requestSessionTitle(
            baseURL: baseURL,
            modelName: modelAlias,
            userMessage: userMessage,
            originalUserMessage: userMessage
        )
        guard let session = session(id: sessionID) else { return }
        if let title = generated {
            session.title = title
            session.lastGeneratedTitle = title
            session.titleGenerationState = .done
        } else {
            if let previous = session.lastGeneratedTitle {
                // 過去に成功したタイトルがあるならそれに戻す。
                session.title = previous
            } else if let firstUser = session.messages.first(where: { $0.role == .user }) {
                // 一度も成功していないセッションだけ prefix(40) に倒す。
                let fallback = firstUser.displayContent ?? firstUser.content
                session.title = String(fallback.prefix(40))
            }
            session.titleGenerationState = .failed
        }
    }

    /// サイドバーの「タイトル再生成」ボタンから呼ばれる手動再生成 API。状態が
    /// `.done` / `.failed` であっても強制的に `.idle` に戻して再投入する。
    /// `.inFlight` 中は重複起動を避けるため何もしない (応答が返れば自動で
    /// `.done` か `.failed` に落ちるので、ユーザーはその後改めて押せる)。
    func regenerateSessionTitle(sessionID: UUID) {
        guard let session = session(id: sessionID) else { return }
        guard session.titleGenerationState != .inFlight else { return }
        session.titleGenerationState = .idle
        generateSessionTitleIfNeeded(sessionID: sessionID)
    }

    /// `.failed` 状態のセッションに対して、UI からの「もう一度試す」アクション
    /// 経由で呼ばれる手動リセット API。状態を `.idle` に戻すだけで、再生成は
    /// 次の `generateSessionTitleIfNeeded(sessionID:)` 呼び出しタイミングで走る。
    /// `.done` セッションには使わない (タイトル上書きは別 API でやる想定)。
    func resetTitleGenerationState(sessionID: UUID) {
        guard let session = session(id: sessionID) else { return }
        guard session.titleGenerationState == .failed else { return }
        session.titleGenerationState = .idle
        // 補助 LLM が稼働中ならその場で再投入、未稼働ならまた `.queued` 経由で
        // backfill を待つ。
        generateSessionTitleIfNeeded(sessionID: sessionID)
    }

    /// 短い単発の `/v1/chat/completions` リクエストでタイトルを 1 行生成する。
    /// ストリーミングは使わず、`max_tokens` を絞って速く返させる。失敗したら nil。
    /// メインのチャット用 sseSession とは別の `URLSession.shared` を使うのは、
    /// サイドバー用の補助呼び出しが SSE 長時間接続のタイムアウト設定を引きずらない
    /// ようにするため。
    private nonisolated static func requestSessionTitle(
        baseURL: URL,
        modelName: String,
        userMessage: String,
        // sanitize 段で「ユーザー入力をそのまま echo した出力」を弾くために、
        // 元の入力文字列を渡す (codex review observation: 4B でも format 崩壊が
        // 残るケースがあり、最終防衛線として入力丸写しを検出する)。
        originalUserMessage: String
    ) async -> String? {
        // 入力が長すぎると要約コストが膨らむので冒頭だけ渡す。
        let snippet = String(userMessage.prefix(800))
        let systemPrompt = """
        あなたはチャットセッションのタイトル生成器です。
        ユーザーの最初の依頼内容から、最大20文字の簡潔な日本語タイトルを 1 行だけ返してください。
        - 記号・絵文字・かぎ括弧・前置き・末尾の句読点は付けない
        - 体言止めで、依頼の主題が分かるようにする
        - 出力はタイトル本体のみ
        """
        let body: [String: Any] = [
            "max_tokens": 40,
            "messages": [
                ["content": systemPrompt, "role": "system"],
                ["content": snippet, "role": "user"],
            ],
            "model": modelName,
            "stream": false,
            "temperature": 0.2,
        ]
        // CLAUDE.md 規約: dict キー順を `.sortedKeys` で固定。
        guard let bodyData = try? JSONSerialization.data(
            withJSONObject: body,
            options: [.sortedKeys]
        ) else { return nil }

        var request = URLRequest(url: baseURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = bodyData
        request.timeoutInterval = 30

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { return nil }
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let choices = obj["choices"] as? [[String: Any]],
                  let first = choices.first,
                  let message = first["message"] as? [String: Any],
                  let content = message["content"] as? String else { return nil }
            return sanitizeGeneratedTitle(content, originalUserMessage: originalUserMessage)
        } catch {
            return nil
        }
    }

    /// LLM が返した文字列を 1 行 / 最大 30 文字 / 余計な記号なしのタイトルに整える。
    /// 失敗時 (空・format 崩壊・入力丸写し等) は nil を返し、`.failed` 扱いにする。
    ///
    /// 4B モデルの実機評価 (2026-05-17) で残った format 崩壊パターンを潰すための
    /// ガード:
    /// - 改行を含み、Markdown 見出しや強調記号で始まる出力は format 崩壊扱い
    /// - `originalUserMessage` のほぼ全体を含む出力は要約失敗 (入力丸写し)
    /// - system prompt の特徴語 (「タイトル生成器」「チャットボット」「依頼内容」等)
    ///   を含む出力は prompt 漏洩扱い
    private nonisolated static func sanitizeGeneratedTitle(
        _ raw: String,
        originalUserMessage: String
    ) -> String? {
        // `<think>...</think>` を吐くモデル向けに reasoning ブロックを除去。
        var text = raw
        while let openRange = text.range(of: "<think>"),
              let closeRange = text.range(of: "</think>")
        {
            text.removeSubrange(openRange.lowerBound ..< closeRange.upperBound)
        }

        // format 崩壊検出: Markdown 見出しや解説テキスト風の出力は救えない。
        // 4B 評価 #14 で `## チャットセッションタイトル生成器\n\n...` のような
        // 出力が観測されたので、複数行 + Markdown 記号で始まるパターンを弾く。
        let trimmedRaw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasNewline = trimmedRaw.contains("\n")
        let startsLikeMarkdown = trimmedRaw.hasPrefix("##") ||
            trimmedRaw.hasPrefix("**") ||
            trimmedRaw.hasPrefix("# ") ||
            trimmedRaw.hasPrefix("---")
        if hasNewline, startsLikeMarkdown { return nil }

        // system prompt 漏洩検出: 4B/1B 両方で system prompt 由来の特徴語が
        // 出力に混ざるケースを観測。検出語は system prompt にしか出てこない
        // 「固有句」だけに絞る (codex review 修正 7): 「チャットボット」「依頼
        // 内容を」のような一般語をブラックリストに入れると、正当なタイトル
        // (「チャットボット改善」「依頼内容を整理」など) まで `.failed` に
        // 落としてしまうため。Markdown 見出し由来の漏洩は上の見出し検出で拾う。
        //
        // さらに codex review 修正 9: marker は bare substring ではなく
        // **複合条件** で判定する。「タイトル生成器の改善」みたいに正当タイトルの
        // 一部として出るケースは見逃して OK、「タイトル生成器」単独・先頭一致・
        // 複数行出力で出てきた場合だけ漏洩扱いにする。
        let promptLeakageMarkers = [
            "タイトル生成器",
            "簡潔な日本語タイトル",
        ]
        for marker in promptLeakageMarkers where trimmedRaw.contains(marker) {
            let isLeakage = trimmedRaw == marker
                || trimmedRaw.hasPrefix(marker)
                || hasNewline
            if isLeakage { return nil }
        }

        // 最初の非空行を採用。
        let firstLine = text
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty }) ?? ""
        // 前置き・記号類を削る。
        let strip = CharacterSet(charactersIn: "「」『』\"'`*_# 　：:。、.")
        var trimmed = firstLine.trimmingCharacters(in: strip)
        // 「タイトル: xxx」「Title: xxx」形式の前置きを剥がす。
        if let colon = trimmed.firstIndex(where: { $0 == ":" || $0 == "：" }),
           trimmed.distance(from: trimmed.startIndex, to: colon) <= 6
        {
            trimmed = String(trimmed[trimmed.index(after: colon)...])
                .trimmingCharacters(in: strip)
        }
        guard !trimmed.isEmpty else { return nil }

        // 入力丸写し検出: 4B/1B 評価 #3 で入力をそのまま echo するケースが
        // あった。「タイトル候補と入力の重なり / 入力の長さ」が 80% 以上なら
        // 要約に失敗していると見なす (短い入力は誤判定しやすいので 12 字未満は
        // skip する)。
        let normalizedInput = originalUserMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        if normalizedInput.count >= 12, trimmed.count >= 12 {
            let inputPrefix = String(normalizedInput.prefix(min(trimmed.count, normalizedInput.count)))
            if trimmed.hasPrefix(inputPrefix) { return nil }
        }

        if trimmed.count > 30 {
            trimmed = String(trimmed.prefix(30))
        }
        return trimmed
    }

    private func ensureSystemPrompt(sessionID: UUID, targets: [ExplorationTarget], mode: SessionMode) {
        guard let session = session(id: sessionID) else { return }
        let prompt = systemPrompt(for: targets, mode: mode)
        if let firstSystemIdx = session.messages.firstIndex(where: { $0.role == .system }) {
            session.messages[firstSystemIdx].content = prompt
        } else {
            let msg = ChatMessage(id: UUID(), role: .system, content: prompt, createdAt: Date())
            session.messages.insert(msg, at: 0)
        }
    }

    private func systemPrompt(for targets: [ExplorationTarget], mode: SessionMode) -> String {
        var lines: [String] = []

        // Mode 行は冒頭に固定。session 開始後 mode はロックされるので、ここの
        // 文字列は turn 跨ぎで安定し、prompt cache prefix を破壊しない。
        // tools[] と説明が一致しないと local LLM が text fallback で未公開
        // ツールを幻覚しがちなので、capability 説明はここから生成する。
        lines.append("Session mode: \(mode.rawValue.uppercased()) — \(mode.shortDescription)")
        lines.append("")

        if !targets.isEmpty {
            lines.append("You are a code exploration assistant. The user selected the following repositories to explore:")
            for target in targets {
                lines.append("- \(target.name): \(target.path)")
            }
            lines.append("")
            lines.append(capabilitySummary(for: mode))
            lines.append("")
            lines.append("IMPORTANT: Use ONLY the function tools provided to you via the function-calling API for this turn.")
            lines.append("Do NOT print tool names, JSON, or any tool_calls block as plain text — the runtime executes function calls automatically.")
            lines.append("Do NOT invent tool names that are not in the provided tools list — the runtime rejects unknown names.")
            lines.append("")
            lines.append("CRITICAL — DO NOT STOP EARLY:")
            lines.append("- The user's request often requires MULTIPLE tool calls in sequence (read several files, edit several files, then verify).")
            lines.append("- After each tool result, ask yourself: \"Have I fully completed everything the user asked for?\" If the answer is no or unclear, CALL ANOTHER TOOL — do not write a final reply yet.")
            lines.append("- A final reply (no tool call) means \"I am done.\" Only do this once every part of the request is actually finished.")
            lines.append("- If the user said \"edit these 4 files\", you must edit all 4 before replying. If they said \"investigate X and fix Y\", you must finish both before replying.")
            lines.append("- Default behaviour when in doubt: call one more tool to make progress, instead of writing a wrap-up message.")
            lines.append("")
            lines.append("PATH RULES:")
            lines.append("- ALWAYS pass an ABSOLUTE path that is one of the listed paths above or a subpath under them.")
            lines.append("- NEVER pass relative paths like \".\", \"./src\", \"src/foo.swift\", or just a filename. Tools will reject them.")
            lines.append("- Do not guess at paths outside the listed targets. The user only granted access to the listed paths; reaching outside (e.g. ~/Desktop, ~/Documents) will fail with a macOS permission prompt and waste tool rounds.")
            lines.append("")
            lines.append("TOOL SELECTION RULES (follow strictly to save tool rounds and tokens):")
            lines.append(
                "1. CONCEPTUAL queries (\"auth flow\", \"where errors are logged\", "
                    + "\"ログ出してる場所\", \"how does X work\") → call `semantic_search` FIRST. "
                    + "It returns ranked snippets in one shot, often eliminating follow-up reads."
            )
            lines.append(
                "2. EXACT-IDENTIFIER queries (known function name, error message, type name) "
                    + "→ use `grep` for the literal string."
            )
            lines.append(
                "3. `read_file` is a LAST RESORT — first narrow the target with `semantic_search` "
                    + "or `grep`. Reading large files blindly burns context."
            )
            lines.append(
                "3a. When you do call `read_file`, prefer `offset` (1-indexed start line) and "
                    + "`limit` (line count) to fetch ONLY the lines you need. Re-reading the same "
                    + "file in full from multiple rounds is the single biggest source of prompt "
                    + "bloat in long sessions."
            )
            lines.append(
                "4. If `semantic_search` is not in your available tools (embedding server off "
                    + "or index empty), fall back to `grep` for both case 1 and case 2."
            )
        }

        lines.append("Reply to the user concisely in Japanese.")

        // ローカル LLM は学習カットオフで現在日時を知らないので、毎ターン更新される
        // 日付を末尾に載せておく。冒頭ではなく末尾にしてあるのは llama-server /
        // mlx_lm.server の prompt cache が「prefix が一致する範囲」だけ再利用される
        // 性質に合わせるため — 日付を冒頭に置くと日が変わるたびに system prompt
        // 全体 + 会話履歴がフル prefill される。日粒度にしてあるので prompt cache
        // は同日中ずっと有効。秒単位の正確な時刻が要るときは `current_datetime`
        // ツールが返してくれるので、ここではあえて日粒度に丸めてある。
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd EEEE"
        lines.append("Today's date: \(formatter.string(from: Date()))")
        return lines.joined(separator: "\n")
    }

    /// mode 連動の capability 説明。`tools[]` で渡す実効集合と文言を揃えて、
    /// local LLM が公開されてないツール名を幻覚するのを抑える。`.explore` で
    /// あえて「edit / commit はこの session では使えない」と書くのは、
    /// モデルが過去の知識から `Write` を呼ぼうとした時に系として一貫した
    /// 拒否理由を提示しやすくするため。
    private func capabilitySummary(for mode: SessionMode) -> String {
        switch mode {
        case .explore:
            return "Available capabilities: file exploration "
                + "(list_directory, read_file, search_files, search_files_regex, grep), "
                + "semantic_search (when indexed), local git inspection (git), "
                + "GitHub via the gh CLI (gh), and live web lookups via web_search "
                + "(Gemini-grounded Google Search; rate-limited per session — use sparingly) "
                + "— all read-only. "
                + "File edits, git commits, pushes, and shell command execution "
                + "are NOT available in this session."
        case .edit:
            return "Available capabilities: file exploration tools (read-only) plus "
                + "write operations scoped to the listed paths — Write to create/overwrite "
                + "a file, Edit to replace exact text in a file, git_commit to stage and "
                + "commit, git_create_branch to start a branch. "
                + "git_commit / git_create_branch surface an inline approval panel before "
                + "running. Live web lookups via web_search (Gemini-grounded Google Search; "
                + "rate-limited per session) are also available. "
                + "Remote pushes (git_push, gh_pr_create) and shell command "
                + "execution are NOT available."
        case .command:
            return "Available capabilities: full read + write toolset, plus remote "
                + "operations (git_push, gh_pr_create), live web lookups via web_search "
                + "(Gemini-grounded Google Search; rate-limited per session), web_fetch "
                + "(approval-required URL fetch with sandbox + SSRF block + size cap), and "
                + "arbitrary shell command execution (run_command). Every shell command "
                + "and every web_fetch invocation surfaces an inline approval panel before "
                + "running — pick `timeout_seconds` to fit the command's nature "
                + "(default 300, builds typically 600-1800). "
                + "Use run_command only when no more specific tool fits — prefer "
                + "Write/Edit/git_* for file and git operations."
        case .autoCommand:
            return "Available capabilities: same as command mode (full read + write + "
                + "shell + web_search + web_fetch), but `run_command` invocations that you "
                + "mark as safe will execute without asking the user. "
                + "web_fetch STILL requires approval in this mode (every URL fetch the user "
                + "must confirm) because it fans out to arbitrary remote hosts. "
                + "Write / Edit are auto-approved as "
                + "in other modes. `git_commit` / `git_create_branch` STILL require "
                + "approval in this mode because git hooks (`pre-commit`, "
                + "`commit-msg`, `post-checkout`) can run arbitrary code. "
                + "`git_push` / `gh_pr_create` STILL require approval because they "
                + "publish to a remote. For `run_command`, you decide: pass "
                + "`requires_approval: true` for anything potentially dangerous "
                + "(rm -rf of meaningful directories, package installs that run "
                + "postinstall scripts, force pushes, modifying files outside the "
                + "listed targets, network side effects, etc.); pass `false` (or omit) "
                + "for safe diagnostic / build / test commands. The runtime "
                + "additionally forces approval for sudo / rm -rf of root-or-home / "
                + "remote code execution (curl|sh / bash <(curl)) / raw disk writes "
                + "(dd / mkfs / diskutil eraseDisk) / recursive permission changes on "
                + "system paths / fork bombs, regardless of your hint. Be "
                + "conservative — when in doubt, set requires_approval to true."
        }
    }

    /// turn スコープの preassembly テキスト (Global Context + Code Auto-RAG) を
    /// 「**直近の user message の `payloadContentOverride` に prepend した形**」で
    /// session.messages に保存する。旧実装 (`appendPreassemblyMessage`) は新規
    /// system message を index 1 に挿入→ターン終了で削除する方式だったが、
    /// この方式だとターンが新しくなる度にトークン位置 970 (= system プロンプト
    /// 末尾) 以降が全部シフトして llama.cpp の KV cache が pos=970 のチェック
    /// ポイントより先を捨て、結果ターン 2 開始時に履歴 30K トークンを再評価して
    /// TTFT が 3 分超のスパイクを起こしていた (実測)。
    /// 新方式は preassembly を発生 turn の user msg にバインドして以後不変に
    /// する: 過去ターンの user msg は `payloadContentOverride` を持ったまま履歴
    /// に居座り続けるので、cache prefix が安定し、新ターンの再評価範囲は
    /// 「新 user msg + 新 preassembly」の数百トークンだけで済む。
    /// 履歴に古い検索結果が残るが、過去 user msg に紐付くので「過去の質問専用の
    /// 文脈」として LLM が解釈でき、system 指示として居座る (旧実装) より安全。
    /// preassembly が `nil` / 空 / session 不在 / user msg が存在しないケースでは
    /// 何もしない。
    private func applyPreassemblyToLastUser(sessionID: UUID, text: String?) {
        guard let text, !text.isEmpty else { return }
        guard let session = session(id: sessionID) else { return }
        guard let userMsg = session.messages.last(where: { $0.role == .user }) else { return }
        // 既に override が付いてる場合は冪等にしたいので上書き前にスキップ。
        // 同じ turn 内で 2 回以上 build されると先頭に重複挿入される事故を防ぐ。
        if userMsg.payloadContentOverride != nil { return }
        let wrapped = "[TURN-LOCAL CONTEXT]\n\(text)\n[END CONTEXT]\n\n\(userMsg.content)"
        userMsg.payloadContentOverride = wrapped
    }

    /// 指定 ID の message を `session.messages` から取り除く汎用ヘルパー。
    /// 旧 preassembly 削除パスは `applyPreassemblyToLastUser` の永続化方式に
    /// 移行したので不要になったが、`emptyResponseNudge` の turn 終了 cleanup
    /// など他の turn-scoped message 削除でまだ使う。
    private func removeMessage(sessionID: UUID, messageID: UUID) {
        guard let session = session(id: sessionID) else { return }
        session.messages.removeAll { $0.id == messageID }
    }

    /// 「直前のラウンドで空応答 (`finish_reason: stop` + content="") が返ってきて、
    /// その前に少なくとも 1 つの tool 実行があった」場合の自動 1 回リトライで使う、
    /// turn スコープの nudge message。役割は「空応答=やめろ」というモデル誤解
    /// を矯正することで、「最終回答を書く / もう 1 つ tool を呼ぶ」のどちらかを促す。
    /// 配置は session.messages の **末尾** (= 直近 tool 結果の直後)。これで
    /// `buildPayloadMessages(messages: ...dropLast())` で次の assistant placeholder を
    /// drop した payload に nudge が末尾として残り、強い直近指示として効く。
    /// turn 終了 defer で必ず削除する (preassembly と同じ寿命管理)。
    ///
    /// 保存 role は `.system` (UI が messagesArea で自動 hide する) のままだが、
    /// `transportRoleOverride = .user` を付けて payload では user role で送る。
    /// 経緯: 過去セッション (2026-05-04) で system role の nudge では復帰せず、
    /// ユーザーが手動で「続けて」と user message を送ったら継続成功した。仮説は
    /// 「system 末尾は『もう完了モード』のローカル LLM に弱く、user role の方が
    /// 『会話継続』として強いシグナルになる」。文面は「同一タスク継続 / 新
    /// タスクではない / 文面を表に出すな」を明示する形にしている。
    private func appendEmptyResponseNudge(sessionID: UUID) -> UUID? {
        guard let session = session(id: sessionID) else { return nil }
        let id = UUID()
        let nudge = "Continue the SAME task using the tool results above. "
            + "This is an internal continuation request, not a new user task. "
            + "Do not mention this message in your reply. "
            + "Either provide the missing final answer for the user, "
            + "or call the next necessary tool to keep working."
        let msg = ChatMessage(
            id: id,
            role: .system,
            content: nudge,
            createdAt: Date(),
            transportRoleOverride: .systemAsUser
        )
        session.messages.append(msg)
        return id
    }

    /// 新しい assistant プレースホルダ message を末尾に追加し、その class 参照を
    /// 返す。ストリーミング中の token append (`message.content += text`) を呼び出し
    /// 側が直接 ref に対して行えるようにすることで、flush ごとに
    /// `messages.firstIndex(where:)` で履歴全体を線形探索するコストを排除する。
    /// 履歴件数が増えるほど顕著になっていた flush per-call の O(N) を O(1) に。
    @discardableResult
    private func appendAssistantPlaceholder(sessionID: UUID) -> ChatMessage? {
        guard let session = session(id: sessionID) else { return nil }
        let msg = ChatMessage(id: UUID(), role: .assistant, content: "", createdAt: Date())
        session.messages.append(msg)
        return msg
    }

    private func appendToolPlaceholder(sessionID: UUID, callID: String) -> UUID {
        let id = UUID()
        guard let session = session(id: sessionID) else { return id }
        let msg = ChatMessage(
            id: id,
            role: .tool,
            content: "",
            createdAt: Date(),
            toolCallID: callID
        )
        session.messages.append(msg)
        return id
    }

    private func updateToolMessage(sessionID: UUID, messageID: UUID, content: String) {
        guard let session = session(id: sessionID),
              let msgIdx = session.messages.firstIndex(where: { $0.id == messageID })
        else { return }
        session.messages[msgIdx].content = content
        session.messages[msgIdx].completedAt = Date()
    }

    private func attachToolResult(sessionID: UUID, assistantID: UUID, callID: String, result: String, isError: Bool) {
        guard let session = session(id: sessionID),
              let msgIdx = session.messages.firstIndex(where: { $0.id == assistantID })
        else { return }
        guard var calls = session.messages[msgIdx].toolCalls,
              let callIdx = calls.firstIndex(where: { $0.id == callID })
        else { return }
        calls[callIdx].resultText = result
        calls[callIdx].isError = isError
        session.messages[msgIdx].toolCalls = calls
    }

    // MARK: - Text-format tool call fallback

    /// Parse tool calls that the model wrote as plain text (markdown JSON / <tool_call> tags)
    /// instead of using the tool_calls API field.
    static func extractToolCallsFromText(_ text: String) -> [ToolInvocation] {
        var calls: [ToolInvocation] = []

        // Markdown code fences: ```json ... ``` or ``` ... ```
        let fencePattern = "```(?:json|tool_call|tool_calls)?\\s*\\n([\\s\\S]*?)```"
        if let regex = try? NSRegularExpression(pattern: fencePattern) {
            let nsText = text as NSString
            let range = NSRange(location: 0, length: nsText.length)
            for match in regex.matches(in: text, range: range) where match.numberOfRanges >= 2 {
                let block = nsText.substring(with: match.range(at: 1))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if let data = block.data(using: .utf8),
                   let parsed = try? JSONSerialization.jsonObject(with: data)
                {
                    calls.append(contentsOf: extractCalls(from: parsed))
                }
            }
        }

        // <tool_call>{...}</tool_call> tags
        let xmlPattern = "<tool_call>\\s*([\\s\\S]*?)\\s*</tool_call>"
        if let regex = try? NSRegularExpression(pattern: xmlPattern) {
            let nsText = text as NSString
            let range = NSRange(location: 0, length: nsText.length)
            for match in regex.matches(in: text, range: range) where match.numberOfRanges >= 2 {
                let inner = nsText.substring(with: match.range(at: 1))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if let data = inner.data(using: .utf8),
                   let parsed = try? JSONSerialization.jsonObject(with: data)
                {
                    calls.append(contentsOf: extractCalls(from: parsed))
                }
            }
        }

        return calls
    }

    private static func extractCalls(from object: Any) -> [ToolInvocation] {
        if let array = object as? [[String: Any]] {
            return array.compactMap { makeToolInvocation(from: $0) }
        }
        if let dict = object as? [String: Any] {
            if let toolCalls = dict["tool_calls"] as? [[String: Any]] {
                return toolCalls.compactMap { makeToolInvocation(from: $0) }
            }
            if let call = makeToolInvocation(from: dict) {
                return [call]
            }
        }
        return []
    }

    private static func makeToolInvocation(from dict: [String: Any]) -> ToolInvocation? {
        // Names appear under several different keys depending on the model.
        let nestedFunction = dict["function"] as? [String: Any]
        guard let name = (dict["name"] as? String)
            ?? (dict["tool"] as? String)
            ?? (nestedFunction?["name"] as? String)
        else { return nil }

        var argsJSON = "{}"
        let argsValue = dict["arguments"] ?? dict["parameters"] ?? dict["args"] ?? nestedFunction?["arguments"]
        if let argsDict = argsValue as? [String: Any] {
            // CLAUDE.md 規約: JSONSerialization は必ず `.sortedKeys`。同じ引数
            // でもキー順が揺れると `assistant.toolCalls[].arguments` の履歴
            // bytes が turn 跨ぎで安定せず、prompt cache prefix を壊す。
            if let data = try? JSONSerialization.data(withJSONObject: argsDict, options: [.sortedKeys]),
               let str = String(data: data, encoding: .utf8)
            {
                argsJSON = str
            }
        } else if let argsStr = argsValue as? String {
            argsJSON = argsStr
        }

        let id = (dict["id"] as? String) ?? "call_fallback_\(UUID().uuidString.prefix(8))"
        return ToolInvocation(
            id: id,
            name: name,
            arguments: argsJSON,
            resultText: nil,
            isError: false
        )
    }

    // MARK: - Core conversation loop

    private func runConversation(
        sessionID: UUID,
        turnID: UUID,
        baseURL: URL,
        modelName: String,
        targets: [ExplorationTarget]
    ) async {
        // 早期キャンセル race のガード: send() で `isStreaming = true` + spawn Task を
        // 立てた直後、Task が走り出す前に `cancelStreaming()` が呼ばれると
        // `activeTurnID` は nil にされ `isStreaming` は false に落ちる。そのまま
        // ここに来ると state を再点灯してしまうが、defer の `activeTurnID == turnID`
        // ガードで `isStreaming = false` に戻せず張り付く。早期 return で state を
        // 触らずに抜ける。
        guard activeTurnID == turnID else { return }
        isStreaming = true
        lastError = nil
        setPendingContinuation(sessionID: sessionID, value: false)
        let turnStart = Date()
        let configuredMaxToolRounds = maxToolRounds
        var rounds = 0
        var lastFinalAnswer = ""
        // 既定値は cancelled。各 return 経路 / ループ末尾で適切な値に上書きしてから
        // return / 抜ける。defer はこの最終値を turn_summary に流す。
        var exitReason: AgentMetricsLogger.TurnExitReason = .cancelled
        // 最後の streamOnce が返した finish_reason を保持して turn_summary に出す。
        var lastFinishReason: String?
        // ターン中に少なくとも 1 つツールを実行したか。empty_response 自動
        // リトライの発火条件「直前に tool 実行あり」の判定用。完全に空の対話
        // (ユーザーが挨拶しただけ) で空応答が来てもリトライしないように。
        var ranAnyToolThisTurn = false
        // empty_response 自動リトライの発火回数。1 回だけ許可、それ以降は通常の
        // empty_response 経路に落とす (無限ループ防止)。
        var emptyResponseRetries = 0
        // empty_response リトライ用の nudge system message ID。ターン終了 defer で
        // 必ず削除して履歴を汚さない。
        var emptyResponseNudgeID: UUID?
        // auto-retry の per-turn event log。発火・復帰投影・JSONL 出力のソース。
        // 配列で持つのは将来 retry 上限を増やしたときの余地確保 (現状は max 1 件)。
        var autoRetryEvents: [AutoRetryEvent] = []
        // 「いま発火中で、まだ outcome が確定してない」event の ID。
        // 復帰側 assistant が新しく作られるたびに recoveryMetadata を移送、
        // turn 終了時 (defer) に exitReason から outcome を確定させて JSONL に落とす。
        var pendingRetryEventID: UUID?
        defer {
            // 自分のターンが活きてる時だけ isStreaming を落とす。
            // キャンセル直後に新ターンが開始されてた場合、旧 defer が
            // `isStreaming = false` で新ターンを誤って止めるのを防ぐ。
            if activeTurnID == turnID {
                isStreaming = false
            }
            finishTurn(sessionID: sessionID, turnID: turnID)
            // empty_response リトライ用 nudge を最後に必ず削除。次の turn に
            // 持ち越さないため。
            if let id = emptyResponseNudgeID {
                removeMessage(sessionID: sessionID, messageID: id)
            }
            // 未解決の auto-retry event を exitReason から確定させて JSONL に落とす。
            // recoveryMetadata は projection 時点 (placeholder 作成時) に既に
            // assistant に貼られてるが、その時点で outcome は nil。ここで確定値で
            // 入れ直して、UI/transcript export 側からも outcome を読めるようにする。
            if let eventID = pendingRetryEventID,
               let idx = autoRetryEvents.firstIndex(where: { $0.id == eventID })
            {
                let outcome: AutoRetryOutcome = {
                    switch exitReason {
                    case .finalAnswer: return .finalAnswer
                    case .emptyResponse: return .emptyAgain
                    case .cancelled: return .cancelled
                    case .streamError: return .error
                    case .maxRounds: return .maxRounds
                    }
                }()
                autoRetryEvents[idx].outcome = outcome
                let event = autoRetryEvents[idx]
                // 紐づいた assistant がまだ session.messages に残ってれば、outcome
                // 入りの metadata に置き換える。projection 時点では nil だった
                // outcome がここで確定値で埋まる。
                if let resolvedID = event.resolvedAssistantID,
                   let assistant = session(id: sessionID)?.messages.first(where: { $0.id == resolvedID })
                {
                    assistant.recoveryMetadata = RecoveryMetadata(
                        eventID: event.id,
                        triggerRound: event.triggerRound,
                        outcome: outcome
                    )
                }
                // `resolvedRound` は nil のまま渡す: cancel/maxRounds で復帰
                // round が始まる前に終わったケースを「未開始」として JSONL に
                // 残し、`turn_id` を共有する `rounds` 補完で時系列が 1 round
                // ずれないようにする。
                AgentMetricsLogger.shared.logEmptyResponseAutoRetryResolved(
                    turnID: turnID,
                    retryEventID: event.id,
                    triggerRound: event.triggerRound,
                    resolvedRound: event.resolvedRound,
                    resolvedAssistantID: event.resolvedAssistantID,
                    outcome: outcome.rawValue,
                    retryRecovered: event.retryRecovered
                )
                pendingRetryEventID = nil
            }
            // 計測: 完了/中断のいずれの経路でもターン要約を必ず吐く。
            // `displayedTotalContext` は LLM 側の usage 報告に基づく最新値。
            let totalInputChars = session(id: sessionID)
                .map { $0.messages.reduce(0) { $0 + $1.content.count } } ?? 0
            AgentMetricsLogger.shared.logTurnSummary(
                turnID: turnID,
                toolRounds: rounds,
                configuredMaxToolRounds: configuredMaxToolRounds,
                exitReason: exitReason,
                lastFinishReason: lastFinishReason,
                totalInputChars: totalInputChars,
                finalAnswerChars: lastFinalAnswer.count,
                totalContextTokens: BackendStatsService.shared.displayedTotalContext,
                elapsedSeconds: Date().timeIntervalSince(turnStart)
            )

            // 初回 assistant 応答が確定したタイミングで、サイドバー用のセッション
            // タイトルを LLM に短く要約させる。タイトル生成は `AuxiliaryLLMService`
            // (port 8082-8090 で動く別プロセス) 経由なので、メインチャットの
            // KV cache には一切触らない (codex review M2)。
            // 補助 LLM が未起動 / 未有効化なら `.queued` で保留され、起動完了通知
            // (`backfillQueuedTitles`) で後追い生成される (codex review H2)。
            if !lastFinalAnswer.isEmpty {
                generateSessionTitleIfNeeded(sessionID: sessionID)
            }
        }

        // 「直近 user msg に既に payloadContentOverride が付いてる」=「前 turn
        // で preassembly が実際に注入された後の継続 turn」のケースでは再構築を
        // skip する。再構築しても override 冪等ガードで上書きされず embedding/
        // search コストだけ払って結果を捨てるので、build 自体やめる。
        // 注: 「継続 turn かどうか」と「override 済みかどうか」は完全一致しない:
        // 前 turn で preassembly が空だった (= targets 未選択 / Auto-RAG 無効
        // 等) 場合、override は nil のまま継続し、ここで再構築が走る。これは
        // 正しい挙動 (前回空だった原因が解消してれば今回は load する) なので
        // skip ではなく build する。
        // 新しい preassembly が欲しい場合はユーザーが新規 user msg を送る経路。
        let alreadyHasOverride: Bool = {
            guard let session = session(id: sessionID),
                  let userMsg = session.messages.last(where: { $0.role == .user })
            else {
                return false
            }
            return userMsg.payloadContentOverride != nil
        }()

        // CLAUDE.md / AGENTS.md など Global Context の関連チャンクを最新ユーザー
        // 発話に対して引いて、この turn だけ system prompt として追加する。
        // 関係ないクエリでは何も注入されないので ctx を消費しない。
        let preassembled: PreassemblyResult = alreadyHasOverride
            ? PreassemblyResult(text: nil, contexts: [])
            : await buildGlobalContextPreassembly(sessionID: sessionID, targets: targets)
        let globalPreassembly = preassembled.text
        let preassemblyContexts = preassembled.contexts

        // コード Auto-RAG: SemanticIndexService から関連コードチャンクを
        // 引いて来て system message として注入。LLM がツールで探索する手数を減らす
        // のが狙い。`enableCodeAutoRAG` が off / index 不在 / target 未選択なら nil。
        let codeAutoRAG = alreadyHasOverride
            ? nil
            : await buildCodeAutoRAGPreassembly(
                sessionID: sessionID,
                turnID: turnID,
                targets: targets
            )

        // 2 系統の preassembly テキストを結合して 1 つの system message として
        // 流す。順序は CLAUDE.md/AGENTS.md の指示書 → コード本体、で「ルール →
        // 具体例」の流れになる。両方 nil なら preassembly 自体送らない。
        let preassembly: String?
        switch (globalPreassembly, codeAutoRAG) {
        case let (lhs?, rhs?):
            preassembly = lhs + "\n\n" + rhs
        case let (lhs?, nil):
            preassembly = lhs
        case let (nil, rhs?):
            preassembly = rhs
        case (nil, nil):
            preassembly = nil
        }

        // セッションの権限モードはここで snapshot する。turn 跨ぎで mode が変わら
        // ない前提 (`ChatView` 側で最初の user msg 以降は picker を disable) なので、
        // 1 turn の実効ツール集合と system prompt は完全に固定される。
        let sessionMode: SessionMode = session(id: sessionID)?.mode ?? .explore

        // 探索対象の有無に関わらず system prompt を常に作る (現在日時 / mode 行を
        // 載せるため)。
        ensureSystemPrompt(sessionID: sessionID, targets: targets, mode: sessionMode)

        // preassembly は「**直近の user message の `payloadContentOverride` に
        // prepend した形**」で永続化する。`buildPayloadMessages` が override を
        // 優先して payload に乗せるので、全 round の送信に自然に含まれる。
        // 旧実装 (system message を index 1 に挿入→ターン終了で削除) は新ターン
        // 毎にトークン位置がシフトして KV cache prefix を破壊し、3 分超の
        // TTFT スパイクを引き起こしていた。新方式は user msg にバインドして
        // 以後不変なので、ターン跨ぎでも prefix が保たれ cache が生きる。
        applyPreassemblyToLastUser(sessionID: sessionID, text: preassembly)

        // current_datetime のような「対象に依存しない」ツールは常時 expose する。
        var definitions: [[String: Any]] = BuiltinToolProvider.alwaysOnToolDefinitions()
        let alwaysOnNames: Set<String> = Set(
            BuiltinToolProvider.alwaysOnTools.map(\.name)
        )
        // 公開する MCP ツール名を後段の allowlist で使うために蓄積する。
        var advertisedMCPNames: Set<String> = []
        let semanticEnabled = AppSettingsService.shared.settings.semanticSearchState == .enabled
            && EmbeddingServerService.shared.status == .running
            && SemanticIndexService.shared.totalChunks > 0
            && !SemanticIndexService.shared.isIndexing
        if !targets.isEmpty {
            definitions.append(contentsOf: BuiltinToolProvider.openAIToolDefinitions(
                includingSemanticSearch: semanticEnabled
            ))

            // Optionally fold in any registered MCP servers. We don't fail the
            // conversation when MCP is unavailable — the builtin tools alone
            // are enough for code exploration.
            let client = MCPClient.shared
            if !client.isInitialized {
                _ = await client.setup()
            }
            if client.isInitialized, !client.tools.isEmpty {
                let builtinNames = Set(BuiltinToolProvider.tools.map(\.name))
                // MCP ツールは出自不明 (read-only / write-only どちらか保証
                // できない) ので `.command` モード以外では公開しない。`.explore`
                // / `.edit` で公開すると、モードが約束した境界を MCP 経由で
                // 越えられてしまう。
                if sessionMode == .command {
                    // function name で stable sort してから append する。MCP
                    // server 側の `tools/list` 返却順は仕様で定まっておらず、
                    // 接続のたびに揺れると `tools[]` 配列の bytes が変わって
                    // llama.cpp の prompt cache prefix が壊れる。
                    let mcpDefs = client.openAIToolDefinitions()
                        .filter { def in
                            guard let function = def["function"] as? [String: Any],
                                  let name = function["name"] as? String
                            else { return true }
                            return !builtinNames.contains(name)
                        }
                        .sorted { lhs, rhs in
                            let lname = (lhs["function"] as? [String: Any])?["name"] as? String ?? ""
                            let rname = (rhs["function"] as? [String: Any])?["name"] as? String ?? ""
                            return lname < rname
                        }
                    for def in mcpDefs {
                        if let function = def["function"] as? [String: Any],
                           let name = function["name"] as? String
                        {
                            advertisedMCPNames.insert(name)
                        }
                    }
                    definitions.append(contentsOf: mcpDefs)
                }
            }
        }

        // Mode フィルタ: `.explore` / `.edit` / `.command` で許される builtin
        // 集合に絞る。always-on (`current_datetime`) は mode に関わらず通す。
        let modeAllowedBuiltin = BuiltinToolProvider.allowedBuiltinNames(
            in: sessionMode,
            semanticSearchEnabled: semanticEnabled
        )
        definitions = definitions.filter { def in
            guard let function = def["function"] as? [String: Any],
                  let name = function["name"] as? String
            else { return false }
            if alwaysOnNames.contains(name) { return true }
            if BuiltinToolProvider.handles(name) {
                return modeAllowedBuiltin.contains(name)
            }
            // MCP は advertisedMCPNames に既に積んだ集合だけ通す
            // (上の `.command` ガードで弾けてれば空集合)。
            return advertisedMCPNames.contains(name)
        }

        // PoC #1: tool_benchmark_mode に応じて `tools[]` を更に絞る。動的ツール
        // ロードを入れる前に「ツール定義の総量が first-token latency に効いて
        // いるか」を確かめるための一時スイッチ。`.full` は本番動作、それ以外は
        // チャットの動作が壊れる前提で TTFT サンプル取得にだけ使う。
        let benchmarkMode = AppSettingsService.shared.settings.toolBenchmarkMode
        if benchmarkMode != .full {
            let allowed: Set<String> = {
                switch benchmarkMode {
                case .full:
                    return [] // unreachable
                case .coreOnly:
                    return [
                        "read_file",
                        "search_files",
                        "search_files_regex",
                        "grep",
                        "Write",
                        "Edit",
                        "semantic_search",
                        "current_datetime",
                    ]
                case .minimal:
                    return ["read_file"]
                }
            }()
            definitions = definitions.filter { def in
                guard let function = def["function"] as? [String: Any],
                      let name = function["name"] as? String
                else { return false }
                return allowed.contains(name)
            }
        }

        // この turn で公開するツール名集合。`executeToolCalls` / text fallback
        // 経路で「この turn では公開してないツール」をモデルが幻覚した場合に
        // dispatch 前で reject するための allowlist として使う。これがモード
        // 境界の本丸 (= ツール名を tools[] から外すだけでは text fallback で
        // 幻覚されてすり抜けるので、実行時に名前で弾く)。
        let advertisedToolNames: Set<String> = Set(
            definitions.compactMap { def -> String? in
                guard let function = def["function"] as? [String: Any] else { return nil }
                return function["name"] as? String
            }
        )

        let toolDefinitions: [[String: Any]]? = definitions.isEmpty ? nil : definitions

        while rounds < configuredMaxToolRounds {
            rounds += 1

            if Task.isCancelled {
                exitReason = .cancelled
                return
            }

            guard let assistantMessage = appendAssistantPlaceholder(sessionID: sessionID) else {
                exitReason = .cancelled
                return
            }
            let assistantID = assistantMessage.id
            // 最初のラウンドの assistant にだけ preassembly チップ用の参照を付ける。
            // ツール継続ラウンドにも付けると会話ビューが冗長になるため。
            if rounds == 1, !preassemblyContexts.isEmpty {
                assistantMessage.preassemblyContexts = preassemblyContexts
            }

            // auto-retry の recovery バッジは「retry 直後の placeholder」に **1 度
            // だけ** 付ける。続く tool-call ラウンドや final answer は通常の会話
            // フローなので、バッジが移動 / 増殖しないように `resolvedAssistantID`
            // が未設定の時だけ projection する。これで 1 turn の中に必ず 1 個の
            // assistant にだけ recoveryMetadata が乗る形になる。
            // (以前は毎 round で前から剥がして新に貼り直してたが、ユーザー報告で
            //  「retry 以降の全 assistant にバッジが出続ける」現象が出たので簡素化)
            if let eventID = pendingRetryEventID,
               let idx = autoRetryEvents.firstIndex(where: { $0.id == eventID }),
               autoRetryEvents[idx].resolvedAssistantID == nil
            {
                let event = autoRetryEvents[idx]
                assistantMessage.recoveryMetadata = RecoveryMetadata(
                    eventID: event.id,
                    triggerRound: event.triggerRound,
                    outcome: nil
                )
                autoRetryEvents[idx].resolvedAssistantID = assistantID
                autoRetryEvents[idx].resolvedRound = rounds
            }

            // この round で nudge が payload に含まれるかどうかを保存しておく。
            // streamOnce の後で「nudge は仕事を終えた」ので即座に削除する。
            // defer 削除だけだと retry round が tool call を選んだ場合に nudge
            // が turn 中ずっと居残って恒久 instruction 化してしまう。
            let nudgeWasPresent = emptyResponseNudgeID != nil

            // preassembly は session.messages に turn スコープの system message
            // として既に挿入済みなので、streamOnce には渡さない (=nil)。
            // buildPayloadMessages が session.messages を変換する時に自然に拾う。
            let result = await streamOnce(
                sessionID: sessionID,
                turnID: turnID,
                round: rounds,
                nudgePresent: nudgeWasPresent,
                assistantMessage: assistantMessage,
                baseURL: baseURL,
                modelName: modelName,
                toolDefinitions: toolDefinitions
            )
            // round-local の finish_reason。retry 判定はこの round の値だけを見る
            // (前 round の "stop" が居残って誤発火するのを防ぐ)。turn_summary 用の
            // `lastFinishReason` は rolling-last-non-nil で維持する。
            let currentRoundFinishReason = result.finishReason
            if let reason = currentRoundFinishReason {
                lastFinishReason = reason
            }

            // nudge は payload に乗ってこの round の出力を矯正する役目を終えた。
            // 後続 round に居残らせない。
            if nudgeWasPresent, let id = emptyResponseNudgeID {
                removeMessage(sessionID: sessionID, messageID: id)
                emptyResponseNudgeID = nil
            }

            // retry が pending の状態でこの round が「何かしら出力できた」(=
            // non-empty content か tool_calls あり) なら retryRecovered を立てる。
            // outcome (turn 全体の終了経路) と独立に「retry 自身は機能したか」を
            // 集計できるようにするため、ここで早めに反映しておく。max_rounds で
            // 抜けたケースでも retry は復帰してたかを後段で判別できる。
            if let eventID = pendingRetryEventID,
               let idx = autoRetryEvents.firstIndex(where: { $0.id == eventID }),
               !autoRetryEvents[idx].retryRecovered
            {
                let producedContent = !assistantMessage.content
                    .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                let producedToolCalls = !result.toolCalls.isEmpty
                if producedContent || producedToolCalls {
                    autoRetryEvents[idx].retryRecovered = true
                }
            }

            if assistantMessage.completedAt == nil {
                assistantMessage.completedAt = Date()
                // Markdown 解析をバックグラウンドで先回りキャッシュ。ユーザーが
                // 履歴を上にスクロールして久しぶりにこの行が realize された時、
                // 同期 parse / AttributedString 構築が走らないようにする。
                MarkdownText.prewarm(content: assistantMessage.content)
            }

            if Task.isCancelled {
                exitReason = .cancelled
                return
            }
            if let err = result.error {
                lastError = err
                exitReason = .streamError
                return
            }

            var calls = result.toolCalls
            if calls.isEmpty {
                // Fallback: some local models emit tool calls as text instead of using
                // the proper tool_calls field. Try to recover them from the assistant content.
                calls = Self.extractToolCallsFromText(assistantMessage.content)
            }

            if calls.isEmpty {
                // `\n` だけ返るような whitespace-only の応答も「実質空」として扱う。
                // 単純な `.isEmpty` だと final_answer 経路に流れて `final_answer_chars`
                // が小さい異常 turn として観察しづらくなる。
                let assistantContentEmpty = assistantMessage.content
                    .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                // 自動リトライ条件:
                //   - content が空 (whitespace のみも含む)
                //   - 直前に少なくとも 1 つの tool が走っている (= モデルが
                //     早期に「やめた」可能性が高い)
                //   - **この round** で finish_reason="stop" が返ってきた
                //     (length 切り捨て・nil = stream 中断 / error は別経路)
                //   - これまでにこのターンで 1 回もリトライしていない
                // ローカル LLM は Edit を 1 回打った直後に「終わった」と誤判断して
                // 空応答で stop することがある (実測 turn 350 秒で起きた)。
                // 「nudge を 1 回出して再回答を促す」ことで救済する。
                let shouldAutoRetry =
                    assistantContentEmpty
                        && ranAnyToolThisTurn
                        && currentRoundFinishReason == "stop"
                        && emptyResponseRetries < 1
                if shouldAutoRetry {
                    emptyResponseRetries += 1
                    // event を pending として登録。次 round の placeholder 作成時に
                    // recoveryMetadata が projection され、turn 終了時に outcome が
                    // 確定して JSONL `..._resolved` に落ちる。
                    let event = AutoRetryEvent(
                        id: UUID(),
                        triggerRound: rounds,
                        resolvedRound: nil,
                        resolvedAssistantID: nil,
                        outcome: nil,
                        retryRecovered: false
                    )
                    autoRetryEvents.append(event)
                    pendingRetryEventID = event.id
                    AgentMetricsLogger.shared.logEmptyResponseAutoRetry(
                        turnID: turnID,
                        retryEventID: event.id,
                        triggerRound: rounds
                    )
                    // 空のままの assistant placeholder を取り除く。残すと履歴に
                    // "empty assistant turn" が積み上がってモデル/UI が混乱する。
                    removeMessage(sessionID: sessionID, messageID: assistantID)
                    // nudge を 1 回だけ挿入。次 round の streamOnce 後に即削除される。
                    if emptyResponseNudgeID == nil {
                        emptyResponseNudgeID = appendEmptyResponseNudge(sessionID: sessionID)
                    }
                    continue
                }
                lastFinalAnswer = assistantMessage.content
                // content が空かどうかで「正常終了」と「モデルが何も返さなかった」を
                // 区別する。後者は context 飽和や llama-server の挙動で起きうるが、
                // 単に「最終回答」と区別できないと原因切り分けに困る。
                exitReason = assistantContentEmpty ? .emptyResponse : .finalAnswer
                return
            }

            assistantMessage.toolCalls = calls
            ranAnyToolThisTurn = true
            await executeToolCalls(
                sessionID: sessionID,
                turnID: turnID,
                assistantID: assistantID,
                calls: calls,
                advertisedToolNames: advertisedToolNames,
                sessionMode: sessionMode
            )
        }

        // Loop exited due to maxToolRounds — tool calls remain pending.
        exitReason = .maxRounds
        setPendingContinuation(sessionID: sessionID, value: true)
    }

    private struct StreamResult {
        var toolCalls: [ToolInvocation] = []
        var error: String?
        /// llama-server / mlx_proxy が返す `finish_reason`
        /// (`stop` / `length` / `tool_calls` 等)。`empty_response` 経路で抜けた時に
        /// 「length 切り捨て」なのか「stop で打ち切り」なのかを後段で識別するために
        /// 保持する。SSE 完了まで届かなかった場合は nil。
        var finishReason: String?
        /// 最初の SSE データチャンクが到着した時刻。`stream_round` メトリクスで
        /// `request 送信 → first byte` の時間 (TTFT) を出すために使う。HTTP エラー
        /// 等でデータが届かないまま終わった場合は nil。
        var firstByteAt: Date?
    }

    /// auto-retry の 1 サイクル分のイベント。`runConversation` 内のローカル
    /// 配列にだけ生え、turn 終了時に JSONL `empty_response_auto_retry_resolved` に
    /// 落として終わる。UI 側へは `ChatMessage.recoveryMetadata` 経由で投影する。
    /// 1 turn 内で複数発火させたくなった時の余地として配列で持つ
    /// (現状は `emptyResponseRetries < 1` で上限 1 件)。`AutoRetryOutcome` 自体は
    /// `RecoveryMetadata` も参照するため `Models/ChatSession.swift` に置いている。
    fileprivate struct AutoRetryEvent {
        let id: UUID
        let triggerRound: Int
        var resolvedRound: Int?
        var resolvedAssistantID: UUID?
        var outcome: AutoRetryOutcome?
        /// 「retry 自身が機能したか」を `outcome` (turn 終了経路) と独立に表す。
        /// retry 発火後の round が一度でも non-empty content か tool_calls を出せば
        /// `true`。`outcome == .maxRounds` でも `retryRecovered == true` なら
        /// 「retry は復帰したが loop が長く回って上限到達」と判別できる。
        var retryRecovered: Bool
    }

    /// 最新ユーザー発話に対して GlobalContextIndexService を semantic_search し、
    /// 関連スコア閾値を超えたチャンクだけを system prompt 風に整形して返す。
    /// 何も該当しなければ `text` は nil、`contexts` は空配列を返す。
    private struct PreassemblyResult {
        let text: String?
        let contexts: [PreassemblyContextRef]
    }

    /// コード Auto-RAG の最大注入文字数。これを超えると後続の chunk を捨てる。
    /// LLM のコンテキストを過度に消費しないためのハード上限。
    private static let codeAutoRAGCharLimit = 4000

    /// `SemanticIndexService.search` を最新ユーザー発話で叩いて、関連コードチャンクを
    /// `<relevant_code path=... lines=...>` 形式の system message として組み立てる。
    /// `enableCodeAutoRAG` がオフ・semantic 検索が無効・対象 target が無い等のケースで
    /// は何も注入せず `nil` を返す。
    /// 推奨パラメータ: `k=6, minScore=0.5, maxPerFile=1, mergeAdjacent=true`、
    /// 対象 target を必ず絞る (= scope 外チャンクの取り込みを防ぐ)。
    private func buildCodeAutoRAGPreassembly(
        sessionID: UUID,
        turnID: UUID,
        targets: [ExplorationTarget]
    ) async -> String? {
        let logger = AgentMetricsLogger.shared
        guard AppSettingsService.shared.settings.enableCodeAutoRAG else {
            logger.logCodeAutoRAGSkipped(turnID: turnID, reason: .featureDisabled)
            return nil
        }
        guard !targets.isEmpty else {
            logger.logCodeAutoRAGSkipped(turnID: turnID, reason: .noTargets)
            return nil
        }
        let semantic = SemanticIndexService.shared
        guard semantic.totalChunks > 0 else {
            logger.logCodeAutoRAGSkipped(turnID: turnID, reason: .noIndex)
            return nil
        }
        guard !semantic.isIndexing else {
            logger.logCodeAutoRAGSkipped(turnID: turnID, reason: .indexingInProgress)
            return nil
        }
        guard EmbeddingServerService.shared.status == .running else {
            logger.logCodeAutoRAGSkipped(turnID: turnID, reason: .embeddingServerOff)
            return nil
        }

        guard let session = sessions.first(where: { $0.id == sessionID }) else {
            logger.logCodeAutoRAGSkipped(turnID: turnID, reason: .noSession)
            return nil
        }
        guard let lastUser = session.messages.reversed().first(where: { $0.role == .user })?.content,
              !lastUser.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            logger.logCodeAutoRAGSkipped(turnID: turnID, reason: .emptyUserMessage)
            return nil
        }

        // 必ず現セッションの選択 target に絞る。複数 worktree が index
        // されてる時に関係ない repo のコードが他セッションに漏れるのを防ぐ。
        let allowedIDs = Set(targets.map(\.id))
        let results: [SearchResult]
        do {
            results = try await semantic.search(
                query: lastUser,
                k: 6,
                targetIDs: allowedIDs,
                minScore: 0.5,
                maxPerFile: 1,
                mergeAdjacent: true
            )
        } catch {
            // `error.localizedDescription` は埋め込みサーバーが 500 で返した
            // body 文字列を含みうる (SemanticIndexService.embed 参照)。
            // 機微情報や入力断片が JSONL に残るのを避けるため、ここでは
            // domain + code までに正規化する。生メッセージが要るときは
            // `lastError` 経由で UI に出てるのでそちらで確認する。
            let nsError = error as NSError
            logger.logCodeAutoRAGSkipped(
                turnID: turnID,
                reason: .searchError,
                detail: "\(nsError.domain)#\(nsError.code)"
            )
            return nil
        }
        // ヒット 0 件は「attempted, chunkCount=0」として injected 経路で記録する。
        // skip ではなく「検索したが該当無し」という情報。
        guard !results.isEmpty else {
            logger.logCodeAutoRAGInjected(
                turnID: turnID,
                chunkCount: 0,
                charCount: 0,
                topScore: nil,
                truncated: false
            )
            return nil
        }

        // 上限文字数を超えたら超過分を捨てる。素朴に「最初に超えた時点で
        // break」だと top1 が単独で巨大なときに後続の小さい有用 chunk まで
        // 巻き添えで捨ててしまうので、`continue` で「fit するものだけ拾う」
        // 走査にし、skip した chunk があった事実だけ truncated フラグで
        // 記録する。
        var lines: [String] = []
        lines.append("Relevant code chunks for the user's question (auto-retrieved by semantic search; cite the path/lines when you use them):")
        var totalChars = lines[0].count
        var includedCount = 0
        var truncated = false
        for match in results {
            let header = "--- \(match.relativePath) L\(match.startLine)-\(match.endLine) (score \(String(format: "%.2f", match.score))) ---"
            // header + 改行 + content + 改行
            let chunkChars = header.count + 1 + match.content.count + 1
            if totalChars + chunkChars > Self.codeAutoRAGCharLimit {
                truncated = true
                continue
            }
            lines.append(header)
            lines.append(match.content)
            totalChars += chunkChars
            includedCount += 1
        }

        // top1 が cap を単独で超えてて、かつ他に拾えた chunk が無いなら、せめて
        // top1 を頭から切り詰めて注入する fallback を出す。すでに top1 自身は
        // 大きすぎて入らなかったので `truncated` は true、`includedCount == 0`。
        // top2+ から fit する chunk が拾えてた場合は無理に excerpt を入れない
        // (情報量と一貫性のバランス)。
        if includedCount == 0, let top = results.first {
            return buildTruncatedFallback(turnID: turnID, top: top)
        }

        // top1 単独で cap 超過したけど、他の chunk は拾えてるケース。RAG 主目的は
        // 達成できてるので excerpt は追加しない。`truncated=true` で「拾えなかった
        // 高スコア候補があった」事実だけログに残す。
        let text = lines.joined(separator: "\n")
        logger.logCodeAutoRAGInjected(
            turnID: turnID,
            chunkCount: includedCount,
            charCount: text.count,
            topScore: results.first?.score,
            truncated: truncated
        )
        return text
    }

    /// `codeAutoRAGCharLimit` を超えるサイズのチャンクしか拾えなかった場合の fallback。
    /// トップ 1 件を「先頭 `fallbackHeadLines` 行 + 先頭 `fallbackHeadChars` 字」
    /// に切り詰めて注入する。ヘッダに `[head excerpt only]` と明記して LLM 側に
    /// 「これは先頭抜粋」と分かるようにする。`truncated_to_zero` の救済として
    /// injected 経路で記録 (`isFallback: true`)。
    private func buildTruncatedFallback(
        turnID: UUID,
        top: SearchResult
    ) -> String? {
        let headChars = Self.codeAutoRAGFallbackHeadChars
        let headLines = Self.codeAutoRAGFallbackHeadLines
        let truncatedContent = Self.headExcerpt(
            top.content, maxLines: headLines, maxChars: headChars
        )
        let header = "--- \(top.relativePath) L\(top.startLine)-\(top.endLine) "
            + "(score \(String(format: "%.2f", top.score)), head excerpt only) ---"
        let intro = "Relevant code chunks for the user's question "
            + "(auto-retrieved by semantic search, the top hit was too large so only "
            + "its first \(headLines) lines are shown; call read_file for the rest):"
        let text = [intro, header, truncatedContent].joined(separator: "\n")
        AgentMetricsLogger.shared.logCodeAutoRAGInjected(
            turnID: turnID,
            chunkCount: 1,
            charCount: text.count,
            topScore: top.score,
            truncated: true,
            isFallback: true
        )
        return text
    }

    /// 文字列を先頭から `maxLines` 行 / `maxChars` 文字のうち**短い方**で切り詰めて
    /// 返す。fallback 注入のサイズを安全側に倒すための二重制限。
    private static func headExcerpt(_ content: String, maxLines: Int, maxChars: Int) -> String {
        let lines = content.components(separatedBy: "\n")
        let head = Array(lines.prefix(maxLines))
        var headText = head.joined(separator: "\n")
        if headText.count > maxChars {
            headText = String(headText.prefix(maxChars))
        }
        return headText
    }

    /// fallback 注入時の先頭抜粋上限 (行数 / 文字数)。N=80 行は LLM
    /// コンテキストを圧迫しすぎるので、40-60 行 + 1500-2500 字のレンジに
    /// 収まる値を採用。
    private static let codeAutoRAGFallbackHeadLines = 50
    private static let codeAutoRAGFallbackHeadChars = 2000

    private func buildGlobalContextPreassembly(
        sessionID: UUID,
        targets: [ExplorationTarget]
    ) async -> PreassemblyResult {
        let service = GlobalContextIndexService.shared
        guard service.totalChunks > 0 else { return PreassemblyResult(text: nil, contexts: []) }
        guard EmbeddingServerService.shared.status == .running else {
            return PreassemblyResult(text: nil, contexts: [])
        }

        guard let session = sessions.first(where: { $0.id == sessionID }) else {
            return PreassemblyResult(text: nil, contexts: [])
        }
        guard let lastUser = session.messages.reversed().first(where: { $0.role == .user })?.content,
              !lastUser.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return PreassemblyResult(text: nil, contexts: []) }

        // 空の Set を渡すことで「project chunk は一切採らない (global のみ)」を表す。
        // nil を渡すと service 側で「フィルタ無し = 全 project の指示書も混ざる」の
        // 意味になってしまい、my-app 等の関係ないプロジェクトの CLAUDE.md
        // が他セッションに漏れ出す不具合になる。
        let allowedIDs = Set(targets.map(\.id))
        do {
            let results = try await service.search(
                query: lastUser,
                topK: 5,
                threshold: 0.5,
                allowedTargetIDs: allowedIDs
            )
            guard !results.isEmpty else { return PreassemblyResult(text: nil, contexts: []) }
            var lines: [String] = []
            lines.append("Relevant context from project instructions (use this to inform your answer; cite if you draw on it):")
            var contexts: [PreassemblyContextRef] = []
            for match in results {
                let scope = match.scope == .global ? "global" : "project"
                let score = String(format: "%.2f", match.score)
                lines.append("--- [\(scope)] \(match.sourceLabel) L\(match.startLine)-\(match.endLine) (relevance \(score)) ---")
                lines.append(match.content)
                contexts.append(PreassemblyContextRef(
                    scopeLabel: scope,
                    sourceLabel: match.sourceLabel,
                    startLine: match.startLine,
                    endLine: match.endLine,
                    score: match.score
                ))
            }
            return PreassemblyResult(text: lines.joined(separator: "\n"), contexts: contexts)
        } catch {
            return PreassemblyResult(text: nil, contexts: [])
        }
    }

    private func streamOnce(
        sessionID: UUID,
        turnID: UUID,
        round: Int,
        nudgePresent: Bool,
        assistantMessage: ChatMessage,
        baseURL: URL,
        modelName: String,
        toolDefinitions: [[String: Any]]?
    ) async -> StreamResult {
        var output = StreamResult()

        guard let session = session(id: sessionID) else { return output }
        let payloadMessages = buildPayloadMessages(messages: session.messages.dropLast())

        var body: [String: Any] = [
            "model": modelName,
            "messages": payloadMessages,
            "stream": true,
            "stream_options": ["include_usage": true],
        ]
        if let tools = toolDefinitions, !tools.isEmpty {
            body["tools"] = tools
        }

        // Make sure maxContext is known before the first response arrives so
        // the stats bar has a denominator to render.
        let stats = BackendStatsService.shared
        if stats.maxContext == nil {
            await stats.refreshMaxContext(serverURL: baseURL, model: ConfigService.shared.selectedModel())
        }

        // `.sortedKeys` で dict キーの並びを確定させる。Swift の `[String: Any]`
        // は実装依存で順序が変わりうるので、同じ logical 内容でも毎回違う bytes
        // が出ることがあり、llama.cpp の prompt cache prefix matching が壊れる
        // 原因になる。静的化する代償は「初回はキャッシュが一度崩れる」だけで、
        // 以後は安定する。
        guard let bodyData = try? JSONSerialization.data(
            withJSONObject: body,
            options: [.sortedKeys]
        ) else {
            output.error = "リクエスト構築に失敗しました"
            return output
        }

        var request = URLRequest(url: baseURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.httpBody = bodyData

        // PoC #1 計測: リクエスト送信直前の時刻を保持して、最初の SSE データ
        // 到着時刻 (`firstByteAt`) との差分を TTFT としてログに残す。動的ツール
        // ロード設計を入れる前に「ツール定義の長さが本当に first-token latency に
        // 効いているか」を検証するためのサンプル取得が目的。
        let requestSentAt = Date()
        let toolsBytes: Int = {
            guard let tools = toolDefinitions, !tools.isEmpty else { return 0 }
            // CLAUDE.md 規約: dict キー順を `.sortedKeys` で固定。実際の送信
            // payload 側 (`bodyData`) も同じく sortedKeys で作るので、計測値が
            // それと一致して turn 跨ぎで再現可能になる。
            return (try? JSONSerialization.data(withJSONObject: tools, options: [.sortedKeys]).count) ?? 0
        }()

        // 最初のバイトが届くまでの待ち時間を UI 側で「再計算中」として可視化する
        // ためのフラグ。セッション切替で KV cache が捨てられたあとはここが
        // 数十秒かかることがあり、ユーザーが固まったと誤認するのを防ぐ。
        // 旧ターンが非同期に走ってる間に新ターンが session.awaitingFirstByteSince
        // をセットしたあと、こっちが上書き / クリアしないように turnID で守る。
        if activeTurnID == turnID {
            session.turnState.awaitingFirstByteSince = Date()
        }

        // SSE 消費ループは MainActor から逃がす。旧実装は streamOnce 自体が
        // `@MainActor` の継承で MainActor 上で動いており、`for await` が yield
        // するたびに main actor が再開して `pendingText += text` 等を実行する
        // ため、トークン密度の高いモデルだと UI 入力 / スクロールと競合して
        // 引っかかる。下記 detached task は accumulator を main actor 外で回し、
        // UI 反映 (assistantMessage.content / Stats / awaitingFirstByteSince) は
        // 30ms ごとに 1 回だけ MainActor.run で集約 flush する。
        let captureTurnID = turnID
        let captureSessionID = sessionID
        let consumed = await Self.consumeStream(
            request: request,
            assistantMessage: assistantMessage,
            sessionID: captureSessionID,
            turnID: captureTurnID,
            service: self
        )
        output.error = consumed.error
        output.toolCalls = consumed.toolCalls
        output.finishReason = consumed.finishReason

        // ストリームが空のまま終了するケース (HTTP エラーで即 finish 等) でも
        // 必ずクリアして UI を「待ち」状態のままにしないようにする。
        // ただし新ターンに切り替わってる場合は触らない (race ガード)。
        if activeTurnID == turnID {
            session.turnState.awaitingFirstByteSince = nil
        }
        output.firstByteAt = consumed.firstByteAt

        // PoC #1: ラウンド単位で {tools_count, tools_bytes, prompt_bytes,
        // first_byte_ms} を JSONL に流す。後段で `jq -c 'select(.kind ==
        // "stream_round")'` でフィルタして round 別 / tools_bytes 別の TTFT
        // 分布を見る想定。
        let firstByteMs: Int? = consumed.firstByteAt.map {
            Int($0.timeIntervalSince(requestSentAt) * 1000)
        }
        // preassembly 効果を可視化するために、現在 turn の最終 user msg に
        // 紐付いてる payloadContentOverride のうち、`content` を超える分の
        // バイト数を「override overhead」として記録する。ラッパー文字列
        // (`[TURN-LOCAL CONTEXT]\n...\n[END CONTEXT]\n\n`) のバイトも含む。
        let lastUserMsg = session.messages.last(where: { $0.role == .user })
        let preassemblyOverheadBytes: Int = {
            guard let userMsg = lastUserMsg,
                  let override = userMsg.payloadContentOverride else { return 0 }
            return max(0, override.utf8.count - userMsg.content.utf8.count)
        }()
        let userBytes = lastUserMsg?.content.utf8.count ?? 0
        // この round の payload に並んだ tool message の content バイト合計。
        // 累積した tool 出力の重さを round 推移で追える。
        let toolMessages = session.messages.filter { $0.role == .tool }
        let toolResultBytesTotal = toolMessages.reduce(0) { $0 + $1.content.utf8.count }
        let lastToolResultBytes = toolMessages.last?.content.utf8.count ?? 0
        // per-message hash + payload 全体 hash を取って後で diff にかける。
        // bodyData は messages + tools + 他フィールドを含む payload 全体。
        let payloadHash = Self.shortHash(of: bodyData)
        let payloadMessageDigests = Self.payloadMessageDigests(payloadMessages)
        AgentMetricsLogger.shared.logStreamRound(
            turnID: turnID,
            round: round,
            toolsCount: toolDefinitions?.count ?? 0,
            toolsBytes: toolsBytes,
            promptBytes: bodyData.count,
            preassemblyPayloadOverheadBytes: preassemblyOverheadBytes,
            userBytes: userBytes,
            toolResultBytesTotal: toolResultBytesTotal,
            lastToolResultBytes: lastToolResultBytes,
            messageCount: session.messages.count,
            payloadMessageCount: payloadMessages.count,
            payloadHash: payloadHash,
            payloadMessages: payloadMessageDigests,
            nudgePresent: nudgePresent,
            firstByteMs: firstByteMs
        )

        return output
    }

    /// SSE イベントを MainActor 外で消費し、テキスト追記・トークン統計・最初の
    /// バイト到達フラグを 30ms 単位でまとめて MainActor に反映する。トークン
    /// ごとに main actor へ復帰する旧実装の cost を抑えて、ストリーミング中の
    /// UI 操作 (スクロール・入力) と競合しにくくする。
    private nonisolated static func consumeStream(
        request: URLRequest,
        assistantMessage: ChatMessage,
        sessionID: UUID,
        turnID: UUID,
        service: ChatService
    ) async -> StreamResult {
        var output = StreamResult()
        var accumulating: [Int: ToolInvocation] = [:]
        var pendingText = ""
        var pendingTokens = 0
        var lastFlushAt = Date()
        var clearedFirstByte = false
        let flushInterval: TimeInterval = 0.030

        func flush(force: Bool = false) async {
            let textToFlush = pendingText
            let tokensToFlush = pendingTokens
            let needsClearFirstByte = !clearedFirstByte
            if textToFlush.isEmpty, tokensToFlush == 0, !needsClearFirstByte, !force {
                return
            }
            pendingText = ""
            pendingTokens = 0
            // PoC 計測用: 「実データを伴う初回 flush」だけ firstByteAt を確定する。
            // 旧コードは usage 等で起きる空 force-flush で clearedFirstByte を倒して
            // 早期に `awaitingFirstByteSince` をクリアしていたのでその挙動はそのまま
            // 維持し、firstByteAt の確定は『実バイト到達』に限定する (TTFT として
            // 意味のある値にするため)。
            let hadData = !textToFlush.isEmpty || tokensToFlush > 0
            if output.firstByteAt == nil, hadData {
                output.firstByteAt = Date()
            }
            await MainActor.run {
                if !textToFlush.isEmpty {
                    // ChatMessage は class なので ref 経由で直接 append。
                    // 配列線形探索なし & 30ms に 1 回だけ MainActor を取る。
                    assistantMessage.content += textToFlush
                }
                if tokensToFlush > 0 {
                    BackendStatsService.shared.recordOutputTokens(count: tokensToFlush)
                }
                if needsClearFirstByte,
                   service.activeTurnID == turnID,
                   let session = service.session(id: sessionID),
                   session.turnState.awaitingFirstByteSince != nil
                {
                    session.turnState.awaitingFirstByteSince = nil
                }
            }
            clearedFirstByte = true
            lastFlushAt = Date()
        }

        let events = streamSSE(request: request)
        for await event in events {
            if Task.isCancelled { break }
            switch event {
            case let .contentDelta(text):
                pendingText += text
                pendingTokens += 1
            case let .toolCallDelta(deltas):
                for call in deltas {
                    var existing = accumulating[call.index] ?? ToolInvocation(
                        id: "",
                        name: "",
                        arguments: "",
                        resultText: nil,
                        isError: false
                    )
                    if let id = call.id { existing.id = id }
                    if let name = call.function?.name { existing.name = name }
                    if let args = call.function?.arguments { existing.arguments += args }
                    accumulating[call.index] = existing
                }
                pendingTokens += 1
            case let .usage(prompt, completion, total):
                // バッファされたトークン数も先に flush しておかないと、
                // turnOutputTokens の最終確定値とユーザーが見るカウンタがズレる。
                await flush(force: true)
                await MainActor.run {
                    BackendStatsService.shared.setUsage(
                        promptTokens: prompt,
                        completionTokens: completion,
                        totalTokens: total
                    )
                }
            case let .finishReason(reason):
                // 最後の finishReason だけが意味を持つ (ツール呼び出し中の中間
                // finish_reason は来ない想定だが、念のため上書きしていく)。
                output.finishReason = reason
            case let .error(message):
                output.error = message
                await flush(force: true)
                output.toolCalls = accumulating.keys.sorted()
                    .compactMap { accumulating[$0] }
                    .filter { !$0.id.isEmpty && !$0.name.isEmpty }
                return output
            }

            if Date().timeIntervalSince(lastFlushAt) >= flushInterval {
                await flush()
            }
        }
        await flush(force: true)

        // Finalize tool calls in original index order
        output.toolCalls = accumulating.keys.sorted()
            .compactMap { accumulating[$0] }
            .filter { !$0.id.isEmpty && !$0.name.isEmpty }
        return output
    }

    // MARK: - SSE consumption (off MainActor)

    fileprivate enum StreamEvent {
        case contentDelta(String)
        case toolCallDelta([StreamChunk.ToolCallDelta])
        case usage(prompt: Int, completion: Int, total: Int)
        case finishReason(String)
        case error(String)
    }

    /// SSE 用の専用 URLSession。`URLSession.shared` のデフォルト 60 秒だと、
    /// セッション切替で KV cache が捨てられたあとの長い prompt 再評価
    /// (最初の token が出るまで何のデータも流れない) を待ちきれず通信エラーになる。
    /// `timeoutIntervalForRequest` は「次のバイトが届くまでの最大無音時間」、
    /// `timeoutIntervalForResource` はリクエスト全体の上限。
    private nonisolated static let sseSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 300
        config.timeoutIntervalForResource = 3600
        return URLSession(configuration: config)
    }()

    /// SSE バイト読み取りと JSON デコードを MainActor 外で走らせる。返した
    /// AsyncStream を MainActor 側で `for await` すれば、デコード結果だけが
    /// MainActor に戻ってくる。
    private nonisolated static func streamSSE(request: URLRequest) -> AsyncStream<StreamEvent> {
        AsyncStream { continuation in
            let task = Task.detached {
                do {
                    let (bytes, response) = try await sseSession.bytes(for: request)
                    if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                        continuation.yield(.error("HTTPエラー: \(http.statusCode)"))
                        continuation.finish()
                        return
                    }

                    let decoder = JSONDecoder()
                    for try await line in bytes.lines {
                        try Task.checkCancellation()
                        guard line.hasPrefix("data: ") else { continue }
                        let payload = String(line.dropFirst(6))
                        if payload == "[DONE]" { break }
                        guard let data = payload.data(using: .utf8) else { continue }
                        guard let chunk = try? decoder.decode(StreamChunk.self, from: data) else { continue }

                        if let usage = chunk.usage {
                            continuation.yield(.usage(
                                prompt: usage.prompt_tokens,
                                completion: usage.completion_tokens,
                                total: usage.total_tokens
                            ))
                        }

                        guard let choice = chunk.choices.first else { continue }

                        if let delta = choice.delta?.content, !delta.isEmpty {
                            continuation.yield(.contentDelta(delta))
                        }
                        if let calls = choice.delta?.tool_calls, !calls.isEmpty {
                            continuation.yield(.toolCallDelta(calls))
                        }
                        if let reason = choice.finish_reason, !reason.isEmpty {
                            continuation.yield(.finishReason(reason))
                        }
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    continuation.yield(.error("通信エラー: \(error.localizedDescription)"))
                    continuation.finish()
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func executeToolCalls(
        sessionID: UUID,
        turnID: UUID,
        assistantID: UUID,
        calls: [ToolInvocation],
        advertisedToolNames: Set<String>,
        sessionMode: SessionMode
    ) async {
        let client = MCPClient.shared
        let mcpReady = client.isInitialized

        // Snapshot the chat session's selected exploration targets so
        // semantic_search is scoped to what the user picked in this chat
        // (otherwise the in-memory index returns chunks across all indexed
        // repos including ones the user didn't select).
        let scopedTargetIDs: Set<UUID> = sessions
            .first(where: { $0.id == sessionID })
            .map { Set($0.targetIDs) } ?? []

        // Per-turn dedup: 同じ name + args の呼び出しが既に走っていたら短絡して
        // モデルにエラーを返す。実測で list_directory 空結果や search_files
        // "No matches found." を 4-7 回繰り返してコンテキスト溶かす挙動が確認
        // されたので、2 回目以降は実行せず「やめろ」と教える。
        // - 過去ラウンドの履歴 (`historyForTurn`) と
        // - 同一バッチ内で先に検出済みの signature (`seenThisBatch`)
        // 両方に当たって投入前に落とす。前者だけだと「並列で同じ read_file を 3 個」
        // のような同ラウンド重複は防げない (実測で発生済み)。
        var historyForTurn = toolCallHistory[turnID] ?? [:]
        var sigByCallID: [String: String] = [:]
        var nameByCallID: [String: String] = [:]
        var seenThisBatch: Set<String> = []
        var dupOutcomes: [(call: ToolInvocation, outcome: ToolOutcome)] = []
        var toExecute: [ToolInvocation] = []
        for call in calls {
            let signature = canonicalToolSignature(name: call.name, argumentsJSON: call.arguments)
            sigByCallID[call.id] = signature
            nameByCallID[call.id] = call.name

            // モード境界の本丸: この turn で `tools[]` に出してない名前は
            // dispatch する前に reject する。tools[] から消すだけでは
            // text-fallback 経由 (`extractToolCallsFromText`) でモデルが本文に
            // 幻覚した呼び出しがそのまま BuiltinToolProvider / MCPClient まで
            // 届いてしまうため、ここで allowlist チェックを入れて第一防衛線
            // にする (ツール側の sessionID ベース再チェックは第二防衛線)。
            if !advertisedToolNames.contains(call.name) {
                let modeLabel = sessionMode.rawValue.uppercased()
                let msg = "Error: tool '\(call.name)' is not available in this session "
                    + "(mode = \(modeLabel)). Available tools were provided in this turn's "
                    + "function-calling list — use only those names. Do NOT invent or guess "
                    + "tool names that are not in that list."
                let outcome = ToolOutcome(callID: call.id, text: msg, isError: true)
                dupOutcomes.append((call: call, outcome: outcome))
                AgentMetricsLogger.shared.logToolCall(
                    turnID: turnID,
                    toolName: call.name,
                    inputBytes: call.arguments.utf8.count,
                    outputBytes: msg.count,
                    durationMs: 0,
                    truncated: false,
                    isError: true,
                    suppressedReason: "tool_not_advertised"
                )
                continue
            }

            let priorFromHistory = historyForTurn[signature]
            let inSameBatch = seenThisBatch.contains(signature)
            if priorFromHistory != nil || inSameBatch {
                let scope = inSameBatch
                    ? "earlier in this same parallel batch"
                    : "earlier in this turn"
                let priorChars = priorFromHistory?.count ?? 0
                let priorChunk = priorChars > 0 ? " (prior result was \(priorChars) chars)" : ""
                let msg = "Error: this exact \(call.name) call was already issued \(scope)"
                    + "\(priorChunk). Do NOT repeat — refer to the prior tool result above. "
                    + "If you need different information, change the arguments or pick a different tool."
                let outcome = ToolOutcome(callID: call.id, text: msg, isError: true)
                dupOutcomes.append((call: call, outcome: outcome))
            } else {
                seenThisBatch.insert(signature)
                toExecute.append(call)
            }
        }

        // Mixed batch (mutating + non-mutating) は完了順依存になる:
        // 例えば `[Edit(X), read_file(X)]` を並列投入したとき、Edit が先に終わって
        // history を clear しても、後から完了する read_file は pre-Edit 状態を読んで
        // いた可能性がある。その stale な outcome を history に書き込むと、次ラウンド
        // の同じ read_file を「重複」として誤抑止し古い値を返してしまう。
        // 安全側に倒して、「mutating を含むバッチ」では non-mutating の outcome を
        // 履歴に残さない (= 次ラウンドで再実行を許可する) 方針にする。
        let batchHasMutation = toExecute.contains {
            Self.mutatingToolNames.contains($0.name)
        }

        // Append placeholders sequentially so the visual order matches the call order.
        var placeholders: [String: UUID] = [:]
        for call in calls {
            placeholders[call.id] = appendToolPlaceholder(sessionID: sessionID, callID: call.id)
        }

        // Resolve duplicate outcomes immediately (no actual tool work). Logged
        // with `suppressed_reason: "duplicate_tool_call"` so jq can isolate
        // dedup events from genuine tool errors.
        for entry in dupOutcomes {
            if let mid = placeholders[entry.outcome.callID] {
                updateToolMessage(sessionID: sessionID, messageID: mid, content: entry.outcome.text)
                attachToolResult(
                    sessionID: sessionID,
                    assistantID: assistantID,
                    callID: entry.outcome.callID,
                    result: entry.outcome.text,
                    isError: true
                )
            }
            AgentMetricsLogger.shared.logToolCall(
                turnID: turnID,
                toolName: entry.call.name,
                inputBytes: 0,
                outputBytes: entry.outcome.text.count,
                durationMs: 0,
                truncated: false,
                isError: true,
                suppressedReason: "duplicate_tool_call"
            )
        }

        // Split into a parallel lane (concurrency-safe) and a serial lane
        // (must run one-at-a-time). Two reasons:
        //   1. Approval-required tools (`git_commit`, `git_push`, `web_fetch`,
        //      ...) await a single shared `WriteApprovalService.pending` slot.
        //      Running them in parallel would let the second request overwrite
        //      the first's `pending` while the first's continuation is still
        //      suspended.
        //   2. Mutating ops have order-dependent side effects (e.g.
        //      create_branch → push → pr_create) that the LLM emits in
        //      source order; preserving that order is the whole point of
        //      issuing them as separate tool calls.
        // `serializedToolNames` is used here because it covers both kinds.
        // `mutatingToolNames` (a strict subset) is reserved for dedup history
        // invalidation — `web_fetch` should NOT invalidate dedup since it
        // doesn't change local state.
        let parallelCalls = toExecute.filter { !Self.serializedToolNames.contains($0.name) }
        let serialCalls = toExecute.filter { Self.serializedToolNames.contains($0.name) }

        let runOne: @Sendable (ToolInvocation) async -> ToolOutcome = { call in
            let argsData = call.arguments.data(using: .utf8) ?? Data()
            var args = (try? JSONSerialization.jsonObject(with: argsData) as? [String: Any]) ?? [:]

            // Scope semantic_search and write tools to the chat session's
            // selected targets so the LLM can only operate on what the
            // user explicitly opted into for this conversation.
            let scopedNames: Set = [
                "semantic_search",
                "Write",
                "Edit",
                "git_commit",
                "git_create_branch",
                "git_push",
                "gh_pr_create",
                "run_command",
            ]
            if scopedNames.contains(call.name), !scopedTargetIDs.isEmpty {
                args["_target_ids"] = scopedTargetIDs.map(\.uuidString)
            }
            // Builtin ツールには `_session_id` / `_session_mode` を常に注入する。
            // approval 系だけに `_session_id` を渡すと `Write` / `Edit` が
            // モード再チェックする時に session 文脈を取れないので、全 builtin
            // に揃える。MCP ツール側は仕様で `_session_*` を理解する保証が
            // 無いので付けない。
            if BuiltinToolProvider.handles(call.name) {
                args["_session_id"] = sessionID.uuidString
                args["_session_mode"] = sessionMode.rawValue
            } else if Self.approvalToolNames.contains(call.name) {
                // 万一 builtin handles 外で approval が必要な経路が将来できた
                // 場合の安全弁として、従来どおり approval ツール群には
                // `_session_id` を残す。
                args["_session_id"] = sessionID.uuidString
            }

            // Builtin tools self-log via AgentMetricsLogger (consumes
            // `_turn_id`); MCP tools are logged here after the call.
            if BuiltinToolProvider.handles(call.name) {
                args["_turn_id"] = turnID.uuidString
                let result = await BuiltinToolProvider.callTool(name: call.name, arguments: args)
                let isError = result.hasPrefix("Error:")
                return ToolOutcome(callID: call.id, text: result, isError: isError)
            }

            let mcpInputBytes = call.arguments.utf8.count
            let mcpStart = Date()
            guard mcpReady else {
                let err = "ツール '\(call.name)' を提供する MCP サーバーが起動していません"
                await AgentMetricsLogger.shared.logToolCall(
                    turnID: turnID,
                    toolName: call.name,
                    inputBytes: mcpInputBytes,
                    outputBytes: err.count,
                    durationMs: Int(Date().timeIntervalSince(mcpStart) * 1000),
                    truncated: false,
                    isError: true
                )
                return ToolOutcome(callID: call.id, text: err, isError: true)
            }
            do {
                let result = try await client.callTool(name: call.name, arguments: args)
                await AgentMetricsLogger.shared.logToolCall(
                    turnID: turnID,
                    toolName: call.name,
                    inputBytes: mcpInputBytes,
                    outputBytes: result.count,
                    durationMs: Int(Date().timeIntervalSince(mcpStart) * 1000),
                    truncated: false,
                    isError: false
                )
                return ToolOutcome(callID: call.id, text: result, isError: false)
            } catch {
                let msg = error.localizedDescription
                await AgentMetricsLogger.shared.logToolCall(
                    turnID: turnID,
                    toolName: call.name,
                    inputBytes: mcpInputBytes,
                    outputBytes: msg.count,
                    durationMs: Int(Date().timeIntervalSince(mcpStart) * 1000),
                    truncated: false,
                    isError: true
                )
                return ToolOutcome(callID: call.id, text: msg, isError: true)
            }
        }

        let applyOutcome: (ToolOutcome) -> Void = { outcome in
            let toolName = nameByCallID[outcome.callID]
            let isMutating = toolName.map(Self.mutatingToolNames.contains) ?? false
            let didMutateState = Self.didMutateState(
                toolName: toolName,
                isError: outcome.isError,
                outputText: outcome.text
            )

            // 状態変化を伴うツールが成功した場合、または `git_commit` のように
            // 失敗時にも副作用がありうるツールが error を返した場合は、同 args の
            // `read_file` や `git status` の結果が変わりうるので、それ以前の
            // dedup 履歴は信用できない。outcome 自身の signature はこの直後に
            // 再記録されるので連続実行は引き続きブロックされる。
            if didMutateState {
                historyForTurn.removeAll(keepingCapacity: true)
                let reason = Self.clearReason(
                    toolName: toolName,
                    isError: outcome.isError,
                    outputText: outcome.text
                )
                AgentMetricsLogger.shared.logToolHistoryCleared(
                    turnID: turnID,
                    byToolName: toolName ?? "?",
                    wasError: outcome.isError,
                    reason: reason
                )
            }

            // Mixed batch のときは non-mutating outcome を永続化しない:
            // 並列レーンは mutating より先に走るので結果は pre-mutation な値で
            // あり、次ラウンドの dedup short-circuit に使うと post-mutation な
            // 真値を返せない。mutating 自身の結果は post-mutation で信頼できる。
            if let sig = sigByCallID[outcome.callID] {
                if !batchHasMutation || isMutating {
                    historyForTurn[sig] = outcome.text
                }
            }
            guard let mid = placeholders[outcome.callID] else { return }
            self.updateToolMessage(sessionID: sessionID, messageID: mid, content: outcome.text)
            self.attachToolResult(
                sessionID: sessionID,
                assistantID: assistantID,
                callID: outcome.callID,
                result: outcome.text,
                isError: outcome.isError
            )
        }

        // Parallel lane: builtins run synchronously off the MainActor (closure
        // body is non-isolated); MCP calls await URLSession, releasing the
        // MainActor for parallel HTTP roundtrips.
        if !parallelCalls.isEmpty {
            await withTaskGroup(of: ToolOutcome.self) { group in
                for call in parallelCalls {
                    group.addTask { await runOne(call) }
                }
                for await outcome in group {
                    applyOutcome(outcome)
                }
            }
        }

        // Serial lane: each call awaits the previous to complete so approval
        // prompts queue up in source order and side effects layer predictably.
        // The LLM emitted them in this order on purpose. Includes both
        // mutating tools and approval-required-but-non-mutating tools
        // (e.g. `web_fetch`).
        for call in serialCalls {
            let outcome = await runOne(call)
            applyOutcome(outcome)
        }

        toolCallHistory[turnID] = historyForTurn
    }

    /// ツール固有の属性 OptionSet。各 trait は **直交した** 軸を表す。
    /// 旧実装は `mutatingToolNames` / `serializedToolNames` / `approvalToolNames`
    /// の 3 つの近似集合で表現していたが、新ツール追加時に「3 集合のうちどこに
    /// 何を入れるか」を毎回頭で取り直す必要があり、包含関係も明文化されて
    /// いなかった。OptionSet 化で「`.mutating` で dedup 無効化、`.serial` で
    /// 並列実行禁止、`.requiresApproval` で approval スロット注入」と単一
    /// ソースで宣言できる。新ツールは `toolTraits` に 1 行追加するだけ。
    struct ToolTrait: OptionSet {
        let rawValue: Int
        /// ファイルシステム / git 状態を変化させうる。dedup 履歴 invalidation
        /// 対象 (`didMutateState` 経路で読まれる)。
        static let mutating = ToolTrait(rawValue: 1 << 0)
        /// 並列実行禁止。順序依存副作用 + approval スロット競合のいずれかで
        /// serial lane 行きにする必要がある。
        static let serial = ToolTrait(rawValue: 1 << 1)
        /// 起動前にインライン承認 UI を出す (`WriteApprovalService` 経由)。
        /// `_session_id` の自動注入対象。
        static let requiresApproval = ToolTrait(rawValue: 1 << 2)
    }

    /// trait を持つビルトインツール名の列挙。**新ツール追加時はここに 1 case**
    /// + 下の `traits` switch に 1 行を追加する。enum にすることで、文字列
    /// literal の typo (例: `"Wirte"`) がコンパイルエラーで弾かれる。
    /// `rawValue` は LLM から飛んでくる tool name と一致する必要がある。
    enum BuiltinToolName: String, CaseIterable {
        case write = "Write"
        case edit = "Edit"
        case gitCommit = "git_commit"
        case gitCreateBranch = "git_create_branch"
        case gitPush = "git_push"
        case ghPRCreate = "gh_pr_create"
        case runCommand = "run_command"
        case webFetch = "web_fetch"

        var traits: ToolTrait {
            // `mutating` は同時に `serial` でもある (mutation は順序依存 +
            // approval スロット競合で並列化不可) が、明示的に両方書いて
            // 読みやすさを優先する。`web_fetch` は `serial + requiresApproval`
            // で `mutating` ではない (外部読み取りなのでローカル状態は変えない)
            // ことが OptionSet で自然に表現できる。
            switch self {
            case .write, .edit:
                return [.mutating, .serial]
            case .gitCommit, .gitCreateBranch, .gitPush, .ghPRCreate:
                return [.mutating, .serial, .requiresApproval]
            case .runCommand:
                // 内容次第で何でも変えうる (rm, mv, build artifact 生成,
                // CI トリガー等)。dedup 履歴の invalidation を保守側に倒す。
                return [.mutating, .serial, .requiresApproval]
            case .webFetch:
                // 外部 URL を読むだけで mutating ではない。ただし
                // approval 必須なので `WriteApprovalService.pending` の
                // 単一スロット競合を避けるため serial。
                return [.serial, .requiresApproval]
            }
        }
    }

    /// ツール名 → trait。`BuiltinToolName` の `CaseIterable` から自動生成する
    /// ことで、enum に case を足し忘れたら集合に入らない、入れたら自動的に
    /// 全 derived set に反映される、という 1 ソース性を保つ。
    private nonisolated static let toolTraits: [String: ToolTrait] = {
        var map: [String: ToolTrait] = [:]
        for tool in BuiltinToolName.allCases {
            map[tool.rawValue] = tool.traits
        }
        return map
    }()

    /// `dedup history invalidation` 対象のツール名集合 (= `.mutating` を持つ)。
    /// `didMutateState` から参照する。
    private nonisolated static let mutatingToolNames: Set<String> = Set(
        toolTraits.compactMap { $0.value.contains(.mutating) ? $0.key : nil }
    )

    /// 並列実行を禁止するツール名集合 (= `.serial` を持つ)。
    /// `executeToolCalls` の parallel / serial split で参照する。
    private nonisolated static let serializedToolNames: Set<String> = Set(
        toolTraits.compactMap { $0.value.contains(.serial) ? $0.key : nil }
    )

    /// 承認 UI を出すツール名集合 (= `.requiresApproval` を持つ)。
    /// `_session_id` の自動注入経路で参照する。`nonisolated` because
    /// `executeToolCalls` reads it from an `@Sendable` task closure that runs
    /// off the MainActor.
    private nonisolated static let approvalToolNames: Set<String> = Set(
        toolTraits.compactMap { $0.value.contains(.requiresApproval) ? $0.key : nil }
    )

    /// あるツール呼び出しが「実際にディスク / git 状態を変化させたか」判定する。
    /// 単純に `isMutating && !isError` だと `git_commit` の落とし穴に嵌る:
    /// - `paths` 指定時は最初に `git add` で index を変えてから `commit` を試すので、
    ///   `user rejected` / `commit failed` でも `Error:` を返しつつ index は変化済み。
    /// - `paths` 空でも、`git commit` 起動中に pre-commit hook が整形・再 stage して
    ///   から非 0 で落ちると、index/worktree は変化済みのまま `Error:` が返る。
    /// 厳密な判定は `runGitCommit` 側からの構造化結果が必要だが、ここでは保守側に
    /// 倒して `git_commit` の error は一律 mutation 扱いにする。誤判定 (= 余計な
    /// clear) は次ラウンドで dedup 機会を 1 回逃すだけでロジック上の正しさは
    /// 失われない (false positive はコスト小、false negative は stale 抑止のリスク大)。
    /// `Write` / `Edit` は `atomically:true` で書き込むため `isError == true` なら
    /// 実際の書き込みは起きていない (ファイルシステムに副作用なし) ので
    /// `!isError` のままでよい。
    ///
    /// **`run_command` の `[USER_DENIED]` 特例**: `BuiltinWriteTools.runCommand`
    /// は承認パネルで拒否されるとシェルを **一切起動せず** に返るので、拒否
    /// 経路だけは確定で副作用ゼロ。`Error: [USER_DENIED]` プレフィックスを
    /// 見て false を返すことで、不要な dedup 履歴クリアを避ける。
    /// `git_commit` 側は denial 前に `git add` が走りうるのでこの特例は適用
    /// しない (index は既に変化している可能性がある)。
    private static func didMutateState(toolName: String?, isError: Bool, outputText: String) -> Bool {
        guard let toolName, mutatingToolNames.contains(toolName) else { return false }
        if !isError { return true }
        // run_command の denial だけは確定で no-op なので false。
        if toolName == "run_command", WriteApprovalService.isUserDeniedToolResult(outputText) {
            return false
        }
        // git_commit は git add / pre-commit hook いずれの経路でも error 時に
        // 状態が変化しうるので、保守的に true を返す。
        // run_command は中身がブラックボックス (`rm`, ビルド成果物生成, 部分的に
        // 変更してから非 0 終了等) なので、error でも保守的に mutation 扱い。
        return toolName == "git_commit" || toolName == "run_command"
    }

    /// `tool_history_cleared` イベントに付ける `reason` を分類する。
    /// 成功時は `nil` (=「正常な mutation 後 clear」とログから読める)。
    /// `git_commit` の error は実害の有無で 3 段階に分ける:
    /// - `precondition_failed`: `git add` も `git commit` も走っておらず、
    ///   実際は state 変化なし。clear は false positive で、後段の集計で
    ///   「保守的すぎた」回数を測るのに使える。
    /// - `user_rejected`: ユーザが承認ダイアログで拒否した。`paths` 付きなら
    ///   `git add` は走っているので index は変化済みの可能性がある。
    /// - `commit_failed_after_possible_mutation`: `git commit` 自体が非 0
    ///   で落ちた。pre-commit hook が整形・再 stage してから失敗していると
    ///   index/worktree は変化済み。
    /// `git_commit` 以外の mutating tool error は (現状の Write/Edit では
    /// `didMutateState` で false になるため) この関数まで到達しないが、
    /// 将来の拡張を考慮して fallback の `tool_error_conservative` を返す。
    private static func clearReason(
        toolName: String?,
        isError: Bool,
        outputText: String
    ) -> String? {
        if !isError { return nil }
        guard toolName == "git_commit" else { return "tool_error_conservative" }

        // BuiltinWriteTools.runGitCommit の error メッセージ前置と対応:
        // (順序は runGitCommit の return 順)
        if outputText.hasPrefix("Error: missing required argument") { return "precondition_failed" }
        if outputText.contains("no exploration targets selected") { return "precondition_failed" }
        if outputText.contains("is outside the session's selected targets") { return "precondition_failed" }
        if outputText.contains("no staged changes to commit") { return "precondition_failed" }
        if outputText.hasPrefix("Error: git add failed") { return "commit_failed_after_possible_mutation" }
        // 承認 UI 拒否経路の判定。`WriteApprovalService.formatDeniedToolResult`
        // が返す `Error: [USER_DENIED] tool=...` プレフィックスを見る。旧フォーマット
        // (`Error: user rejected the commit`) は完全に置き換わっているが、
        // ログ互換のため文言マッチも残しておく。
        if WriteApprovalService.isUserDeniedToolResult(outputText) { return "user_rejected" }
        if outputText.contains("user rejected the commit") { return "user_rejected" }
        if outputText.hasPrefix("Error: git commit failed") { return "commit_failed_after_possible_mutation" }
        return "git_commit_error_unclassified"
    }

    /// 同じ意味のツール呼び出しが「JSON 整形違いで別物に見える」状況を防ぐため、
    /// arguments を一度デコードして key を sort し直してから signature にする。
    /// 内部メタデータ (`_turn_id` / `_target_ids`) は ChatService が後で注入する
    /// もので LLM が制御してないので除外する。
    private func canonicalToolSignature(name: String, argumentsJSON: String) -> String {
        let argsData = argumentsJSON.data(using: .utf8) ?? Data()
        if var parsed = try? JSONSerialization.jsonObject(with: argsData) as? [String: Any] {
            parsed.removeValue(forKey: "_turn_id")
            parsed.removeValue(forKey: "_target_ids")
            if let canon = try? JSONSerialization.data(withJSONObject: parsed, options: [.sortedKeys]),
               let str = String(data: canon, encoding: .utf8)
            {
                return "\(name)::\(str)"
            }
        }
        return "\(name)::\(argumentsJSON)"
    }

    private struct ToolOutcome {
        let callID: String
        let text: String
        let isError: Bool
    }

    // MARK: - Payload conversion

    /// 計測: payload に乗る各 message から「どの成分が変わったか」を
    /// 後で diff で追えるようにする per-message metadata。隣接 stream_round で
    /// この配列を JSON diff にかければ、KV cache の prefix divergence が起きた
    /// メッセージ index と成分を即座に特定できる。
    /// - 各 entry: index/role/serialized_bytes/content_bytes/tool_calls_count/
    ///   tool_call_args_bytes/content_hash/tool_calls_hash/full_hash
    /// - hash は SHA-256 を hex 16 桁に切り詰め (衝突確率は実用上ゼロで人間可読)
    static func payloadMessageDigests(_ messages: [[String: Any]]) -> [[String: Any]] {
        messages.enumerated().map { index, msg in
            let role = (msg["role"] as? String) ?? "?"
            let content = (msg["content"] as? String) ?? ""
            let toolCallsArr = msg["tool_calls"] as? [[String: Any]]
            let toolCallsCount = toolCallsArr?.count ?? 0
            let toolCallArgsBytes: Int = {
                guard let toolCallsArr else { return 0 }
                return toolCallsArr.reduce(0) { acc, call in
                    let fn = call["function"] as? [String: Any]
                    let args = (fn?["arguments"] as? String) ?? ""
                    return acc + args.utf8.count
                }
            }()
            let serializedBytes: Int = {
                guard let data = try? JSONSerialization.data(
                    withJSONObject: msg,
                    options: [.sortedKeys]
                ) else { return 0 }
                return data.count
            }()
            let contentHash = shortHash(of: content)
            let toolCallsHash: String? = {
                guard let toolCallsArr,
                      let data = try? JSONSerialization.data(
                          withJSONObject: toolCallsArr,
                          options: [.sortedKeys]
                      )
                else { return nil }
                return shortHash(of: data)
            }()
            let fullHash: String = {
                guard let data = try? JSONSerialization.data(
                    withJSONObject: msg,
                    options: [.sortedKeys]
                ) else { return "" }
                return shortHash(of: data)
            }()
            var entry: [String: Any] = [
                "i": index,
                "role": role,
                "ser_bytes": serializedBytes,
                "content_bytes": content.utf8.count,
                "tool_calls_count": toolCallsCount,
                "tool_call_args_bytes": toolCallArgsBytes,
                "content_hash": contentHash,
                "full_hash": fullHash,
            ]
            if let toolCallsHash {
                entry["tool_calls_hash"] = toolCallsHash
            }
            return entry
        }
    }

    private static func shortHash(of string: String) -> String {
        shortHash(of: Data(string.utf8))
    }

    private static func shortHash(of data: Data) -> String {
        let digest = SHA256.hash(data: data)
        // 8 byte = 16 hex chars。衝突確率 2^-64 で実用十分、ログに優しい長さ。
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    private func buildPayloadMessages(messages: ArraySlice<ChatMessage>) -> [[String: Any]] {
        var result: [[String: Any]] = []
        for msg in messages {
            // 空 assistant (content trimmed が空 + tool_calls 無し) は payload に
            // 載せない。empty_response auto-retry の retry exhausted 経路で残る
            // 「空の assistant 1 件」が中盤に入ると、Qwen3 等のチャットテンプレート
            // が `<|im_start|>assistant<|im_end|>` 相当の特殊 token 列を出して、
            // ターン跨ぎの KV cache prefix が壊れる現象を観測している (実測:
            // turn 4 round 1 で 16K トークン分の cache miss / 116s スパイク)。
            // 意味論的にも no-op なので payload から落として問題なし。
            if msg.role == .assistant {
                let trimmedEmpty = msg.content
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .isEmpty
                let noToolCalls = msg.toolCalls?.isEmpty ?? true
                if trimmedEmpty, noToolCalls {
                    continue
                }
            }
            switch msg.role {
            case .system, .user:
                // `transportRoleOverride` が指定されてれば payload 上の role を
                // 限定マーカーに従って書き換える。`ChatMessage.init` 側で role と
                // override の組み合わせを assert 済みなので、ここでは case 別に
                // 確定値を引き出すだけで済む。
                let effectiveRole: String = {
                    guard let override = msg.transportRoleOverride else {
                        return msg.role.rawValue
                    }
                    switch override {
                    case .systemAsUser:
                        return ChatRole.user.rawValue
                    }
                }()
                // preassembly を user msg に prepend した版 (`payloadContentOverride`)
                // があればそれを優先。元の `content` は UI 表示用に残す。
                let payloadContent = msg.payloadContentOverride ?? msg.content
                result.append([
                    "role": effectiveRole,
                    "content": payloadContent,
                ])
            case .assistant:
                var entry: [String: Any] = [
                    "role": "assistant",
                    "content": msg.content,
                ]
                if let calls = msg.toolCalls, !calls.isEmpty {
                    entry["tool_calls"] = calls.map { call -> [String: Any] in
                        [
                            "id": call.id,
                            "type": "function",
                            "function": [
                                "name": call.name,
                                "arguments": call.arguments,
                            ],
                        ]
                    }
                }
                result.append(entry)
            case .tool:
                var entry: [String: Any] = [
                    "role": "tool",
                    "content": msg.content,
                ]
                if let id = msg.toolCallID { entry["tool_call_id"] = id }
                result.append(entry)
            }
        }
        return result
    }

    // MARK: - Stream Chunk

    fileprivate struct StreamChunk: Decodable {
        let choices: [Choice]
        let usage: Usage?

        struct Usage: Decodable {
            let prompt_tokens: Int
            let completion_tokens: Int
            let total_tokens: Int
        }

        struct Choice: Decodable {
            let delta: Delta?
            let finish_reason: String?
        }

        struct Delta: Decodable {
            let content: String?
            let tool_calls: [ToolCallDelta]?
        }

        struct ToolCallDelta: Decodable {
            let index: Int
            let id: String?
            let function: FunctionDelta?
        }

        struct FunctionDelta: Decodable {
            let name: String?
            let arguments: String?
        }
    }
}
