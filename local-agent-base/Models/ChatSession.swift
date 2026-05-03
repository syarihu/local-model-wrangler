import Foundation

enum ChatRole: String {
    case system
    case user
    case assistant
    case tool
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

    init(
        id: UUID,
        role: ChatRole,
        content: String,
        createdAt: Date,
        completedAt: Date? = nil,
        toolCalls: [ToolInvocation]? = nil,
        toolCallID: String? = nil,
        displayContent: String? = nil,
        preassemblyContexts: [PreassemblyContextRef]? = nil
    ) {
        self.id = id
        self.role = role
        self.content = content
        self.createdAt = createdAt
        self.completedAt = completedAt
        self.toolCalls = toolCalls
        self.toolCallID = toolCallID
        self.displayContent = displayContent
        self.preassemblyContexts = preassemblyContexts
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
    let createdAt: Date
    @Published var messages: [ChatMessage]
    @Published var targetIDs: [UUID]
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
        turnState: ChatTurnState = ChatTurnState()
    ) {
        self.id = id
        self.title = title
        self.createdAt = createdAt
        self.messages = messages
        self.targetIDs = targetIDs
        self.turnState = turnState
    }
}
