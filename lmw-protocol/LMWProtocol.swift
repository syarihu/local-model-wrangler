import Foundation

/// Wire protocol between the `lmw` CLI and the Mac app's CLI bridge.
///
/// Transport: Unix domain socket at `LMWProtocol.socketURL` carrying
/// newline-delimited JSON (one message per line). The socket lives under the
/// user's home directory with 0600 permissions, so possession of the path is
/// same-user authentication.
///
/// Versioning: v1 requires strict equality. The client sends `hello` first;
/// the server replies `hello_ok` or a fatal `error` and closes.
public enum LMWProtocol {
    public static let version = 1

    /// Fixed socket location, independent of the app's configurable
    /// `baseDirectory` so the CLI can find it without reading app settings.
    public static var socketURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local-model-wrangler/cli.sock")
    }

    /// `.sortedKeys` is a project-wide rule (stable bytes for identical
    /// logical content); harmless here and consistent everywhere.
    public static func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        e.keyEncodingStrategy = .convertToSnakeCase
        return e
    }

    public static func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return d
    }

    public static func encodeFrame(_ message: some Encodable) throws -> Data {
        var data = try encoder().encode(message)
        data.append(0x0A) // "\n"
        return data
    }
}

// MARK: - Client → Server

public enum CLIClientMessage: Codable, Sendable {
    case hello(Hello)
    case startSession(StartSession)
    case userMessage(UserMessage)
    case approvalResponse(ApprovalResponse)
    case setMode(SetMode)
    case cancelTurn
    case continueTurn
    case trustResponse(TrustResponse)
    /// Ask the app to bring up the Anthropic-compatible proxy against the
    /// running backend (for `lmw run claude`) without a model reload. The app
    /// replies with a fresh `hello_ok` carrying the now-live `anthropicBaseURL`,
    /// or a non-fatal `proxy_start_failed` error.
    case ensureProxy
    /// Wait for the chat server, starting it first if asked to. The app replies
    /// like `ensureProxy`: a fresh `hello_ok`, or a non-fatal
    /// `server_start_failed` error. Only send it when `hello_ok` carried
    /// `serverStatus`: older apps drop the connection on unknown frames.
    case ensureServer(EnsureServer)
    case bye

    public struct Hello: Codable, Sendable {
        public var protocolVersion: Int
        public var cwd: String
        public var pid: Int32

        public init(protocolVersion: Int, cwd: String, pid: Int32) {
            self.protocolVersion = protocolVersion
            self.cwd = cwd
            self.pid = pid
        }
    }

    public struct StartSession: Codable, Sendable {
        /// `SessionMode` raw value (`explore` / `edit` / `command` /
        /// `auto_command`). nil = the app's default mode.
        public var mode: String?
        public var cwd: String
        /// How an unregistered `cwd` may be trusted: `ask` / `allow` /
        /// `allow_once` / `explore_only`. nil from clients that predate this,
        /// which get no folder target.
        public var trust: String?

        public init(mode: String?, cwd: String, trust: String? = nil) {
            self.mode = mode
            self.cwd = cwd
            self.trust = trust
        }
    }

    public struct EnsureServer: Codable, Sendable {
        /// False only waits for a server that is already on its way up.
        public var startIfStopped: Bool

        public init(startIfStopped: Bool) {
            self.startIfStopped = startIfStopped
        }
    }

    /// Answer to `trust_request`.
    public struct TrustResponse: Codable, Sendable {
        public var trusted: Bool

        public init(trusted: Bool) {
            self.trusted = trusted
        }
    }

    public struct UserMessage: Codable, Sendable {
        public var sessionId: UUID
        public var text: String
        /// What the app shows instead of `text`. Apps that predate it ignore it.
        public var displayText: String?

        public init(sessionId: UUID, text: String, displayText: String? = nil) {
            self.sessionId = sessionId
            self.text = text
            self.displayText = displayText
        }
    }

    public struct ApprovalResponse: Codable, Sendable {
        public var approvalId: UUID
        public var approved: Bool
        public var message: String?

