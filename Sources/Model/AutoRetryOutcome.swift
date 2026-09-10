import Foundation

/// Terminal label representing how the auto-retry landed. Correlates with `runConversation`'s
/// `exitReason` but makes "the outcome from a retry perspective" independent. Referenced in
/// common by both `RecoveryMetadata` and JSONL `empty_response_auto_retry_resolved`.
public enum AutoRetryOutcome: String, Codable, Sendable {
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
