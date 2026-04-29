import Foundation

enum ChatRole: String {
    case system
    case user
    case assistant
}

struct ChatMessage: Identifiable {
    let id: UUID
    var role: ChatRole
    var content: String
    var createdAt: Date
    var completedAt: Date?
}

struct ChatSession: Identifiable {
    let id: UUID
    var title: String
    var createdAt: Date
    var messages: [ChatMessage]
    var targetIDs: [UUID]
}
