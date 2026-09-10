import Foundation

/// Explicit marker to separate `ChatMessage`'s stored role from its payload-send role.
/// Currently the only intended use is storing an internal nudge as `.system` while sending it
/// as `.user` in the payload.
public enum TransportRoleOverride: String, Codable, Sendable {
    /// Stored `.system` → payload `.user`. `ChatMessage` asserts in init that this is only
    /// accepted when role == .system.
    case systemAsUser
}
