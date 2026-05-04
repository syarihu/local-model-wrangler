import Foundation

/// Inline approval gateway for destructive write tools (`git_commit`,
/// `git_create_branch`, `git_push`, `gh_pr_create`). Tools call
/// `requestApproval(...)` from any actor and await a Bool — true if the user
/// approved, false on rejection or task cancellation. The pending request is
/// published so `ChatView` can swap the message input for an inline approval
/// panel when the chat session that issued the request is currently visible.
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

    private var continuations: [UUID: CheckedContinuation<Bool, Never>] = [:]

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

    /// Request approval and suspend until the user responds. Returns `false`
    /// if the awaiting Task is cancelled (covers stream cancel, app exit).
    func requestApproval(
        sessionID: UUID,
        turnID: UUID,
        toolName: String,
        title: String,
        summary: String,
        detail: String,
        resolvedCommand: String
    ) async -> Bool {
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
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
                self.resolve(id: id, approved: false)
            }
        }
    }

    /// Resolve the approval the UI is currently showing.
    func resolveCurrent(approved: Bool) {
        guard let p = pending else { return }
        resolve(id: p.id, approved: approved)
    }

    /// Reject any approval that originated from `sessionID`. Called when the
    /// user deletes the session, switches away from it, or cancels its
    /// stream — the LLM Task is no longer reachable from the UI so we
    /// release its continuation rather than leak it.
    func cancelPending(sessionID: UUID) {
        if let p = pending, p.sessionID == sessionID {
            resolve(id: p.id, approved: false)
        }
        // Defensive: drop any orphan continuations we lost the `pending`
        // pointer to (shouldn't happen given the serialized executor, but
        // leaking a continuation is worse than a spurious deny).
        for (id, cont) in continuations where pending?.id != id {
            continuations.removeValue(forKey: id)
            cont.resume(returning: false)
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
            cont.resume(returning: false)
        }
    }

    private func resolve(id: UUID, approved: Bool) {
        guard let cont = continuations.removeValue(forKey: id) else { return }
        if pending?.id == id {
            pending = nil
        }
        cont.resume(returning: approved)
    }
}
