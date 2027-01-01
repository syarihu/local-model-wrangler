import Foundation
import Model

/// Which tool messages of one round still lack a result, so that cancelling the
/// turn can fill them before the next turn puts them on the wire.
public struct ToolRoundTracker: Sendable {
    /// Closing result for one tool message.
    public struct ClosingResult: Sendable, Equatable {
        public let messageID: UUID
        public let outcome: ToolOutcome
    }

    private struct Entry {
        let callID: String
        let messageID: UUID
        var started = false
        var closed = false
    }

    /// Fixed English text: tool results go into the prompt, so the bytes must not
    /// vary with date or locale.
    public static let cancelledPrefix = "Error: [CANCELLED]"
    public static let startedText = cancelledPrefix
        + " The user cancelled the turn before this call finished. Its result was discarded,"
        + " but it may have taken effect. Check the current state before repeating it."
    public static let notStartedText = cancelledPrefix
        + " The user cancelled the turn before this call started. It was not executed."

    public let assistantID: UUID
    /// Ordered, and not keyed by call ID, so that a repeated ID cannot drop a message.
    private var entries: [Entry] = []

    public init(assistantID: UUID) {
        self.assistantID = assistantID
    }

    public mutating func register(callID: String, messageID: UUID) {
        entries.append(Entry(callID: callID, messageID: messageID))
    }

    /// Marks every open entry with this ID: with a repeated ID it is unknown
    /// which one runs, and claiming "not executed" wrongly is the worse error.
    public mutating func markStarted(callID: String) {
        for index in entries.indices where entries[index].callID == callID && !entries[index].closed {
            entries[index].started = true
        }
    }

    /// Closes only the latest entry with this ID, which is the message the
    /// caller writes a result to. Earlier ones stay open until cancellation.
    public mutating func markClosed(callID: String) {
        guard let index = entries.lastIndex(where: { $0.callID == callID }) else { return }
        entries[index].closed = true
    }

    /// The assistant message's calls after a cancel. Goes by position, because
    /// with a repeated ID a lookup by ID overwrites the first call's real result
    /// and leaves the other one without any.
    public static func settling(_ calls: [ToolInvocation], with results: [ClosingResult]) -> [ToolInvocation] {
        calls.map { call in
            guard call.resultText == nil else { return call }
            var settled = call
            settled.resultText = results.first { $0.outcome.callID == call.id }?.outcome.text ?? startedText
            settled.isError = true
            return settled
        }
    }

    /// Results for every still-open entry, in call order. Closes them, so a
    /// second call returns nothing.
    public mutating func closeOpenCalls() -> [ClosingResult] {
        var results: [ClosingResult] = []
        for index in entries.indices where !entries[index].closed {
            let entry = entries[index]
            entries[index].closed = true
            let text = entry.started ? Self.startedText : Self.notStartedText
            let outcome = ToolOutcome(callID: entry.callID, text: text, isError: true)
            results.append(ClosingResult(messageID: entry.messageID, outcome: outcome))
        }
        return results
    }
}