        public init(approvalId: UUID, approved: Bool, message: String?) {
            self.approvalId = approvalId
            self.approved = approved
            self.message = message
        }
    }

    public struct SetMode: Codable, Sendable {
        public var mode: String

        public init(mode: String) {
            self.mode = mode
        }
    }

    private enum CodingKeys: String, CodingKey {
        case v, type, payload
    }

    private enum Kind: String, Codable {
        case hello
        case startSession = "start_session"
        case userMessage = "user_message"
        case approvalResponse = "approval_response"
        case setMode = "set_mode"
        case cancelTurn = "cancel_turn"
        case continueTurn = "continue_turn"
        case trustResponse = "trust_response"
        case ensureProxy = "ensure_proxy"
        case ensureServer = "ensure_server"
        case bye
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(Kind.self, forKey: .type) {
        case .hello: self = try .hello(c.decode(Hello.self, forKey: .payload))
        case .startSession: self = try .startSession(c.decode(StartSession.self, forKey: .payload))
        case .userMessage: self = try .userMessage(c.decode(UserMessage.self, forKey: .payload))
        case .approvalResponse: self = try .approvalResponse(c.decode(ApprovalResponse.self, forKey: .payload))
        case .setMode: self = try .setMode(c.decode(SetMode.self, forKey: .payload))
        case .cancelTurn: self = .cancelTurn
        case .continueTurn: self = .continueTurn
        case .trustResponse: self = try .trustResponse(c.decode(TrustResponse.self, forKey: .payload))
        case .ensureProxy: self = .ensureProxy
        case .ensureServer: self = try .ensureServer(c.decode(EnsureServer.self, forKey: .payload))
        case .bye: self = .bye
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(LMWProtocol.version, forKey: .v)
        switch self {
        case let .hello(p):
            try c.encode(Kind.hello, forKey: .type)
            try c.encode(p, forKey: .payload)
        case let .startSession(p):
            try c.encode(Kind.startSession, forKey: .type)
            try c.encode(p, forKey: .payload)
        case let .userMessage(p):
            try c.encode(Kind.userMessage, forKey: .type)
            try c.encode(p, forKey: .payload)
        case let .approvalResponse(p):
            try c.encode(Kind.approvalResponse, forKey: .type)
            try c.encode(p, forKey: .payload)
        case let .setMode(p):
            try c.encode(Kind.setMode, forKey: .type)
            try c.encode(p, forKey: .payload)
        case .cancelTurn:
            try c.encode(Kind.cancelTurn, forKey: .type)
        case .continueTurn:
            try c.encode(Kind.continueTurn, forKey: .type)
        case let .trustResponse(response):
            try c.encode(Kind.trustResponse, forKey: .type)
            try c.encode(response, forKey: .payload)
        case .ensureProxy:
            try c.encode(Kind.ensureProxy, forKey: .type)
        case let .ensureServer(p):
            try c.encode(Kind.ensureServer, forKey: .type)
            try c.encode(p, forKey: .payload)
        case .bye:
            try c.encode(Kind.bye, forKey: .type)
        }
    }
}

// MARK: - Server → Client

public enum CLIServerMessage: Codable, Sendable {
    case helloOK(HelloOK)
    case sessionStarted(SessionStarted)
    /// Asks whether the folder may be used; `session_started` follows the
    /// answer. Only sent to a client that said `trust: ask`.
    case trustRequest(TrustRequest)
    case turnStarted
    case textDelta(TextDelta)
    case assistantDone(AssistantDone)
    case toolCallStarted(ToolCallStarted)
    case toolCallFinished(ToolCallFinished)
    case approvalRequest(ApprovalRequest)
    case approvalResolved(ApprovalResolved)
    case turnDone(TurnDone)
    case modeChanged(ModeChanged)
    case busy
    case sessionClosed
    case error(ServerError)

