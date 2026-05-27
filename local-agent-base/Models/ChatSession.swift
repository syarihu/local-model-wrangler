import Foundation

enum ChatRole: String {
    case system
    case user
    case assistant
    case tool
}

/// サイドバー用タイトル自動生成のライフサイクル状態。
/// codex review (H2) を受けて Bool から enum に拡張。詳細は `ChatSession`
/// 側の `titleGenerationState` プロパティのドキュメント参照。
enum TitleGenerationState: String {
    case idle
    case queued // 補助 LLM 起動待ち
    case inFlight // リクエスト発行済み・応答待ち
    case done // 生成成功
    case failed // 生成失敗 (リトライは手動)
}

/// セッションごとの権限モード。LLM に公開するツール集合と system prompt の
/// capability 説明をこの値で切り替える。session 開始 (= 最初の user message
/// 投入) より前にだけ変更可能で、以後は固定する: ツール一覧の変更は
/// llama.cpp チャットテンプレート上で system プロンプト先頭付近を書き換え、
/// llama.cpp の prompt cache prefix を位置 0 から壊して履歴全体を再評価
/// させてしまう (実測 200s 級スパイク)。session 単位でロックすることで
/// 「このセッションが始まった時点での実効ツール集合」が turn を跨いで
/// 不変に保てる。
enum SessionMode: String, Codable, CaseIterable, Comparable {
    /// 読み取り専用。file 探索・semantic_search・gh/git の read-only サブ
    /// コマンドのみ。ファイル編集も commit / push もコマンド実行も不可。
    case explore
    /// 読み取り + 書き込み。`Write` / `Edit` / `git_commit` / `git_create_branch`
    /// まで許可。`git_push` / `gh_pr_create` / 任意コマンド実行は不可。
    case edit
    /// 上記すべて + `git_push` / `gh_pr_create` / `run_command`。破壊的操作は
    /// インライン承認 (`WriteApprovalService`) を必ず通る。
    case command
    /// `.command` と同じ権限を持つが、**`run_command` の自動実行** がデフォルト。
    /// 例外で承認 UI を出すケース:
    /// - LLM が `run_command` で `requires_approval: true` を指定した呼び出し
    /// - コード側 deny-list (`sudo` / `rm -rf` 破壊的 / `curl|sh` 等の RCE /
    ///   `dd of=/dev/...` / `mkfs` / system path への `chmod -R` / fork bomb 等)
    ///   は LLM 判断を無視して常に承認 UI を出す
    /// - `git_commit` / `git_create_branch`: hook (`pre-commit` /
    ///   `commit-msg` / `post-checkout`) が任意コード実行を起こせるので
    ///   auto モードでも常に承認継続
    /// - `git_push` / `gh_pr_create`: remote 公開 + `pre-push` hook の両理由で
    ///   常に承認継続
    ///
    /// `Write` / `Edit` は他モードと同じく承認なし (= scope 内 file write は
    /// 元から承認不要)。
    case autoCommand = "auto_command"

    /// 権限の強さ順位。`.explore < .edit < .command < .autoCommand`。
    /// `minimumSessionMode(for:)` の結果との `<=` 比較で「許可される
    /// 最小モード以上か」を判定するために使う。`.autoCommand` を rank 3 に
    /// することで、`.command` で公開済みのツール (run_command 含む) は
    /// 自動的に `.autoCommand` でも公開される。
    private var rank: Int {
        switch self {
        case .explore: 0
        case .edit: 1
        case .command: 2
        case .autoCommand: 3
        }
    }

    static func < (lhs: SessionMode, rhs: SessionMode) -> Bool {
        lhs.rank < rhs.rank
    }

    var label: String {
        switch self {
        case .explore: "探索"
        case .edit: "編集"
        case .command: "コマンド実行"
        case .autoCommand: "自動実行"
        }
    }

    var iconSystemName: String {
        switch self {
        case .explore: "magnifyingglass"
        case .edit: "pencil"
        case .command: "terminal"
        case .autoCommand: "wand.and.stars"
        }
    }

    /// system prompt と人間向け表示で「このモードで何ができるか」を 1 行で表す。
    /// `capabilitySummary(for:)` の長文説明と矛盾しないよう、現在実装されている
    /// 実効ツール集合に合わせて書く。
    var shortDescription: String {
        switch self {
        case .explore: "Read-only: file/git exploration only. No edits, commits, or remote operations."
        case .edit: "Read + write: file edits and local git commits. No remote pushes or shell commands."
        case .command: "Full access: file edits, commits, remote pushes, and approved arbitrary shell commands."
        case .autoCommand: "Auto: same as command, but most operations skip approval. Dangerous patterns and remote pushes still require approval."
        }
    }
}

