import Foundation

enum ChatRole: String {
    case system
    case user
    case assistant
    case tool
}

/// Lifecycle state of automatic title generation for the sidebar.
/// Expanded from Bool to an enum following codex review (H2). See the docs on `ChatSession`'s
/// `titleGenerationState` property for details.
enum TitleGenerationState: String {
    case idle
    case queued // waiting for the auxiliary LLM to start
    case inFlight // request issued, awaiting response
    case done // generation succeeded
    case failed // generation failed (retry is manual)
}

/// Per-session permission mode. This value switches the tool set exposed to the LLM and the
/// capability description in the system prompt. It can only be changed before the session
/// starts (= the first user message is submitted), and is fixed thereafter: changing the tool
/// list rewrites the area near the start of the system prompt in the llama.cpp chat template,
/// breaking llama.cpp's prompt cache prefix from position 0 and forcing the entire history to
/// be re-evaluated (measured spikes of ~200s). Locking per session keeps "the effective tool
/// set at the time this session started" invariant across turns.
enum SessionMode: String, Codable, CaseIterable, Comparable {
    /// Read-only. File exploration, semantic_search, and read-only gh/git subcommands only.
    /// No file edits, no commit/push, no command execution.
    case explore
    /// Read + write. Allows up to `Write` / `Edit` / `git_commit` / `git_create_branch`.
    /// No `git_push` / `gh_pr_create` / arbitrary command execution.
    case edit
    /// All of the above + `git_push` / `gh_pr_create` / `run_command`. Destructive operations
    /// always go through inline approval (`WriteApprovalService`).
    case command
    /// Same permissions as `.command`, but **auto-execution of `run_command`** by default.
    /// Cases that still show the approval UI as exceptions:
    /// - Calls where the LLM specified `requires_approval: true` on `run_command`
    /// - The code-side deny-list (`sudo` / destructive `rm -rf` / RCE like `curl|sh` /
    ///   `dd of=/dev/...` / `mkfs` / `chmod -R` on a system path / fork bomb, etc.)
    ///   always shows the approval UI regardless of the LLM's judgment
    /// - `git_commit` / `git_create_branch`: hooks (`pre-commit` / `commit-msg` /
    ///   `post-checkout`) can trigger arbitrary code execution, so approval continues even
    ///   in auto mode
    /// - `git_push` / `gh_pr_create`: approval always continues for both reasons of remote
    ///   publication and the `pre-push` hook
    ///
    /// `Write` / `Edit` require no approval, same as other modes (= in-scope file writes need
    /// no approval to begin with).
    case autoCommand = "auto_command"

    /// Permission strength rank. `.explore < .edit < .command < .autoCommand`.
    /// Used in a `<=` comparison against the result of `minimumSessionMode(for:)` to decide
    /// "is it at or above the minimum permitted mode". Making `.autoCommand` rank 3 means
    /// tools already exposed in `.command` (including run_command) are automatically exposed
    /// in `.autoCommand` too.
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
        case .explore: L10n.sessionModeExplore
        case .edit: L10n.sessionModeEdit
        case .command: L10n.sessionModeCommand
        case .autoCommand: L10n.sessionModeAuto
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

