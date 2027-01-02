import Combine
import Foundation
import LMWProtocol
import Model

/// Translates one CLI-owned `ChatSession`'s state changes into wire events for
/// the connected terminal client.
///
/// Pure Combine observation: it subscribes to the same `@Published` surfaces
/// the SwiftUI views use (`session.$messages`, per-message `$content` /
/// `$toolCalls` / `$completedAt`, `ChatService.$isStreaming`,
/// `WriteApprovalService.$pending`) and never touches the conversation hot
/// path. The payload pipeline (`buildPayloadMessages`, preassembly binding,
/// sortedKeys, empty-assistant filtering) is structurally unreachable from
/// here, so the prompt-cache rules in CLAUDE.md cannot regress via the CLI.
///
/// Observation soundness relies on two existing invariants:
/// - assistant `content` is append-only while streaming and immutable after
///   completion (a cache rule), so suffix-diffing yields exact deltas
/// - auto-retry only removes assistant placeholders that are still empty
///   (no deltas were ever emitted for them), so a removal never contradicts
///   text the client already printed
@MainActor
final class CLISessionForwarder {
    let session: ChatSession

    /// True between "the bridge accepted a user_message/continue_turn for this
    /// session" and the corresponding turn_done. Gates the global
    /// `ChatService.isStreaming` observation so app-window turns don't produce
    /// phantom turn_done events on this connection.
    private(set) var turnActive = false

    private let emit: (CLIServerMessage) -> Void

    private var rootCancellables: Set<AnyCancellable> = []
    /// Per-message subscriptions, dropped when the message disappears from the
    /// session (nudge removal, auto-retry placeholder removal).
    private var messageCancellables: [UUID: Set<AnyCancellable>] = [:]
    private var knownMessageIDs: Set<UUID> = []
    /// Last `content` length already emitted as text_delta, per assistant
    /// message. Measured in Characters (String count); content is append-only
    /// so the suffix from this offset is exactly the new tokens.
    private var emittedLength: [UUID: Int] = [:]
    private var doneEmitted: Set<UUID> = []
    /// Keyed `<assistant message ID>:<tool_call_id>` — sessions saved earlier
    /// can repeat ids across rounds/turns, so the call id alone may not be
    /// unique within a session.
    private var startedCallKeys: Set<String> = []
    private var finishedCallKeys: Set<String> = []
    /// Approval currently forwarded to the client; used to emit
    /// approval_resolved when it is settled elsewhere (app UI, cancellation).
    private(set) var forwardedApprovalID: UUID?

    private static let resultPreviewMaxChars = 400

    init(session: ChatSession, emit: @escaping (CLIServerMessage) -> Void) {
        self.session = session
        self.emit = emit

        session.$messages
            .sink { [weak self] messages in
                self?.reconcile(messages)
            }
            .store(in: &rootCancellables)

        ChatSessionStore.shared.$isStreaming
            .removeDuplicates()
            .sink { [weak self] streaming in
                guard let self, !streaming, self.turnActive else { return }
                self.turnActive = false
                // Read now: the next turn clears it.
                let exitReason = self.session.turnState.exitReason
                // At the end of a turn that was not cancelled, isStreaming flips
                // false inside runConversation's defer *before* finishTurn
                // records lastTurnElapsed and before any trailing message
                // cleanup. Hop once through the main queue so those writes land
                // before we snapshot the rest of the turn outcome.
                DispatchQueue.main.async {
                    self.emitTurnDone(exitReason: exitReason)
                }
            }
            .store(in: &rootCancellables)

        WriteApprovalService.shared.$pending
            .sink { [weak self] pending in
                self?.handlePendingApproval(pending)
            }
            .store(in: &rootCancellables)
    }

    /// Called by the bridge right after ChatService accepted a turn for this
    /// session.
    func beginTurn() {
        turnActive = true
        // ChatService cannot clear it for a session the app has deleted.
        session.turnState.exitReason = nil
        emit(.turnStarted)
    }

    func teardown() {
        rootCancellables.removeAll()
        messageCancellables.removeAll()
    }

    // MARK: - Messages

    private func reconcile(_ messages: [ChatMessage]) {
        let currentIDs = Set(messages.map(\.id))

        for removed in knownMessageIDs.subtracting(currentIDs) {
            messageCancellables.removeValue(forKey: removed)
            emittedLength.removeValue(forKey: removed)
            doneEmitted.remove(removed)
        }

        for message in messages where !knownMessageIDs.contains(message.id) {
            if message.role == .assistant {
                observeAssistant(message)
            }
            // user: echoed locally by the CLI. system: internal nudges.
            // tool: results are forwarded via the assistant's $toolCalls
            // (attachToolResult), which carries resultText + isError.
        }

        knownMessageIDs = currentIDs
    }