struct ToolInvocation: Identifiable, Hashable {
    var id: String // tool_call_id from the LLM
    var name: String
    var arguments: String // JSON string
    var resultText: String?
    var isError: Bool
}

struct PreassemblyContextRef: Identifiable, Hashable {
    let id: UUID = .init()
    var scopeLabel: String // "global" or "project"
    var sourceLabel: String
    var startLine: Int
    var endLine: Int
    var score: Float
}

/// auto-retry がどう着地したかを表す終端ラベル。`runConversation` の
/// `exitReason` と相関するが「retry 視点での結末」を独立させる。`RecoveryMetadata`
/// と JSONL `empty_response_auto_retry_resolved` の両方が共通参照する。
enum AutoRetryOutcome: String {
    /// 復帰した round で最終テキスト回答が出た。
    case finalAnswer = "final_answer"
    /// 復帰しきれずもう一度空応答が来た。
    case emptyAgain = "empty_again"
    /// turn 自体がキャンセルされた。
    case cancelled
    /// SSE / 通信エラーで終わった。
    case error
    /// retry 後も tool 連打で max_rounds を踏んだ。
    case maxRounds = "max_rounds"
}

/// 自動再開 (auto-retry) で復帰した assistant 行に表示するバッジ用の投影データ。
/// 真のソースは ChatService の per-turn auto-retry event log で、JSONL にも
/// 別 kind (`empty_response_auto_retry` / `empty_response_auto_retry_resolved`) で
/// 落ちている。
///
/// `eventID` は JSONL 上の event と同じ ID を持っていて、UI <-> JSONL <-> debug
/// 取り出しの三方を一意に紐づけられる。`outcome` は projection 時点では nil で、
/// turn 終了時に確定値で置き換わる (構造体は immutable なので新しい
/// `RecoveryMetadata` を生成して assistant に再代入する)。
struct RecoveryMetadata: Hashable {
    /// per-turn の auto-retry event を一意に識別する ID。JSONL `retry_event_id`
    /// と同じ値が入る。
    let eventID: UUID
    /// 空応答が起きた round (= retry を発火させた側)。
    let triggerRound: Int
    /// turn 終了時に確定する outcome。projection 時点では nil。
    let outcome: AutoRetryOutcome?
}

/// `ChatMessage` の保存 role と payload 送信 role を分離するための明示マーカー。
/// 現状は内部 nudge を `.system` で保存しつつ payload では `.user` で送る用途
/// のみ想定。将来別のパターンが必要になったら新しい case を足して限定列挙の
/// まま運用する (ChatRole? を全許容にしないことで、不正な組み合わせを型レベル
/// で塞ぐ)。
enum TransportRoleOverride: Equatable {
    /// 保存 `.system` → payload `.user`。`ChatMessage` 側で role==.system の時
    /// だけ受け付けるよう init で assert している。
    case systemAsUser
}

/// メッセージは参照型 ObservableObject にして row 単位の購読範囲にする。
/// ストリーミング token append (`message.content += text`) は session の
/// `@Published var messages: [ChatMessage]` を発火させない (配列内 class ref が
/// 不変) ので、`ConversationView` 全体は再評価されず、当該 row の `MessageRowView`
/// だけが再評価される構造になる。
@MainActor
final class ChatMessage: ObservableObject, Identifiable {
    let id: UUID
    let role: ChatRole
    @Published var content: String
    let createdAt: Date
    @Published var completedAt: Date?
    @Published var toolCalls: [ToolInvocation]?
    let toolCallID: String?
    /// UI に表示する短縮ラベル (slash command で展開された巨大な本文を user message
    /// に直接表示すると会話ビューが固まるので、ラベルだけ見せる用途)。nil の時は
    /// `content` がそのまま表示される。
    let displayContent: String?
    /// この assistant message を作る際に preassembly で注入した CLAUDE.md/AGENTS.md
    /// チャンク参照。UI で「Context: ..」チップを出すために使う (ターンの最初の
    /// assistant placeholder にだけ付けて、ツールラウンド継続中は重複させない)。
    @Published var preassemblyContexts: [PreassemblyContextRef]?
    /// payload 構築時に書き換えて送る role の限定マーカー (例: 内部 nudge を
    /// `.system` で保存しつつ payload では `.user` で送る用途)。`buildPayloadMessages`
    /// がこれを見て payload 上の role 文字列を変換する。
    /// `nil` の通常メッセージは保存 role がそのまま payload role になる。
    /// 不正組み合わせ (例: assistant role に systemAsUser を付ける) は init で
    /// assertion 失敗にして dev で気づける形にしている。
    let transportRoleOverride: TransportRoleOverride?
    /// auto-retry 等の内部イベント由来でこの assistant に付ける UI バッジ情報。
    /// ChatService が per-turn event log から projection として書き込む。
    @Published var recoveryMetadata: RecoveryMetadata?