    /// A one-line description of "what this mode can do" for the system prompt and
    /// human-facing display. Written to match the currently implemented effective tool set so
    /// it doesn't contradict the longer description in `capabilitySummary(for:)`.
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

/// Terminal label representing how the auto-retry landed. Correlates with `runConversation`'s
/// `exitReason` but makes "the outcome from a retry perspective" independent. Referenced in
/// common by both `RecoveryMetadata` and JSONL `empty_response_auto_retry_resolved`.
enum AutoRetryOutcome: String {
    /// A final text answer came out in the recovered round.
    case finalAnswer = "final_answer"
    /// Failed to recover and another empty response arrived.
    case emptyAgain = "empty_again"
    /// The turn itself was cancelled.
    case cancelled
    /// Ended with an SSE / communication error.
    case error
    /// Hit max_rounds with continued tool spamming even after retry.
    case maxRounds = "max_rounds"
}

/// Projection data for the badge shown on an assistant row recovered via auto-retry.
/// The true source is ChatService's per-turn auto-retry event log, which also lands in JSONL
/// under separate kinds (`empty_response_auto_retry` / `empty_response_auto_retry_resolved`).
///
/// `eventID` holds the same ID as the event in JSONL, uniquely linking the three sides of
/// UI <-> JSONL <-> debug extraction. `outcome` is nil at projection time and is replaced
/// with a finalized value when the turn ends (the struct is immutable, so a new
/// `RecoveryMetadata` is created and reassigned to the assistant).
struct RecoveryMetadata: Hashable {
    /// ID that uniquely identifies the per-turn auto-retry event. Holds the same value as
    /// JSONL `retry_event_id`.
    let eventID: UUID
    /// The round where the empty response occurred (= the side that triggered retry).
    let triggerRound: Int
    /// The outcome finalized when the turn ends. nil at projection time.
    let outcome: AutoRetryOutcome?
}

/// Explicit marker to separate `ChatMessage`'s stored role from its payload-send role.
/// Currently the only intended use is storing an internal nudge as `.system` while sending it
/// as `.user` in the payload. If another pattern is needed in the future, add a new case and
/// keep operating as a closed enumeration (not allowing all of ChatRole? blocks invalid
/// combinations at the type level).
enum TransportRoleOverride: Equatable {
    /// Stored `.system` → payload `.user`. `ChatMessage` asserts in init that this is only
    /// accepted when role == .system.
    case systemAsUser
}

/// Messages are reference-type ObservableObjects so the subscription scope is per row.
/// Streaming token append (`message.content += text`) does not fire the session's
/// `@Published var messages: [ChatMessage]` (the class ref in the array is unchanged), so
/// the whole `ConversationView` isn't re-evaluated; the structure re-evaluates only that
/// row's `MessageRowView`.
@MainActor
final class ChatMessage: ObservableObject, Identifiable {
    let id: UUID
    let role: ChatRole
    @Published var content: String
    let createdAt: Date
    @Published var completedAt: Date?
    @Published var toolCalls: [ToolInvocation]?
    let toolCallID: String?
    /// Shortened label to display in the UI (for showing only the label, since directly
    /// displaying the huge body expanded by a slash command in the user message would freeze
    /// the conversation view). When nil, `content` is displayed as is.
    let displayContent: String?
    /// References to the CLAUDE.md/AGENTS.md chunks injected via preassembly when creating
    /// this assistant message. Used to show a "Context: .." chip in the UI (attached only to
    /// the first assistant placeholder of the turn, not duplicated while tool rounds continue).
    @Published var preassemblyContexts: [PreassemblyContextRef]?
    /// Limited marker for the role to rewrite and send when building the payload (e.g.
    /// storing an internal nudge as `.system` while sending it as `.user` in the payload).
    /// `buildPayloadMessages` looks at this and converts the role string on the payload.
    /// For a normal message with `nil`, the stored role becomes the payload role as is.
    /// An invalid combination (e.g. attaching systemAsUser to an assistant role) is made an
    /// assertion failure in init so it's caught in dev.
    let transportRoleOverride: TransportRoleOverride?
    /// UI badge info attached to this assistant, originating from internal events like
    /// auto-retry. ChatService writes it as a projection from the per-turn event log.
    @Published var recoveryMetadata: RecoveryMetadata?

