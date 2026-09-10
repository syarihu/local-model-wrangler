import Foundation

/// Pure value-type representation of a chat session.
public struct ChatSession: Identifiable, Sendable, Equatable, Codable {
    public var id: UUID
    public var title: String
    public var titleGenerationState: TitleGenerationState
    public var lastGeneratedTitle: String?
    public var createdAt: Date
    public var messages: [ChatMessage]
    public var targetIDs: [UUID]
    public var mode: SessionMode

    public init(
        id: UUID = UUID(),
        title: String,
        titleGenerationState: TitleGenerationState = .idle,
        lastGeneratedTitle: String? = nil,
        createdAt: Date = Date(),
        messages: [ChatMessage] = [],
        targetIDs: [UUID] = [],
        mode: SessionMode = .explore
    ) {
        self.id = id
        self.title = title
        self.titleGenerationState = titleGenerationState
        self.lastGeneratedTitle = lastGeneratedTitle
        self.createdAt = createdAt
        self.messages = messages
        self.targetIDs = targetIDs
        self.mode = mode
    }

    /// Returns "whether this session accepts settings / target selection / mode changes".
    /// Becomes true the moment the first user message arrives.
    public var isLockedForSettingsChange: Bool {
        messages.contains { $0.role == .user }
    }
}