    /// `buildPayloadMessages` で LLM へ送る `content` を `content` の代わりに
    /// この値で上書きするためのフィールド。preassembly (Code Auto-RAG / Global
    /// Context) を **対応する user message に prepend した形で永続化** するために
    /// 使う。`displayContent` は UI 用、`content` はユーザーが書いた原文、
    /// `payloadContentOverride` は LLM 送信用、と役割を分離する。
    /// nil の通常メッセージは従来どおり `content` がそのまま payload に乗る。
    /// 永続化する設計理由: 旧実装は preassembly を毎ターン system message として
    /// index 1 に挿入→削除していたが、ターン跨ぎでトークン位置 970 以降が全部
    /// シフトして KV cache が pos=970 (system プロンプト末尾) のチェックポイント
    /// より先を捨てる挙動に。新ターンで履歴 30K トークンを再評価するハメに
    /// なって TTFT が 3 分超のスパイクを観測したので、preassembly を発生 turn の
    /// user msg に紐付けて以後不変にすることでキャッシュ prefix を維持する。
    var payloadContentOverride: String?

    init(
        id: UUID,
        role: ChatRole,
        content: String,
        createdAt: Date,
        completedAt: Date? = nil,
        toolCalls: [ToolInvocation]? = nil,
        toolCallID: String? = nil,
        displayContent: String? = nil,
        preassemblyContexts: [PreassemblyContextRef]? = nil,
        transportRoleOverride: TransportRoleOverride? = nil,
        recoveryMetadata: RecoveryMetadata? = nil
    ) {
        // override の組み合わせガード。release ビルドでは assert は no-op だが、
        // dev で「保存 role と override が噛み合ってない」呼び出しを早期に検知する。
        if let override = transportRoleOverride {
            switch override {
            case .systemAsUser:
                assert(
                    role == .system,
                    "transportRoleOverride=.systemAsUser requires stored role=.system, got \(role)"
                )
            }
        }
        self.id = id
        self.role = role
        self.content = content
        self.createdAt = createdAt
        self.completedAt = completedAt
        self.toolCalls = toolCalls
        self.toolCallID = toolCallID
        self.displayContent = displayContent
        self.preassemblyContexts = preassemblyContexts
        self.transportRoleOverride = transportRoleOverride
        self.recoveryMetadata = recoveryMetadata
    }
}

/// 1 ターン (ユーザー発話 → assistant 最終応答 までの 1 サイクル) の進行状態を
/// 持つ独立した ObservableObject。`ChatSession` から分離することで:
///
/// - `messages` 配列変更 (append 等) による再評価が、ターン進行状態だけを購読
///   する小さなビュー (`liveTurnTimer` / `continuationBanner` / 考え中インジ) を
///   巻き込まなくなる。
/// - 逆に turn 開始/終了で頻繁に動く `currentTurnStartedAt` / `lastTurnElapsed` /
///   `awaitingFirstByteSince` の変更が `messagesArea` (履歴件数を 1 パス走査する)
///   を再評価させないようにできる。
///
/// 旧構造は全部 `ChatSession` に乗っていて、ターン状態の変更で会話ペイン全体が
/// 再評価され、履歴件数に比例した `messagesArea` の displayMessages 構築が走って
/// いた。それを観測スコープ分離で止める。
@MainActor
final class ChatTurnState: ObservableObject {
    @Published var pendingContinuation: Bool
    @Published var currentTurnStartedAt: Date?
    @Published var lastTurnElapsed: TimeInterval?
    /// SSE リクエストを投げてから最初のバイトが届くまでの待ち開始時刻。
    /// セッション切替で KV cache が捨てられた直後など、prompt 再評価で長時間
    /// 無音になるケースを UI で「再計算中」として可視化するために使う。
    /// 最初のイベント受信時に nil に戻す。
    @Published var awaitingFirstByteSince: Date?

    init(
        pendingContinuation: Bool = false,
        currentTurnStartedAt: Date? = nil,
        lastTurnElapsed: TimeInterval? = nil,
        awaitingFirstByteSince: Date? = nil
    ) {
        self.pendingContinuation = pendingContinuation
        self.currentTurnStartedAt = currentTurnStartedAt
        self.lastTurnElapsed = lastTurnElapsed
        self.awaitingFirstByteSince = awaitingFirstByteSince
    }
}

