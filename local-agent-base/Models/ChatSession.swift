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

struct ChatMessage: Identifiable {
    let id: UUID
    var role: ChatRole
    var content: String
    var createdAt: Date
    var completedAt: Date?
    var toolCalls: [ToolInvocation]?
    var toolCallID: String?
    /// UI に表示する短縮ラベル (slash command で展開された巨大な本文を user message
    /// に直接表示すると会話ビューが固まるので、ラベルだけ見せる用途)。nil の時は
    /// `content` がそのまま表示される。末尾に置くことで既存の memberwise 呼び出しを
    /// 壊さない。
    var displayContent: String?
    /// この assistant message を作る際に preassembly で注入した CLAUDE.md/AGENTS.md
    /// チャンク参照。UI で「Context: ..」チップを出すために使う (ターンの最初の
    /// assistant placeholder にだけ付けて、ツールラウンド継続中は重複させない)。
    var preassemblyContexts: [PreassemblyContextRef]?
}

/// セッションは参照型 ObservableObject にしておくことで、ストリーミング中の
/// `messages` 更新が `ChatService.sessions` 配列の publish に伝播せず、対象
/// セッションだけを購読する `ConversationView` の body 評価で済むようにする。
/// `sessions[i].xxx = ...` 経由のミューテーションは値型と違い配列自身を変えない
/// ので、`@Published var sessions: [ChatSession]` は配列の追加・削除・並べ替えの
/// 時にだけ発火するようになる。
@MainActor
final class ChatSession: ObservableObject, Identifiable {
    let id: UUID
    @Published var title: String
    let createdAt: Date
    @Published var messages: [ChatMessage]
    @Published var targetIDs: [UUID]
    @Published var pendingContinuation: Bool
    @Published var currentTurnStartedAt: Date?
    @Published var lastTurnElapsed: TimeInterval?

    init(
        id: UUID,
        title: String,
        createdAt: Date,
        messages: [ChatMessage],
        targetIDs: [UUID],
        pendingContinuation: Bool = false,
        currentTurnStartedAt: Date? = nil,
        lastTurnElapsed: TimeInterval? = nil
    ) {
        self.id = id
        self.title = title
        self.createdAt = createdAt
        self.messages = messages
        self.targetIDs = targetIDs
        self.pendingContinuation = pendingContinuation
        self.currentTurnStartedAt = currentTurnStartedAt
        self.lastTurnElapsed = lastTurnElapsed
    }
}
