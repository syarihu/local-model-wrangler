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

struct ChatMessage: Identifiable {
    let id: UUID
    var role: ChatRole
    var content: String
    var createdAt: Date
    var completedAt: Date?
    var toolCalls: [ToolInvocation]?
    var toolCallID: String?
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