/// セッションは参照型 ObservableObject にしておくことで、ストリーミング中の
/// `messages` 更新が `ChatService.sessions` 配列の publish に伝播せず、対象
/// セッションだけを購読する `ConversationView` の body 評価で済むようにする。
/// `sessions[i].xxx = ...` 経由のミューテーションは値型と違い配列自身を変えない
/// ので、`@Published var sessions: [ChatSession]` は配列の追加・削除・並べ替えの
/// 時にだけ発火するようになる。
///
/// ターン進行状態 (`pendingContinuation` / `currentTurnStartedAt` /
/// `lastTurnElapsed` / `awaitingFirstByteSince`) は別 ObservableObject の
/// `ChatTurnState` に切り出し、UI 側で観測スコープを分けられるようにしている。
@MainActor
final class ChatSession: ObservableObject, Identifiable {
    let id: UUID
    @Published var title: String
    /// LLM タイトル自動生成の状態。codex review (H2) で Bool では未起動・DL 中・
    /// クラッシュ時の取りこぼしを永久化するという指摘があり、enum に拡張した。
    ///
    /// 状態遷移:
    /// - `.idle`: 初期。初回 user 発話後に補助 LLM が起動していれば `.inFlight` へ
    ///   遷移、起動していなければ `.queued` で保留する。
    /// - `.queued`: 補助 LLM 起動を待っているセッション。`AuxiliaryLLMService` が
    ///   `.running` に遷移すると `ChatService.backfillQueuedTitles()` が一括で
    ///   生成リクエストを発行して `.inFlight` へ進める。
    /// - `.inFlight`: リクエスト発行済み・応答待ち。
    /// - `.done`: 生成成功 (or ユーザーが手動 rename した結果と区別しない)。
    /// - `.failed`: 生成リクエスト失敗。再試行は手動扱い (variant 切替 / リセット)。
    ///
    /// `@Published` 化の理由 (codex review 2 nd pass): SessionRow が
    /// `.queued`/`.inFlight`/`.failed` で右端アフォーダンスを描き分けるようになったため、
    /// 状態遷移時に行が再描画される必要がある。
    @Published var titleGenerationState: TitleGenerationState = .idle
    /// 直近に LLM が成功させたタイトル。再生成が失敗した時、`prefix(40)` の
    /// 機械的フォールバックに巻き戻すのではなく、ここに保持してある前回成功
    /// タイトルへ戻すために使う (codex review 2 nd pass: 失敗時の破壊的
    /// ロールバックを抑制)。初回成功までは nil、手動 rename には追随しない
    /// (= LLM が選んだ最後のタイトルだけを覚える)。
    var lastGeneratedTitle: String?
    let createdAt: Date
    @Published var messages: [ChatMessage]
    @Published var targetIDs: [UUID]
    /// セッションの権限モード。`newSession()` で `AppSettings.defaultSessionMode`
    /// を snapshot した値が入る。最初の user message が投入された後は
    /// `ChatView` 側で UI を disabled にしてロック (中盤変更は `tools[]` /
    /// system prompt を書き換えて prompt cache prefix を位置 0 から壊すため)。
    @Published var mode: SessionMode
    /// ターン進行状態。`@Published` ではなく内部の publish に任せるので、
    /// `turnState.currentTurnStartedAt` 等の変更で `ChatSession` 全体は publish
    /// しない。`turnState` を別途 `@ObservedObject` で購読するビューだけが
    /// 再評価される。
    let turnState: ChatTurnState

    init(
        id: UUID,
        title: String,
        createdAt: Date,
        messages: [ChatMessage],
        targetIDs: [UUID],
        mode: SessionMode,
        turnState: ChatTurnState = ChatTurnState()
    ) {
        self.id = id
        self.title = title
        self.createdAt = createdAt
        self.messages = messages
        self.targetIDs = targetIDs
        self.mode = mode
        self.turnState = turnState
    }
}

extension ChatSession {
    /// 「このセッションは設定 / 対象選択 / モード変更を受け付けるか」を返す。
    /// 最初の user message が入った瞬間から false になる。理由は `SessionMode`
    /// 型の doc コメント参照 (= ツール集合変更で prompt cache prefix を破壊する)。
    /// ただし system / tool / assistant の中間メッセージは「ターン進行中の状態」
    /// なのでカウントせず、純粋に user 発話の有無で判定する。
    var isLockedForSettingsChange: Bool {
        messages.contains { $0.role == .user }
    }
}
