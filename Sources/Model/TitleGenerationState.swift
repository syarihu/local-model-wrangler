import Foundation

/// Lifecycle state of automatic title generation for the sidebar.
public enum TitleGenerationState: String, Codable, Sendable {
    case idle
    case queued // waiting for the auxiliary LLM to start
    case inFlight // request issued, awaiting response
    case done // generation succeeded
    case failed // generation failed (retry is manual)
}
