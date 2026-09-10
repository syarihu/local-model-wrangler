import Foundation

public struct RecoveryMetadata: Hashable, Sendable, Codable {
    /// ID that uniquely identifies the per-turn auto-retry event. Holds the same value as
    /// JSONL `retry_event_id`.
    public let eventID: UUID
    /// The round where the empty response occurred (= the side that triggered retry).
    public let triggerRound: Int
    /// The outcome finalized when the turn ends. nil at projection time.
    public let outcome: AutoRetryOutcome?

    public init(eventID: UUID, triggerRound: Int, outcome: AutoRetryOutcome? = nil) {
        self.eventID = eventID
        self.triggerRound = triggerRound
        self.outcome = outcome
    }
}