    /// Field for overriding the `content` sent to the LLM in `buildPayloadMessages` with this
    /// value instead of `content`. Used to **persist preassembly (Code Auto-RAG / Global
    /// Context) prepended into the corresponding user message**. Separates the roles:
    /// `displayContent` for UI, `content` for the user's original text, and
    /// `payloadContentOverride` for LLM sending.
    /// For a normal message with nil, `content` rides on the payload as is, as before.
    /// Design rationale for persisting: the old implementation inserted preassembly as a
    /// system message at index 1 every turn and then removed it, but across turns everything
    /// from token position 970 onward shifted, causing the KV cache to discard everything past
    /// the pos=970 (end of system prompt) checkpoint. We observed TTFT spikes over 3 minutes
    /// from re-evaluating 30K tokens of history on a new turn, so we bind preassembly to the
    /// user msg of the turn where it occurs and keep it immutable thereafter to preserve the
    /// cache prefix.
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
        // Override combination guard. assert is a no-op in release builds, but it catches
        // calls in dev where "the stored role and override don't line up" early.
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

/// An independent ObservableObject holding the progress state of one turn (one cycle from a
/// user utterance to the assistant's final response). By separating it from `ChatSession`:
///
/// - Re-evaluation due to `messages` array changes (append etc.) no longer drags in the small
///   views that subscribe only to turn progress state (`liveTurnTimer` / `continuationBanner`
///   / thinking indicator).
/// - Conversely, changes to `currentTurnStartedAt` / `lastTurnElapsed` /
///   `awaitingFirstByteSince`, which move frequently at turn start/end, no longer re-evaluate
///   `messagesArea` (which scans the history count in one pass).
///
/// The old structure had everything on `ChatSession`, so a turn-state change re-evaluated the
/// whole conversation pane and ran `messagesArea`'s displayMessages build proportional to the
/// history count. We stop that by separating observation scopes.
@MainActor
final class ChatTurnState: ObservableObject {
    @Published var pendingContinuation: Bool
    @Published var currentTurnStartedAt: Date?
    @Published var lastTurnElapsed: TimeInterval?
    /// The start time of waiting from issuing the SSE request until the first byte arrives.
    /// Used to visualize in the UI as "recomputing" cases where there's prolonged silence due
    /// to prompt re-evaluation, such as right after the KV cache is discarded on a session
    /// switch. Reset to nil when the first event is received.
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

/// Keeping the session a reference-type ObservableObject means `messages` updates during
/// streaming don't propagate to the publish of the `ChatService.sessions` array, so only the
/// body of the `ConversationView` subscribing to the target session is evaluated. Unlike value
/// types, mutation via `sessions[i].xxx = ...` doesn't change the array itself, so
/// `@Published var sessions: [ChatSession]` fires only on array add/remove/reorder.
///
/// Turn progress state (`pendingContinuation` / `currentTurnStartedAt` / `lastTurnElapsed` /
/// `awaitingFirstByteSince`) is split out into a separate ObservableObject `ChatTurnState`
/// so observation scopes can be separated on the UI side.
@MainActor
final class ChatSession: ObservableObject, Identifiable {
    let id: UUID
    @Published var title: String
    /// State of automatic LLM title generation. codex review (H2) pointed out that with a Bool,
    /// the not-started / downloading / crash-time drops would be made permanent, so it was
    /// expanded to an enum.
    ///
    /// State transitions:
    /// - `.idle`: initial. After the first user utterance, transitions to `.inFlight` if the
    ///   auxiliary LLM is running, or holds at `.queued` if not.
    /// - `.queued`: a session waiting for the auxiliary LLM to start. When `AuxiliaryLLMService`
    ///   transitions to `.running`, `ChatService.backfillQueuedTitles()` issues generation
    ///   requests in bulk and advances them to `.inFlight`.
    /// - `.inFlight`: request issued, awaiting response.
    /// - `.done`: generation succeeded (or, not distinguished from a manual user rename).
    /// - `.failed`: generation request failed. Retry is treated as manual (variant switch / reset).
    ///
    /// Reason for making it `@Published` (codex review 2nd pass): since SessionRow now draws
    /// the right-edge affordance differently for `.queued`/`.inFlight`/`.failed`, the row needs
    /// to redraw on state transitions.
    @Published var titleGenerationState: TitleGenerationState = .idle
    /// The title the LLM most recently produced successfully. When regeneration fails, used to
    /// revert to this held last-successful title rather than rolling back to the mechanical
    /// `prefix(40)` fallback (codex review 2nd pass: suppress destructive rollback on failure).
    /// nil until the first success; does not track manual renames (= only remembers the last
    /// title the LLM chose).
    var lastGeneratedTitle: String?
    let createdAt: Date
    @Published var messages: [ChatMessage]
    @Published var targetIDs: [UUID]
    /// The session's permission mode. Holds the value snapshotted from
    /// `AppSettings.defaultSessionMode` in `newSession()`. After the first user message is
    /// submitted, `ChatView` disables the UI to lock it (a mid-conversation change rewrites
    /// `tools[]` / system prompt and breaks the prompt cache prefix from position 0).
    @Published var mode: SessionMode
    /// Turn progress state. Since it relies on internal publishing rather than `@Published`,
    /// changes to `turnState.currentTurnStartedAt` etc. don't publish the whole `ChatSession`.
    /// Only views that separately subscribe to `turnState` via `@ObservedObject` are
    /// re-evaluated.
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
    /// Returns "whether this session accepts settings / target selection / mode changes".
    /// Becomes false the moment the first user message arrives. See the `SessionMode` type's
    /// doc comment for the reason (= a tool-set change destroys the prompt cache prefix).
    /// However, intermediate system / tool / assistant messages are "in-progress turn state",
    /// so they aren't counted; the decision is based purely on whether a user utterance exists.
    var isLockedForSettingsChange: Bool {
        messages.contains { $0.role == .user }
    }
}
