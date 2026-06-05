import Foundation

/// Inline approval gateway for destructive write tools (`git_commit`,
/// `git_create_branch`, `git_push`, `gh_pr_create`). Tools call
/// `requestApproval(...)` from any actor and await an `ApprovalResult` —
/// `.approved` if the user approved, `.denied(message:)` on rejection or
/// task cancellation. The optional `message` carries an explicit reason or
/// next-action hint from the user so the LLM can see *why* the call was
/// blocked instead of treating it as a generic tool error.
///
/// Continuations are kept private to the service (never leak into the
/// `@Published` state) so that cancellation paths
/// (`cancelPending(sessionID:)` / `cancelAll()`) can resume them safely
/// without UI bindings holding references.
///
/// Concurrency assumption: the caller (`ChatService.executeToolCalls`)
/// serializes mutating tool execution, so at most one approval is in flight
/// at any moment. The orphan-continuation cleanup in `cancelPending` exists
/// as a defensive safety net only.
@MainActor
final class WriteApprovalService: ObservableObject {
    static let shared = WriteApprovalService()

    /// The single approval currently shown in the UI. `nil` when nothing is
    /// awaiting user response. Consumers should compare `sessionID` against
    /// the current chat session and only render the inline panel on a match.
    @Published private(set) var pending: PendingApproval?

    private var continuations: [UUID: CheckedContinuation<ApprovalResult, Never>] = [:]

    /// Outcome of an approval request. `.denied(message:)` carries an optional
    /// user-provided reason (e.g. "use --amend instead") so tools can surface
    /// it back to the LLM in the tool result. `nil` message means the user
    /// rejected without leaving a note — the tool should still treat this as
    /// a hard deny and stop retrying.
    enum ApprovalResult: Equatable {
        case approved
        case denied(message: String?)

        var isApproved: Bool {
            if case .approved = self { return true }
            return false
        }

        /// User-attached note on a deny. `nil` for approve or for a no-message
        /// deny (Esc / silent reject).
        var denialMessage: String? {
            if case let .denied(message) = self { return message }
            return nil
        }
    }

    /// Tool-result string returned when the user denies an approval.
    ///
    /// **`Error: [USER_DENIED] ...` prefix** — `ChatService.runOne` decides
    /// `isError` purely from `result.hasPrefix("Error:")`, so the prefix
    /// preserves the existing error pipeline (dedup invalidation, UI error
    /// styling, `clearReason` classification) while `[USER_DENIED]` lets the
    /// LLM and downstream tooling tell a deny apart from a tool failure.
    ///
    /// **Stop instruction repeated and placed *before* the user note** — the
    /// tool result is later prefix-truncated to ~16KB in `BuiltinToolProvider`
    /// for context-budget reasons. If a user pasted a long rationale, a stop
    /// line at the very end could be cut off, so we put one up front (always
    /// present) and reinforce at the end. The user free-text is also length-
    /// capped at `denialUserMessageMaxChars`.
    ///
    /// **Line-prefix quoting instead of paired fences** — every line of the
    /// user note is prefixed with `> ` (markdown-style blockquote). Paired
    /// fences like `<<<USER_MESSAGE` / `USER_MESSAGE>>>` can be "escaped" by
    /// a user who pastes the closing token, leaking the rest as system text.
    /// Per-line prefixes have no closing token to forge: even if the user
    /// writes literal `> Do not retry...`, the LLM sees that string still
    /// inside the quoted block (its enclosing line carries the `> ` marker).
    nonisolated static let denialUserMessageMaxChars = 1000

    /// Single source of truth for the prefix that marks a tool result as
    /// "user denied approval". `ChatService.didMutateState` / `clearReason`
    /// and `ChatView.resultView` all match on this prefix to switch behavior;
    /// keeping it here prevents string drift across the four call sites.
    nonisolated static let userDeniedPrefix = "Error: [USER_DENIED]"

    /// Returns true when `text` is a tool_result body produced by
    /// `formatDeniedToolResult`. Use this instead of inlining the literal
    /// `hasPrefix("Error: [USER_DENIED]")` check.
    nonisolated static func isUserDeniedToolResult(_ text: String) -> Bool {
        text.hasPrefix(userDeniedPrefix)
    }

