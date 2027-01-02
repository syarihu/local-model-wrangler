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

    static func outcome(status: ServerStatus, exited: Role, signaled: Bool, code: Int32, stopsPartner: Bool) -> Outcome {
        let how = signaled ? "was killed by signal \(code)" : "exited with code \(code)"
        var message = "[server] \(exited.rawValue) \(how)"
        if stopsPartner, let partner = exited.partner {
            message += "; stopping the \(partner.rawValue)"
        }
        // A server that never became ready failed to start.
        return Outcome(status: status == .running ? .stopped : .error, message: message)
    }
}