    public struct HelloOK: Codable, Sendable {
        public var protocolVersion: Int
        /// Whether the chat LLM server (llama-server etc.) is currently running.
        public var serverRunning: Bool
        public var modelName: String
        /// OpenAI-compatible base URL (`.../v1`) when the chat server is up,
        /// for agents that speak OpenAI (Codex etc.). nil when not running.
        /// Optional on the wire so older clients/servers stay compatible.
        ///
        /// Spelled `Url`, not `URL`, on purpose: with `.convertToSnakeCase` /
        /// `.convertFromSnakeCase`, a `URL` acronym does not round-trip
        /// (`openaiBaseURL` → `openai_base_url` → `openaiBaseUrl`), so the
        /// decoded value silently goes nil. `Url` is symmetric.
        public var openaiBaseUrl: String?
        /// Anthropic-compatible base URL when the Anthropic proxy is up, for
        /// agents that speak Anthropic (Claude Code). nil when the proxy is
        /// not running. Optional on the wire for compatibility. See the note on
        /// `openaiBaseUrl` for why this is `Url`, not `URL`.
        public var anthropicBaseUrl: String?
        /// `stopped` / `starting` / `running` / `error`. nil from apps that
        /// predate `ensure_server`.
        public var serverStatus: String?

        public init(
            protocolVersion: Int,
            serverRunning: Bool,
            modelName: String,
            openaiBaseUrl: String? = nil,
            anthropicBaseUrl: String? = nil,
            serverStatus: String? = nil
        ) {
            self.protocolVersion = protocolVersion
            self.serverRunning = serverRunning
            self.modelName = modelName
            self.openaiBaseUrl = openaiBaseUrl
            self.anthropicBaseUrl = anthropicBaseUrl
            self.serverStatus = serverStatus
        }
    }

    public struct SlashCommandInfo: Codable, Sendable {
        /// Command name without the leading slash (may be namespaced, e.g.
        /// `project:deploy`).
        public var name: String
        public var argumentHint: String?
        public var description: String?
        /// `global` / `project`
        public var scope: String

        public init(name: String, argumentHint: String?, description: String?, scope: String) {
            self.name = name
            self.argumentHint = argumentHint
            self.description = description
            self.scope = scope
        }
    }

    public struct TextDelta: Codable, Sendable {
        public var messageId: UUID
        public var text: String

        public init(messageId: UUID, text: String) {
            self.messageId = messageId
            self.text = text
        }
    }

    public struct AssistantDone: Codable, Sendable {
        public var messageId: UUID

        public init(messageId: UUID) {
            self.messageId = messageId
        }
    }

    public struct ToolCallStarted: Codable, Sendable {
        public var callId: String
        public var name: String
        /// Raw JSON arguments string as issued by the LLM.
        public var arguments: String

        public init(callId: String, name: String, arguments: String) {
            self.callId = callId
            self.name = name
            self.arguments = arguments
        }
    }

    public struct ToolCallFinished: Codable, Sendable {
        public var callId: String
        public var name: String
        public var isError: Bool
        public var resultPreview: String
        public var resultBytes: Int

        public init(callId: String, name: String, isError: Bool, resultPreview: String, resultBytes: Int) {
            self.callId = callId
            self.name = name
            self.isError = isError
            self.resultPreview = resultPreview
            self.resultBytes = resultBytes
        }
    }

    public struct ApprovalRequest: Codable, Sendable {
        public var approvalId: UUID
        public var toolName: String
        public var title: String
        public var summary: String
        public var detail: String
        /// The exact command line that will run on approval. Shown verbatim so
        /// the user reviews the real invocation, not a paraphrase.
        public var resolvedCommand: String

        public init(
            approvalId: UUID,
            toolName: String,
            title: String,
            summary: String,
            detail: String,
            resolvedCommand: String
        ) {
            self.approvalId = approvalId
            self.toolName = toolName
            self.title = title
            self.summary = summary
            self.detail = detail
            self.resolvedCommand = resolvedCommand
        }
    }

    /// Sent when a forwarded approval was settled by something other than this
    /// client (answered in the app UI, turn cancelled, …). The CLI dismisses
    /// its prompt.
    public struct ApprovalResolved: Codable, Sendable {
        public var approvalId: UUID

        public init(approvalId: UUID) {
            self.approvalId = approvalId
        }
    }

