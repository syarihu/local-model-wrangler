import Model

/// The decisions behind `ProcessManager.handleExit`, kept free of processes.
enum ServerExit {
    enum Role: String {
        /// The backend when it runs without the proxy.
        case server
        case proxy
        case backend = "model backend"

        /// The process that cannot serve without this one.
        var partner: Role? {
            switch self {
            case .server: nil
            case .proxy: .backend
            case .backend: .proxy
            }
        }
    }

    struct Outcome: Equatable {
        var status: ServerStatus
        var message: String
    }

    static func cause(signaled: Bool, code: Int32) -> String {
        signaled ? "was killed by signal \(code)" : "exited with code \(code)"
    }

    static func outcome(status: ServerStatus, exited: Role, signaled: Bool, code: Int32, stopsPartner: Bool) -> Outcome {
        var message = "[server] \(exited.rawValue) \(cause(signaled: signaled, code: code))"
        if stopsPartner, let partner = exited.partner {
            message += "; stopping the \(partner.rawValue)"
        }
        // A server that never became ready failed to start.
        return Outcome(status: status == .running ? .stopped : .error, message: message)
    }
}
