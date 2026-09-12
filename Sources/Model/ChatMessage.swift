import Foundation

/// Pure value-type representation of a chat message.
///
/// This is the target shape of an in-progress migration away from the reference
/// types in `AppState`, which is what the running app still builds and streams
/// into today. It is defined here first so the value semantics, `Codable` shape
/// and module boundary can be settled before the conversation loop moves over.
///
/// `AppState.ChatMessage` carries `toModel()` / `init(model:)` to bridge the two.
/// Those bridges currently have no production callers — they are exercised only
/// by the tests that pin the round-trip — so treat an empty "find usages" result
/// as expected rather than as dead code.
public struct ChatMessage: Identifiable, Sendable, Equatable, Codable {
    public var id: UUID
    public var role: ChatRole
    public var content: String
    public var createdAt: Date
    public var completedAt: Date?
    public var toolCalls: [ToolInvocation]?
    public var toolCallID: String?
    /// Shortened label to display in the UI (for showing only the label, since directly
    /// displaying the huge body expanded by a slash command in the user message would freeze
    /// the conversation view). When nil, `content` is displayed as is.
    public var displayContent: String?
    /// References to the CLAUDE.md/AGENTS.md chunks injected via preassembly when creating
    /// this assistant message.
    public var preassemblyContexts: [PreassemblyContextRef]?
    /// Limited marker for the role to rewrite and send when building the payload (e.g.
    /// storing an internal nudge as `.system` while sending it as `.user` in the payload).
    public var transportRoleOverride: TransportRoleOverride?
    /// UI badge info attached to this assistant, originating from internal events like auto-retry.
    public var recoveryMetadata: RecoveryMetadata?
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
}