    public struct TurnDone: Codable, Sendable {
        /// `completed` / `error` / `cancelled`
        public var reason: String
        /// True when the turn hit the tool-round limit and can be resumed with
        /// `continue_turn`.
        public var pendingContinuation: Bool
        public var elapsedMs: Int?
        /// Best-effort estimate of tokens currently in context. Optional for
        /// wire compatibility / when the backend hasn't reported usage.
        public var contextUsed: Int?
        /// Model context window (n_ctx). nil if unknown.
        public var contextMax: Int?
        /// Output throughput for this turn (tokens/sec). nil if too short.
        public var tokensPerSecond: Double?

        public init(
            reason: String,
            pendingContinuation: Bool,
            elapsedMs: Int?,
            contextUsed: Int? = nil,
            contextMax: Int? = nil,
            tokensPerSecond: Double? = nil
        ) {
            self.reason = reason
            self.pendingContinuation = pendingContinuation
            self.elapsedMs = elapsedMs
            self.contextUsed = contextUsed
            self.contextMax = contextMax
            self.tokensPerSecond = tokensPerSecond
        }
    }

    public struct ModeChanged: Codable, Sendable {
        public var mode: String

        public init(mode: String) {
            self.mode = mode
        }
    }

    public struct ServerError: Codable, Sendable {
        /// Stable machine-readable code: `version_mismatch` /
        /// `server_not_running` / `invalid_request` / `mode_locked` /
        /// `untrusted_folder` / `server_start_failed` / `internal`.
        public var code: String
        public var message: String
        public var fatal: Bool

        public init(code: String, message: String, fatal: Bool) {
            self.code = code
            self.message = message
            self.fatal = fatal
        }
    }

    private enum CodingKeys: String, CodingKey {
        case v, type, payload
    }

