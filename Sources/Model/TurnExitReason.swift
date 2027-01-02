import Foundation

/// Classification of turn-end paths. `rounds` alone could not distinguish
/// "hit the limit" from "got an empty response on the 30th round and
/// early-returned", so we emit this explicitly.
public enum TurnExitReason: String, Sendable, CaseIterable {
    /// Exited at the `while rounds < maxToolRounds` boundary (= hit limit).
    case maxRounds = "max_rounds"
    /// Normal end where the model returned a final answer as text rather than
    /// a tool call.
    case finalAnswer = "final_answer"
    /// The model returned nothing (content="" && tool_calls=[]).
    case emptyResponse = "empty_response"
    /// Communication error originating from SSE / HTTP.
    case streamError = "stream_error"
    /// Cancelled via `cancelStreaming()` etc.
    case cancelled

    /// The `turn_done` reason sent to `lmw`, one of the values listed on
    /// `CLIServerMessage.TurnDone.reason` in LMWProtocol (which Model does not
    /// depend on). An unknown ending counts as cancelled, so that an answer is
    /// never claimed to be complete without knowing.
    public static func turnDoneReason(for exitReason: TurnExitReason?) -> String {
        switch exitReason {
        case .finalAnswer, .emptyResponse, .maxRounds: return "completed"
        case .streamError: return "error"
        case .cancelled, nil: return "cancelled"
        }
    }
}
