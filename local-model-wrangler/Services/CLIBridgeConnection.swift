import Foundation
import LMWProtocol
import Network

/// One accepted `lmw` client connection: NDJSON framing, version handshake,
/// request dispatch, and lifecycle cleanup.
///
/// All state lives on the MainActor (the class is @MainActor, hence Sendable);
/// NWConnection callbacks hop in via Task. Frames are small (user text and
/// control messages — streamed output flows the other way), so MainActor
/// framing costs nothing measurable.
@MainActor
final class CLIBridgeConnection {
    private let connection: NWConnection
    private let onClose: (CLIBridgeConnection) -> Void

    private var lineBuffer = LMWLineBuffer()
    private var handshakeDone = false
    var forwarder: CLISessionForwarder?
    private(set) var closed = false
    /// Bumped on every start_session so that a delayed one can tell it has been
    /// replaced.
    var startGeneration = 0
    /// A start_session held back until the client answers `trust_request`. No
    /// session exists yet, so nothing shows up in the app's sidebar.
    var pendingTrust: (mode: SessionMode?, folder: String)?

    init(connection: NWConnection, queue: DispatchQueue, onClose: @escaping @MainActor (CLIBridgeConnection) -> Void) {
        self.connection = connection
        self.onClose = onClose

        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                Task { @MainActor in self?.close(notifyClient: false) }
            default:
                break
            }
        }
        connection.start(queue: queue)
        receiveNext()
    }

    // MARK: - Receive

    private func receiveNext() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            Task { @MainActor in
                self?.didReceive(data: data, isComplete: isComplete, error: error)
            }
        }
    }

    private func didReceive(data: Data?, isComplete: Bool, error: NWError?) {
        guard !closed else { return }
        if let data, !data.isEmpty {
            guard let lines = lineBuffer.append(data) else {
                sendError(code: "invalid_request", message: "frame too large", fatal: true)
                return
            }
            for line in lines where !line.isEmpty {
                handleFrame(line)
                if closed { return }
            }
        }
        if isComplete || error != nil {
            close(notifyClient: false)
            return
        }
        receiveNext()
    }

    private func handleFrame(_ line: Data) {
        let message: CLIClientMessage
        do {
            message = try LMWProtocol.decoder().decode(CLIClientMessage.self, from: line)
        } catch {
            sendError(code: "invalid_request", message: "undecodable frame: \(error)", fatal: true)
            return
        }
        handle(message)
    }

    // MARK: - Dispatch

    private func handle(_ message: CLIClientMessage) {
        switch message {
        case let .hello(p):
            handleHello(p)
        case let .startSession(p):
            guard requireHandshake() else { return }
            handleStartSession(p)
        case let .trustResponse(p):
            guard requireHandshake() else { return }
            handleTrustResponse(p)
        case let .userMessage(p):
            guard requireHandshake() else { return }
            handleUserMessage(p)
        case let .approvalResponse(p):
            forwarder?.resolveApproval(id: p.approvalId, approved: p.approved, message: p.message)
        case let .setMode(p):
            guard requireHandshake() else { return }
            handleSetMode(p)
        case .cancelTurn:
            handleCancelTurn()
        case .continueTurn:
            guard requireHandshake() else { return }
            handleContinueTurn()
        case .ensureProxy:
            guard requireHandshake() else { return }
            handleEnsureProxy()
        case let .ensureServer(p):
            guard requireHandshake() else { return }
            handleEnsureServer(p)
        case .bye:
            close(notifyClient: false)
        }
    }

    private func requireHandshake() -> Bool {
        if !handshakeDone {
            sendError(code: "invalid_request", message: "hello required first", fatal: true)
        }
        return handshakeDone
    }

    private func handleHello(_ p: CLIClientMessage.Hello) {
        guard p.protocolVersion == LMWProtocol.version else {
            sendError(
                code: "version_mismatch",
                message: "server speaks protocol v\(LMWProtocol.version), client sent v\(p.protocolVersion)",
                fatal: true
            )
            return
        }
        handshakeDone = true
        sendHelloOK()
    }

    private func sendHelloOK() {
        let status = ProcessManager.shared.status
        send(.helloOK(.init(
            protocolVersion: LMWProtocol.version,
            serverRunning: status == .running,
            modelName: ChatBackendEndpoint.modelIdentifier(),
            openaiBaseUrl: ChatBackendEndpoint.openAIBaseURL(),
            anthropicBaseUrl: ChatBackendEndpoint.anthropicBaseURL(),
            serverStatus: status.rawValue
        )))
    }

    /// `lmw run claude` needs an Anthropic endpoint. Start the proxy against the
    /// running backend (no model reload), then report the refreshed base URLs.
    private func handleEnsureProxy() {
        Task { @MainActor in
            let failure = await ProcessManager.shared.ensureAnthropicProxy()
            guard !closed else { return }
            if let failure {
                sendError(code: "proxy_start_failed", message: failure, fatal: false)
            } else {
                sendHelloOK()
            }
        }
    }

    private func handleEnsureServer(_ p: CLIClientMessage.EnsureServer) {
        Task { @MainActor in
            let outcome = await ProcessManager.shared.ensureServerReady(startIfStopped: p.startIfStopped)
            guard !closed else { return }
            switch outcome {
            case .ready:
                sendHelloOK()
            case let .failed(reason):
                sendError(code: "server_start_failed", message: reason, fatal: false)
            }
        }
    }

    private static var notRunningMessage: String {
        ProcessManager.shared.status == .starting
            ? "The chat LLM server is still loading the model"
            : "The chat LLM server is not running (start it from the app's menu bar)"
    }

    private func handleUserMessage(_ p: CLIClientMessage.UserMessage) {
        guard let forwarder, forwarder.session.id == p.sessionId else {
            sendError(code: "invalid_request", message: "unknown session", fatal: false)
            return
        }
        guard !ChatService.shared.isStreaming else {
            send(.busy)
            return
        }
        guard let url = ChatBackendEndpoint.activeServerURL() else {
            sendError(code: "server_not_running", message: Self.notRunningMessage, fatal: false)
            return
        }
        let session = forwarder.session
        guard !refusesTurn(for: session) else { return }
        let targets = Self.turnTargets(for: session)
        let modelName = ChatBackendEndpoint.modelIdentifier()

        // Same slash expansion the app UI applies in ChatView.sendMessage: the
        // CLI sends the raw "/cmd args" line and the body is expanded here so
        // both front-ends produce identical payloads.
        // A message with a display text is not something the user typed, so it
        // is never taken as a command.
        if p.displayText == nil,
           let (command, args) = Self.slashMatch(text: p.text, targetIDs: session.targetIDs) {
            let displayLabel = args.isEmpty ? "/\(command.slashName)" : "/\(command.slashName) \(args)"
            let allTargets = ExplorationTargetService.shared.targets
            Task { @MainActor [weak self] in
                let argSubstituted = SlashCommandService.shared.expand(command, arguments: args)
                let final = await SlashCommandService.shared.expandShellSubstitutions(
                    in: argSubstituted,
                    targets: allTargets,
                    scope: command.scope
                )
                // The expansion can take a while: the session may have been
                // replaced, or its mode or targets changed in the app.
                guard let self, !self.closed, self.forwarder === forwarder,
                      !self.refusesTurn(for: session)
                else { return }
                let turnID = ChatService.shared.send(
                    message: final,
                    displayContent: displayLabel,
                    baseURL: url,
                    modelName: modelName,
                    targets: Self.turnTargets(for: session),
                    sessionID: session.id
                )
                guard turnID != nil else {
                    self.send(.busy)
                    return
                }
                forwarder.beginTurn()
            }
            return
        }

        let turnID = ChatService.shared.send(
            message: p.text,
            displayContent: p.displayText,
            baseURL: url,
            modelName: modelName,
            targets: targets,
            sessionID: session.id
        )
        guard turnID != nil else {
            send(.busy)
            return
        }
        forwarder.beginTurn()
    }

    /// Mirrors ChatView's slashMatch: `/name args` where name resolves against
    /// the session's registered slash commands.
    private static func slashMatch(text: String, targetIDs: [UUID]) -> (SlashCommand, String)? {
        guard text.hasPrefix("/"), !text.contains("\n") else { return nil }
        let rest = String(text.dropFirst())
        let name: String
        let args: String
        if let firstSpace = rest.firstIndex(where: { $0.isWhitespace }) {
            name = String(rest[..<firstSpace])
            args = String(rest[rest.index(after: firstSpace)...])
        } else {
            name = rest
            args = ""
        }
        let candidates = SlashCommandService.shared.commands(forTargetIDs: targetIDs)
        guard let command = candidates.first(where: { $0.slashName == name }) else { return nil }
        return (command, args)
    }

    private func handleContinueTurn() {
        guard let forwarder else {
            sendError(code: "invalid_request", message: "no session", fatal: false)
            return
        }
        guard !ChatService.shared.isStreaming else {
            send(.busy)
            return
        }
        guard let url = ChatBackendEndpoint.activeServerURL() else {
            sendError(code: "server_not_running", message: Self.notRunningMessage, fatal: false)
            return
        }
        let session = forwarder.session
        guard !refusesTurn(for: session) else { return }
        let targets = Self.turnTargets(for: session)
        let turnID = ChatService.shared.continueConversation(
            baseURL: url,
            modelName: ChatBackendEndpoint.modelIdentifier(),
            targets: targets,
            sessionID: session.id
        )
        guard turnID != nil else {
            send(.busy)
            return
        }
        forwarder.beginTurn()
    }

    private func handleSetMode(_ p: CLIClientMessage.SetMode) {
        guard let forwarder else {
            sendError(code: "invalid_request", message: "no session", fatal: false)
            return
        }
        guard let mode = SessionMode(rawValue: p.mode) else {
            sendError(code: "invalid_request", message: "unknown mode: \(p.mode)", fatal: false)
            return
        }
        let session = forwarder.session
        guard !session.isLockedForSettingsChange else {
            sendError(
                code: "mode_locked",
                message: "The mode cannot be changed after the first message (use /clear to start a new session)",
                fatal: false
            )
            return
        }
        if session.folderGrant == .exploreOnly, mode >= .edit {
            sendUntrustedMode()
            return
        }
        session.mode = mode
        send(.modeChanged(.init(mode: mode.rawValue)))
    }

    private func handleCancelTurn() {
        guard let forwarder, forwarder.turnActive else { return }
        forwarder.cancelRequested = true
        ChatService.shared.cancelStreaming(sessionID: forwarder.session.id)
    }

    // MARK: - Send / close

    func send(_ message: CLIServerMessage) {
        guard !closed else { return }
        guard let data = try? LMWProtocol.encodeFrame(message) else { return }
        connection.send(content: data, completion: .contentProcessed { _ in })
    }

    func sendError(code: String, message: String, fatal: Bool) {
        let error = CLIServerMessage.error(.init(code: code, message: message, fatal: fatal))
        if fatal {
            close(finalMessage: error)
        } else {
            send(error)
        }
    }

    func close(notifyClient: Bool) {
        close(finalMessage: notifyClient ? .sessionClosed : nil)
    }

    /// Idempotent teardown. Releases any in-flight turn and suspended approval
    /// owned by this connection's session so the agent Task never waits on a
    /// terminal that is gone. `finalMessage` (sessionClosed / a fatal error) is
    /// flushed before the socket is cancelled — cancelling right after a plain
    /// send races the flush and the client sees a bare EOF.
    private func close(finalMessage: CLIServerMessage?) {
        guard !closed else { return }
        closed = true
        pendingTrust = nil
        if let forwarder {
            if forwarder.turnActive {
                ChatService.shared.cancelStreaming(sessionID: forwarder.session.id)
            }
            WriteApprovalService.shared.cancelPending(sessionID: forwarder.session.id)
            forwarder.teardown()
        }
        if let finalMessage, let data = try? LMWProtocol.encodeFrame(finalMessage) {
            connection.send(content: data, completion: .contentProcessed { [connection] _ in
                connection.cancel()
            })
        } else {
            connection.cancel()
        }
        forwarder = nil
        onClose(self)
    }
}
