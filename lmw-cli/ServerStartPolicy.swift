/// What `lmw` does about the chat server, given the app's `hello_ok`.
enum ServerStartPolicy: Equatable {
    case proceed
    /// The server is up or loading: wait until it is ready, without asking.
    case wait
    case ask
    case start
    /// A start was requested from an app that cannot do it.
    case unsupported
    case leaveStopped

    /// `canAsk`: someone at a terminal can answer. `serverStatus` is nil for an
    /// app that predates `ensure_server`.
    static func action(serverRunning: Bool, serverStatus: String?, startRequested: Bool, canAsk: Bool) -> Self {
        guard let serverStatus else {
            if serverRunning { return .proceed }
            return startRequested ? .unsupported : .leaveStopped
        }
        // In MLX proxy mode `running` can come before the model has loaded.
        if serverRunning { return startRequested || canAsk ? .wait : .proceed }
        if serverStatus == "starting" {
            return startRequested || canAsk ? .wait : .leaveStopped
        }
        if startRequested { return .start }
        return canAsk ? .ask : .leaveStopped
    }
}
