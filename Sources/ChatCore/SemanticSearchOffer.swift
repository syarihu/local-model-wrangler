import Foundation

/// Whether `semantic_search` goes into a turn's tool list.
public enum SemanticSearchOffer {
    /// A target counts only when it was indexed when the session's prompt was
    /// fixed and still is, so the tool never appears against the prompt's wording.
    public static func isOffered(
        turnTargetIDs: [UUID],
        sessionIndexedIDs: Set<UUID>,
        liveIndexedIDs: Set<UUID>,
        isEnabled: Bool,
        isServerRunning: Bool,
        isIndexing: Bool
    ) -> Bool {
        isEnabled && isServerRunning && !isIndexing
            && turnTargetIDs.contains { sessionIndexedIDs.contains($0) && liveIndexedIDs.contains($0) }
    }
}