    private enum Kind: String, Codable {
        case helloOK = "hello_ok"
        case sessionStarted = "session_started"
        case trustRequest = "trust_request"
        case turnStarted = "turn_started"
        case textDelta = "text_delta"
        case assistantDone = "assistant_done"
        case toolCallStarted = "tool_call_started"
        case toolCallFinished = "tool_call_finished"
        case approvalRequest = "approval_request"
        case approvalResolved = "approval_resolved"
        case turnDone = "turn_done"
        case modeChanged = "mode_changed"
        case busy
        case sessionClosed = "session_closed"
        case error
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(Kind.self, forKey: .type) {
        case .helloOK: self = try .helloOK(c.decode(HelloOK.self, forKey: .payload))
        case .sessionStarted: self = try .sessionStarted(c.decode(SessionStarted.self, forKey: .payload))
        case .trustRequest: self = try .trustRequest(c.decode(TrustRequest.self, forKey: .payload))
        case .turnStarted: self = .turnStarted
        case .textDelta: self = try .textDelta(c.decode(TextDelta.self, forKey: .payload))
        case .assistantDone: self = try .assistantDone(c.decode(AssistantDone.self, forKey: .payload))
        case .toolCallStarted: self = try .toolCallStarted(c.decode(ToolCallStarted.self, forKey: .payload))
        case .toolCallFinished: self = try .toolCallFinished(c.decode(ToolCallFinished.self, forKey: .payload))
        case .approvalRequest: self = try .approvalRequest(c.decode(ApprovalRequest.self, forKey: .payload))
        case .approvalResolved: self = try .approvalResolved(c.decode(ApprovalResolved.self, forKey: .payload))
        case .turnDone: self = try .turnDone(c.decode(TurnDone.self, forKey: .payload))
        case .modeChanged: self = try .modeChanged(c.decode(ModeChanged.self, forKey: .payload))
        case .busy: self = .busy
        case .sessionClosed: self = .sessionClosed
        case .error: self = try .error(c.decode(ServerError.self, forKey: .payload))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(LMWProtocol.version, forKey: .v)
        switch self {
        case let .helloOK(p):
            try c.encode(Kind.helloOK, forKey: .type)
            try c.encode(p, forKey: .payload)
        case let .sessionStarted(p):
            try c.encode(Kind.sessionStarted, forKey: .type)
            try c.encode(p, forKey: .payload)
        case let .trustRequest(request):
            try c.encode(Kind.trustRequest, forKey: .type)
            try c.encode(request, forKey: .payload)
        case .turnStarted:
            try c.encode(Kind.turnStarted, forKey: .type)
        case let .textDelta(p):
            try c.encode(Kind.textDelta, forKey: .type)
            try c.encode(p, forKey: .payload)
        case let .assistantDone(p):
            try c.encode(Kind.assistantDone, forKey: .type)
            try c.encode(p, forKey: .payload)
        case let .toolCallStarted(p):
            try c.encode(Kind.toolCallStarted, forKey: .type)
            try c.encode(p, forKey: .payload)
        case let .toolCallFinished(p):
            try c.encode(Kind.toolCallFinished, forKey: .type)
            try c.encode(p, forKey: .payload)
        case let .approvalRequest(p):
            try c.encode(Kind.approvalRequest, forKey: .type)
            try c.encode(p, forKey: .payload)
        case let .approvalResolved(p):
            try c.encode(Kind.approvalResolved, forKey: .type)
            try c.encode(p, forKey: .payload)
        case let .turnDone(p):
            try c.encode(Kind.turnDone, forKey: .type)
            try c.encode(p, forKey: .payload)
        case let .modeChanged(p):
            try c.encode(Kind.modeChanged, forKey: .type)
            try c.encode(p, forKey: .payload)
        case .busy:
            try c.encode(Kind.busy, forKey: .type)
        case .sessionClosed:
            try c.encode(Kind.sessionClosed, forKey: .type)
        case let .error(p):
            try c.encode(Kind.error, forKey: .type)
            try c.encode(p, forKey: .payload)
        }
    }
}

public extension CLIServerMessage {
    struct SessionStarted: Codable, Sendable {
        public var sessionId: UUID
        public var mode: String
        /// Display names of the session's targets: the registered one matched
        /// from the CLI's cwd, or else the folder itself. Empty = chat works,
        /// repo tools are not exposed to the LLM.
        public var targets: [String]
        /// Slash commands defined in the app (global + project scope for the
        /// matched targets). The client merges these into its suggestion list
        /// and sends an invocation as a plain user_message — the bridge
        /// expands it server-side. Optional for wire compatibility.
        public var slashCommands: [SlashCommandInfo]?
        /// Why there is no target (`too_broad` / `declined` /
        /// `declined_not_saved`) or a limited one (`explore_only` /
        /// `trusted_not_saved`). `*_not_saved`: the answer holds for this
        /// session only because it could not be saved.
        public var targetNote: String?

        public init(
            sessionId: UUID,
            mode: String,
            targets: [String],
            slashCommands: [SlashCommandInfo]?,
            targetNote: String? = nil
        ) {
            self.sessionId = sessionId
            self.mode = mode
            self.targets = targets
            self.slashCommands = slashCommands
            self.targetNote = targetNote
        }
    }

    struct TrustRequest: Codable, Sendable {
        public var path: String

        public init(path: String) {
            self.path = path
        }
    }
}

// MARK: - Framing

/// Accumulates raw socket bytes and yields complete newline-terminated frames.
/// Confine each instance to one serial queue (the NWConnection callback queue).
public struct LMWLineBuffer: Sendable {
    private var buffer = Data()
    /// Defensive cap: a frame larger than this means a confused or hostile
    /// peer; the connection should be dropped rather than buffering forever.
    public static let maxFrameBytes = 4 * 1024 * 1024

    public init() {}

    /// Appends `data` and returns all complete lines (without the trailing
    /// newline). Returns nil when the frame-size cap is exceeded.
    public mutating func append(_ data: Data) -> [Data]? {
        buffer.append(data)
        guard buffer.count <= Self.maxFrameBytes else { return nil }
        var lines: [Data] = []
        while let nl = buffer.firstIndex(of: 0x0A) {
            lines.append(buffer.subdata(in: buffer.startIndex ..< nl))
            buffer.removeSubrange(buffer.startIndex ... nl)
        }
        return lines
    }
}
