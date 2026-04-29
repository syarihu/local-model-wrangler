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

struct ChatSession: Identifiable {
    let id: UUID
    var title: String
    var createdAt: Date
    var messages: [ChatMessage]
    var targetIDs: [UUID]
    var pendingContinuation: Bool = false
    var currentTurnStartedAt: Date?
    var lastTurnElapsed: TimeInterval?
}
