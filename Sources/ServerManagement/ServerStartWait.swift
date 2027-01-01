import Foundation
import Model

public enum ServerStartOutcome: Equatable, Sendable {
    case ready
    case failed(String)
}

/// The decisions behind `ProcessManager.ensureServerReady`, kept free of
/// processes and sockets.
enum ServerStartWait {
    /// What to do before waiting.
    enum Entry: Equatable {
        case join
        case start
        /// A dead process is left over: clean up, then start.
        case restart
        case refuseStopped
        case refuseExited
    }

    static func entry(status: ServerStatus, hasProcess: Bool, hasExitedProcess: Bool, startIfStopped: Bool) -> Entry {
        if hasExitedProcess { return startIfStopped ? .restart : .refuseExited }
        // `error` with a live process is usually a slow load that will recover.
        if hasProcess || status == .starting || status == .running { return .join }
        return startIfStopped ? .start : .refuseStopped
    }

    struct Observation {
        var status: ServerStatus
        /// `stop` was called since the wait began.
        var stopped: Bool
        var hasProcess: Bool
        var processExited: Bool
        var backendReady: Bool
        var proxyReady: Bool
        var timedOut: Bool
    }

    enum Step: Equatable {
        case wait
        case ready
        case stopped
        case exited
        case timedOut
    }

    static func step(_ o: Observation) -> Step {
        // Stopping also ends the process, so it is checked before the exit.
        if o.stopped { return .stopped }
        if o.processExited { return .exited }
        if !o.hasProcess, o.status == .stopped || o.status == .error { return .stopped }
        if o.status == .running, o.backendReady, o.proxyReady { return .ready }
        return o.timedOut ? .timedOut : .wait
    }

    static let stoppedReason = "The server was stopped before it was ready"

    static func timeoutReason(seconds: Int) -> String {
        "The model was still loading after \(seconds) seconds. It keeps loading in the app: "
            + "run lmw again to keep waiting, or stop the server from the app's menu bar."
    }

    /// The last lines of the newest server session, or of the whole buffer once
    /// the session marker has scrolled out of it.
    static func logTail(_ lines: [String], count: Int = 5) -> [String] {
        let start = lines.lastIndex { $0.contains("[server-session") }.map { $0 + 1 } ?? 0
        return Array(lines[start...].suffix(count))
    }
}
