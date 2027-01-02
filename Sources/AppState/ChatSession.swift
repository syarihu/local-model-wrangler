import Foundation
import Model

/// Messages are reference-type ObservableObjects so the subscription scope is per row.
/// Streaming token append (`message.content += text`) does not fire the session's
/// `@Published var messages: [ChatMessage]` (the class ref in the array is unchanged), so
/// the whole `ConversationView` isn't re-evaluated; the structure re-evaluates only that
/// row's `MessageRowView`.
@MainActor
public final class ChatMessage: ObservableObject, Identifiable {
    public let id: UUID
    public let role: ChatRole
    @Published public var content: String
    public let createdAt: Date
    @Published public var completedAt: Date?
    @Published public var toolCalls: [ToolInvocation]?
    public let toolCallID: String?
    /// Shortened label to display in the UI (for showing only the label, since directly
    /// displaying the huge body expanded by a slash command in the user message would freeze
    /// the conversation view). When nil, `content` is displayed as is.
    public let displayContent: String?
    /// References to the CLAUDE.md/AGENTS.md chunks injected via preassembly when creating
    /// this assistant message. Used to show a "Context: .." chip in the UI.
    @Published public var preassemblyContexts: [PreassemblyContextRef]?
    /// Limited marker for the role to rewrite and send when building the payload.
    public let transportRoleOverride: TransportRoleOverride?
    /// UI badge info attached to this assistant, originating from internal events like auto-retry.
    @Published public var recoveryMetadata: RecoveryMetadata?
    /// Field for overriding the `content` sent to the LLM in `buildPayloadMessages` with this
    /// value instead of `content`. Used to persist preassembly prepended into user message.
    public var payloadContentOverride: String?

    public init(
        id: UUID = UUID(),
        role: ChatRole,
        content: String,
        createdAt: Date = Date(),
        completedAt: Date? = nil,
        toolCalls: [ToolInvocation]? = nil,
        toolCallID: String? = nil,
        displayContent: String? = nil,
        preassemblyContexts: [PreassemblyContextRef]? = nil,
        transportRoleOverride: TransportRoleOverride? = nil,
        recoveryMetadata: RecoveryMetadata? = nil,
        payloadContentOverride: String? = nil
    ) {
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
        self.payloadContentOverride = payloadContentOverride
    }

    public convenience init(model: Model.ChatMessage) {
        self.init(
            id: model.id,
            role: model.role,
            content: model.content,
            createdAt: model.createdAt,
            completedAt: model.completedAt,
            toolCalls: model.toolCalls,
            toolCallID: model.toolCallID,
            displayContent: model.displayContent,
            preassemblyContexts: model.preassemblyContexts,
            transportRoleOverride: model.transportRoleOverride,
            recoveryMetadata: model.recoveryMetadata,
            payloadContentOverride: model.payloadContentOverride
        )
    }

    public func toModel() -> Model.ChatMessage {
        Model.ChatMessage(
            id: id,
            role: role,
            content: content,
            createdAt: createdAt,
            completedAt: completedAt,
            toolCalls: toolCalls,
            toolCallID: toolCallID,
            displayContent: displayContent,
            preassemblyContexts: preassemblyContexts,
            transportRoleOverride: transportRoleOverride,
            recoveryMetadata: recoveryMetadata,
            payloadContentOverride: payloadContentOverride
        )
    }
}

/// An independent ObservableObject holding the progress state of one turn.
@MainActor
public final class ChatTurnState: ObservableObject {
    @Published public var pendingContinuation: Bool
    @Published public var currentTurnStartedAt: Date?
    @Published public var lastTurnElapsed: TimeInterval?
    /// The start time of waiting from issuing the SSE request until the first byte arrives.
    @Published public var awaitingFirstByteSince: Date?
    /// How the last turn ended; nil while one runs. Not published, as no view shows it.
    public var exitReason: TurnExitReason?

    public init(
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

/// Observable session for SwiftUI data binding.
@MainActor
public final class ChatSession: ObservableObject, Identifiable {
    public let id: UUID
    @Published public var title: String
    @Published public var titleGenerationState: TitleGenerationState = .idle
    public var lastGeneratedTitle: String?
    public let createdAt: Date
    @Published public var messages: [ChatMessage]
    @Published public var targetIDs: [UUID]
    @Published public var mode: SessionMode
    /// See `Model.ChatSession.folderTarget`.
    @Published public var folderTarget: ExplorationTarget?
    /// Not part of the model: a grant only means something to the live session.
    public var folderGrant: FolderGrant?
    /// Fixed on the first turn. Runtime only, like `folderGrant`.
    public var promptSnapshot: PromptSnapshot?
    public let turnState: ChatTurnState

    public init(
        id: UUID = UUID(),
        title: String,
        createdAt: Date = Date(),
        messages: [ChatMessage] = [],
        targetIDs: [UUID] = [],
        mode: SessionMode = .explore,
        titleGenerationState: TitleGenerationState = .idle,
        lastGeneratedTitle: String? = nil,
        turnState: ChatTurnState = ChatTurnState(),
        folderTarget: ExplorationTarget? = nil
    ) {
        self.folderTarget = folderTarget
        self.id = id
        self.title = title
        self.createdAt = createdAt
        self.messages = messages
        self.targetIDs = targetIDs
        self.mode = mode
        self.titleGenerationState = titleGenerationState
        self.lastGeneratedTitle = lastGeneratedTitle
        self.turnState = turnState
    }

    public convenience init(model: Model.ChatSession, turnState: ChatTurnState = ChatTurnState()) {
        self.init(
            id: model.id,
            title: model.title,
            createdAt: model.createdAt,
            messages: model.messages.map { ChatMessage(model: $0) },
            targetIDs: model.targetIDs,
            mode: model.mode,
            titleGenerationState: model.titleGenerationState,
            lastGeneratedTitle: model.lastGeneratedTitle,
            turnState: turnState,
            folderTarget: model.folderTarget
        )
    }

    public func toModel() -> Model.ChatSession {
        Model.ChatSession(
            id: id,
            title: title,
            titleGenerationState: titleGenerationState,
            lastGeneratedTitle: lastGeneratedTitle,
            createdAt: createdAt,
            messages: messages.map { $0.toModel() },
            targetIDs: targetIDs,
            mode: mode,
            folderTarget: folderTarget
        )
    }

    /// Returns "whether this session accepts settings / target selection / mode changes".
    public var isLockedForSettingsChange: Bool {
        messages.contains { $0.role == .user }
    }
}