    nonisolated static func formatDeniedToolResult(
        toolName: String,
        action: String,
        userMessage: String?
    ) -> String {
        var lines = [
            "\(userDeniedPrefix) tool=\(toolName)",
            "The user explicitly denied \(action).",
            "Do not retry this call. Wait for the user's next instruction before taking any further action."
        ]
        if let userMessage, !userMessage.isEmpty {
            let (capped, truncated) = capUserMessage(userMessage)
            lines.append("User's message (each line below prefixed with `> `):")
            for rawLine in capped.split(separator: "\n", omittingEmptySubsequences: false) {
                lines.append("> \(rawLine)")
            }
            if truncated {
                lines.append("(message truncated to \(denialUserMessageMaxChars) chars)")
            }
        } else {
            lines.append("User's message: (none)")
        }
        lines.append("Reminder: do not retry. Wait for the user's next instruction.")
        return lines.joined(separator: "\n")
    }

    /// Cap the user-provided rationale so a long paste can't push the
    /// trailing stop line past the tool-result truncation window. Operates
    /// on `Character` boundaries (Swift's `String.prefix`), so emoji and
    /// surrogate pairs survive intact.
    private nonisolated static func capUserMessage(_ message: String) -> (String, Bool) {
        if message.count <= denialUserMessageMaxChars {
            return (message, false)
        }
        let capped = String(message.prefix(denialUserMessageMaxChars))
        return (capped, true)
    }

    struct PendingApproval: Identifiable, Equatable {
        let id: UUID
        let sessionID: UUID
        let turnID: UUID
        let toolName: String
        let title: String
        let summary: String
        let detail: String
        /// Resolved command line that will run on approval (e.g.
        /// `git push origin feature/foo --set-upstream`). Shown in the panel
        /// so the user reviews the actual invocation, not a paraphrase.
        let resolvedCommand: String

        static func == (lhs: PendingApproval, rhs: PendingApproval) -> Bool {
            lhs.id == rhs.id
        }
    }

    private init() {}

    /// Request approval and suspend until the user responds. Returns
    /// `.denied(message: nil)` if the awaiting Task is cancelled (covers
    /// stream cancel, app exit).
    func requestApproval(
        sessionID: UUID,
        turnID: UUID,
        toolName: String,
        title: String,
        summary: String,
        detail: String,
        resolvedCommand: String
    ) async -> ApprovalResult {
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<ApprovalResult, Never>) in
                self.continuations[id] = continuation
                self.pending = PendingApproval(
                    id: id,
                    sessionID: sessionID,
                    turnID: turnID,
                    toolName: toolName,
                    title: title,
                    summary: summary,
                    detail: detail,
                    resolvedCommand: resolvedCommand
                )
            }
        } onCancel: {
            // onCancel runs synchronously off the MainActor, so we hop back
            // before touching `continuations` / `pending`.
            Task { @MainActor in
                self.resolve(id: id, result: .denied(message: nil))
            }
        }
    }

    /// Resolve the approval the UI is currently showing. `message` is only
    /// honored on deny (a user note attached when denying). On approve it is
    /// ignored — there is no tool path that needs an approve-side note.
    func resolveCurrent(approved: Bool, message: String? = nil) {
        guard let p = pending else { return }
        let result: ApprovalResult = approved
            ? .approved
            : .denied(message: normalizeMessage(message))
        resolve(id: p.id, result: result)
    }

    /// Reject any approval that originated from `sessionID`. Called when the
    /// user deletes the session, switches away from it, or cancels its
    /// stream — the LLM Task is no longer reachable from the UI so we
    /// release its continuation rather than leak it.
    func cancelPending(sessionID: UUID) {
        if let p = pending, p.sessionID == sessionID {
            resolve(id: p.id, result: .denied(message: nil))
        }
        // Defensive: drop any orphan continuations we lost the `pending`
        // pointer to (shouldn't happen given the serialized executor, but
        // leaking a continuation is worse than a spurious deny).
        for (id, cont) in continuations where pending?.id != id {
            continuations.removeValue(forKey: id)
            cont.resume(returning: .denied(message: nil))
        }
    }

    /// Reject every outstanding approval. Called from
    /// `applicationWillTerminate` so suspended tasks don't trip
    /// `SWIFT TASK CONTINUATION MISUSE` during shutdown.
    func cancelAll() {
        let all = continuations
        continuations.removeAll()
        pending = nil
        for (_, cont) in all {
            cont.resume(returning: .denied(message: nil))
        }
    }

    private func resolve(id: UUID, result: ApprovalResult) {
        guard let cont = continuations.removeValue(forKey: id) else { return }
        if pending?.id == id {
            pending = nil
        }
        cont.resume(returning: result)
    }

    private func normalizeMessage(_ message: String?) -> String? {
        guard let message else { return nil }
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
