import Foundation

enum ServerStatus: String {
    case stopped
    case starting
    case running
    case error

    /// Localized display label. Single source for the status word shown in the
    /// menu bar and the server management UI (the colored status dot is added by
    /// each call site).
    var label: String {
        switch self {
        case .stopped: L10n.statusStopped
        case .starting: L10n.statusStarting
        case .running: L10n.statusRunning
        case .error: L10n.statusError
        }
    }
}
