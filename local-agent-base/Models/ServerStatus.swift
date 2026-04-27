import Foundation

enum ServerStatus: String, Sendable {
    case stopped
    case starting
    case running
    case error
}