    private func observeAssistant(_ message: ChatMessage) {
        var subs: Set<AnyCancellable> = []
        let id = message.id

        message.$content
            .sink { [weak self] content in
                guard let self else { return }
                let already = self.emittedLength[id] ?? 0
                guard content.count > already else { return }
                let delta = String(content.dropFirst(already))
                self.emittedLength[id] = content.count
                self.emit(.textDelta(.init(messageId: id, text: delta)))
            }
            .store(in: &subs)

        message.$completedAt
            .sink { [weak self] completedAt in
                guard let self, completedAt != nil, !self.doneEmitted.contains(id) else { return }
                self.doneEmitted.insert(id)
                self.emit(.assistantDone(.init(messageId: id)))
            }
            .store(in: &subs)

        message.$toolCalls
            .sink { [weak self] calls in
                guard let self, let calls else { return }
                for call in calls {
                    let key = "\(id.uuidString):\(call.id)"
                    if !self.startedCallKeys.contains(key) {
                        self.startedCallKeys.insert(key)
                        self.emit(.toolCallStarted(.init(
                            callId: call.id,
                            name: call.name,
                            arguments: call.arguments
                        )))
                    }
                    if call.resultText != nil, !self.finishedCallKeys.contains(key) {
                        self.finishedCallKeys.insert(key)
                        let result = call.resultText ?? ""
                        self.emit(.toolCallFinished(.init(
                            callId: call.id,
                            name: call.name,
                            isError: call.isError,
                            resultPreview: String(result.prefix(Self.resultPreviewMaxChars)),
                            resultBytes: result.utf8.count
                        )))
                    }
                }
            }
            .store(in: &subs)

        messageCancellables[id] = subs
    }

    // MARK: - Turn end

    private func emitTurnDone(exitReason: TurnExitReason?) {
        // Make this turn's metrics durable before telling the client the turn is
        // done: a `lmw -p` reader exits on turn_done and immediately tails
        // agent.jsonl, which would otherwise race the async log writes.
        // `cancelStreaming` queues turn_summary before it flips isStreaming.
        // runConversation's defer queues it after, but the sink above hops us
        // through DispatchQueue.main.async, so the rest of that defer completes
        // before we get here. (Don't drop that main-queue hop: it's
        // load-bearing.) The queue barrier then drains what is queued to disk. A
        // cancelled round's stream_round is queued only when its task unwinds,
        // so it may still be written after turn_done.
        AgentMetricsLogger.shared.flushPendingWrites()
        let elapsedMs = session.turnState.lastTurnElapsed.map { Int($0 * 1000) }
        let stats = BackendStatsService.shared
        emit(.turnDone(.init(
            reason: TurnExitReason.turnDoneReason(for: exitReason),
            pendingContinuation: session.turnState.pendingContinuation,
            elapsedMs: elapsedMs,
            contextUsed: stats.displayedTotalContext > 0 ? stats.displayedTotalContext : nil,
            contextMax: stats.maxContext,
            tokensPerSecond: stats.tokensPerSecond
        )))
    }

    // MARK: - Approval

    private func handlePendingApproval(_ pending: WriteApprovalService.PendingApproval?) {
        if let forwarded = forwardedApprovalID, pending?.id != forwarded {
            // Settled by someone else (app UI answer, cancel paths) or replaced.
            forwardedApprovalID = nil
            emit(.approvalResolved(.init(approvalId: forwarded)))
        }
        guard let pending, pending.sessionID == session.id, forwardedApprovalID != pending.id else { return }
        forwardedApprovalID = pending.id
        emit(.approvalRequest(.init(
            approvalId: pending.id,
            toolName: pending.toolName,
            title: pending.title,
            summary: pending.summary,
            detail: pending.detail,
            resolvedCommand: pending.resolvedCommand
        )))
    }

    /// Client answered the forwarded approval. Validates against the service's
    /// current pending so a stale answer (already resolved in the app UI)
    /// becomes a no-op instead of resolving the wrong request.
    func resolveApproval(id: UUID, approved: Bool, message: String?) {
        guard WriteApprovalService.shared.pending?.id == id else { return }
        forwardedApprovalID = nil
        WriteApprovalService.shared.resolveCurrent(approved: approved, message: message)
    }
}
