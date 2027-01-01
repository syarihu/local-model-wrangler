import Foundation

/// Pure value-type representation of a chat session.
///
/// Same status as `Model.ChatMessage`: this is where the migration away from the
/// `AppState` reference types is headed, defined ahead of the move so the value
/// semantics and `Codable` shape can be settled first. The running app still uses
/// `AppState.ChatSession`, and the `toModel()` / `init(model:)` bridge between them
/// is currently exercised only by tests.
public struct ChatSession: Identifiable, Sendable, Equatable, Codable {
    public var id: UUID
    public var title: String
    public var titleGenerationState: TitleGenerationState
    public var lastGeneratedTitle: String?
    public var createdAt: Date
    public var messages: [ChatMessage]
    public var targetIDs: [UUID]
    public var mode: SessionMode
    /// An unregistered folder this session works in. Kept apart from
    /// `targetIDs` because it is never in the registered target list.
    public var folderTarget: ExplorationTarget?

    public init(
        id: UUID = UUID(),
        title: String,
        titleGenerationState: TitleGenerationState = .idle,
        lastGeneratedTitle: String? = nil,
        createdAt: Date = Date(),
        messages: [ChatMessage] = [],
        targetIDs: [UUID] = [],
        mode: SessionMode = .explore,
        folderTarget: ExplorationTarget? = nil
    ) {
        self.id = id
        self.title = title
        self.titleGenerationState = titleGenerationState
        self.lastGeneratedTitle = lastGeneratedTitle
        self.createdAt = createdAt
        self.messages = messages
        self.targetIDs = targetIDs
        self.mode = mode
        self.folderTarget = folderTarget
    }

    /// Returns "whether this session accepts settings / target selection / mode changes".
    /// Becomes true the moment the first user message arrives.
    public var isLockedForSettingsChange: Bool {
        messages.contains { $0.role == .user }
    }
}
