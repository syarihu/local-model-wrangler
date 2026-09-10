import Foundation

public enum ServerStatus: String, Codable, Sendable {
    case stopped
    case starting
    case running
    case error
}
