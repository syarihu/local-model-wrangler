import Foundation
import Model

/// Makes tool call IDs unique before they are stored in the session: results are
/// looked up by ID, and rewriting one later would break the prompt cache prefix.
public enum ToolCallIDs {
    /// Keeps each first occurrence of an unused, non-empty ID. The rest get a
    /// counter-based ID, so the result depends only on the arguments.
    public static func assigningUniqueIDs(
        to calls: [ToolInvocation],
        usedIDs: Set<String>
    ) -> [ToolInvocation] {
        // Includes later calls' IDs, so that a generated ID never takes one.
        var reserved = usedIDs.union(calls.map(\.id))
        var kept: Set<String> = []
        var counter = 0

        return calls.map { call in
            if !call.id.isEmpty, !usedIDs.contains(call.id), kept.insert(call.id).inserted {
                return call
            }
            var renamed = call
            repeat {
                counter += 1
                renamed.id = "call" + String(format: "%05d", counter)
            } while reserved.contains(renamed.id)
            reserved.insert(renamed.id)
            return renamed
        }
    }
}
