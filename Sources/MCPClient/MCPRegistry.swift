import Foundation
import Model
import ToolDomain

/// One live connection to a single MCP server (any transport). Holds the server's
/// advertised tools after a successful handshake.
@MainActor
public final class MCPConnection {
    public let id: String
    public let name: String
    public let transport: any MCPTransport

    public private(set) var tools: [MCPTool] = []
    public private(set) var isConnected: Bool = false
    public private(set) var lastError: String?

    public init(id: String, name: String, transport: any MCPTransport) {
        self.id = id
        self.name = name
        self.transport = transport
    }

    public func connect() async {
        do {
            try await transport.initializeSession()
            tools = try await transport.listTools()
            isConnected = true
            lastError = nil
        } catch {
            isConnected = false
            tools = []
            lastError = error.localizedDescription
            // A partially-started transport (e.g. a stdio child whose tools/list
            // failed) would otherwise leak its process.
            transport.shutdown()
        }
    }

    public func callTool(name: String, arguments: [String: Any]) async throws -> String {
        try await transport.callTool(name: name, arguments: arguments)
    }

    public func disconnect() {
        transport.shutdown()
        isConnected = false
        tools = []
    }

    public func terminateSync(timeout: TimeInterval) {
        transport.terminateSync(timeout: timeout)
    }
}

/// Aggregates tools across all active MCP connections (the legacy local HTTP server
/// plus every enabled external MCP) and routes `tools/call` to the owning
/// connection. Replaces the former single-endpoint `MCPClient.shared`.
@MainActor
public final class MCPRegistry: ObservableObject {
    public static var shared: MCPRegistry {
        get {
            if let instance = _shared { return instance }
            let instance = MCPRegistry()
            _shared = instance
            return instance
        }
        set {
            _shared = newValue
        }
    }

    private static var _shared: MCPRegistry?

    /// Aggregated tools under their *advertised* names (collision-resolved). This is
    /// what `ChatService` reads and exposes to the model.
    @Published public private(set) var tools: [MCPTool] = []
    @Published public private(set) var isInitialized: Bool = false
    @Published public var lastError: String?

    private var connections: [String: MCPConnection] = [:]
    /// Serialized config each connection was built from, so `setup()` can detect
    /// edits to an existing server id and rebuild its transport.
    private var fingerprints: [String: String] = [:]
    /// Bumped by `markDirty()`. `setup()` suspends on `connect()`, and the main
    /// actor re-enters during that await — a config change landing there must not
    /// be clobbered when the stale setup resumes and writes its results back.
    private var dirtyGeneration = 0
    /// Coalesces concurrent `setup()` callers onto one run so two turns can't
    /// interleave and double-spawn transports for the same server.
    private var setupTask: Task<Void, Never>?
    /// advertised tool name -> owning connection + the server's original tool name.
    private var routes: [String: (connectionID: String, originalName: String)] = [:]

    private let enabledServersProvider: @MainActor () -> [ExternalMCPServer]
    private let authGenerationProvider: @MainActor (_ serverID: String) -> Int

    public init(
        enabledServersProvider: (@MainActor () -> [ExternalMCPServer])? = nil,
        authGenerationProvider: (@MainActor (_ serverID: String) -> Int)? = nil
    ) {
        self.enabledServersProvider = enabledServersProvider ?? { ExternalMCPService.shared.enabledServers }
        self.authGenerationProvider = authGenerationProvider ?? { MCPOAuthService.shared.authGeneration($0) }
        MCPOAuthService.shared.onDirty = { [weak self] in
            self?.markDirty()
        }
    }

    /// Legacy single local HTTP MCP endpoint, kept so existing setups keep working.
    /// Exposed so external-server validation can reject this reserved id.
    public static let localHTTPID = "__local_http__"
    private let localHTTPEndpoint = URL(string: "http://127.0.0.1:9000/mcp")!

    // MARK: - Setup

    /// Connect every desired server (legacy local + enabled external) that isn't
    /// already connected, then rebuild the aggregated tool list.
    ///
    /// NOTE (prompt-cache): callers gate this behind `!isInitialized` so the tool
    /// set is resolved ONCE and frozen for the session. Connecting more servers mid
    /// session would grow `tools[]` and break llama.cpp's prefix cache.
    public func setup() async {
        if let inflight = setupTask {
            await inflight.value
            return
        }
        let task = Task { await performSetup() }
        setupTask = task
        await task.value
        setupTask = nil
    }

    private func performSetup() async {
        let generation = dirtyGeneration
        let specs = desiredConnections()
        let desiredIDs = Set(specs.map(\.id))

        // Drop connections no longer desired (server disabled/removed).
        for (id, conn) in connections where !desiredIDs.contains(id) {
            conn.disconnect()
            connections.removeValue(forKey: id)
            fingerprints.removeValue(forKey: id)
        }

        // Connect any missing, and rebuild any whose config changed since it was
        // built — `isConnected` alone would keep serving the stale transport after
        // the user edits URL / headers / command for the same id.
        for spec in specs {
            let fingerprint = fingerprint(of: spec.kind)
            if let existing = connections[spec.id], existing.isConnected,
               fingerprints[spec.id] == fingerprint {
                continue
            }
            connections[spec.id]?.disconnect()
            let conn = MCPConnection(id: spec.id, name: spec.name, transport: makeTransport(spec.kind))
            await conn.connect()
            // The config changed while we were connecting (markDirty /
            // removeConnection ran during the await). Registering this
            // connection would resurrect a possibly deleted server, and
            // finishing up would clobber the dirty flag — abandon, and let the
            // next turn's setup() rebuild from the fresh config.
            guard generation == dirtyGeneration else {
                conn.disconnect()
                return
            }
            connections[spec.id] = conn
            fingerprints[spec.id] = fingerprint
        }

        rebuildAggregate()
        isInitialized = true
    }

    /// Marks the registry dirty so the next `setup()` re-resolves connections. Call
    /// this when the user changes external MCP config; takes effect on the next chat
    /// turn (intentionally not mid-stream, to protect the prompt cache).
    public func markDirty() {
        isInitialized = false
        dirtyGeneration += 1
    }

    /// Immediately tear down one connection when its server is deleted or
    /// disabled — a stdio child must not keep running until the next command
    /// chat happens to call `setup()`. Leaves the published `tools` untouched
    /// (an in-flight turn's call just fails route lookup); the aggregate is
    /// rebuilt on the next turn via `markDirty()`.
    public func removeConnection(_ serverID: String) {
        markDirty()
        guard let conn = connections.removeValue(forKey: serverID) else { return }
        conn.disconnect()
        fingerprints.removeValue(forKey: serverID)
    }

    private enum ConnectionKind {
        case localHTTP
        case external(ExternalMCPServer)
    }

    private func fingerprint(of kind: ConnectionKind) -> String {
        switch kind {
        case .localHTTP:
            return "localHTTP"
        case let .external(server):
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            guard let data = try? encoder.encode(server) else { return server.id }
            var fingerprint = String(decoding: data, as: UTF8.self)
            if server.authMode == .oauth {
                // Fold in the auth generation so signOut / re-auth rebuilds the
                // transport — an `Mcp-Session-Id` must not outlive the credentials
                // it was established with.
                fingerprint += "#auth-gen:\(authGenerationProvider(server.id))"
            }
            return fingerprint
        }
    }

    private func desiredConnections() -> [(id: String, name: String, kind: ConnectionKind)] {
        var result: [(String, String, ConnectionKind)] = [
            (Self.localHTTPID, "Local MCP (9000)", .localHTTP)
        ]
        for server in enabledServersProvider() {
            result.append((server.id, server.name, .external(server)))
        }
        return result
    }

    private func makeTransport(_ kind: ConnectionKind) -> MCPTransport {
        switch kind {
        case .localHTTP:
            return HTTPMCPTransport(endpoint: localHTTPEndpoint)
        case let .external(server):
            switch server.transportKind {
            case .http:
                // A malformed URL must surface as a connection error — falling back
                // to a default endpoint would silently dial some other local service.
                guard let url = URL(string: server.url),
                      let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https"
                else {
                    return FailingMCPTransport(error: .invalidServerURL(server.url))
                }
                switch server.authMode {
                case .oauth:
                    return HTTPMCPTransport(
                        endpoint: url,
                        authProvider: OAuthMCPAuthProvider(server: server)
                    )
                case .staticHeaders:
                    return HTTPMCPTransport(endpoint: url, extraHeaders: server.headers)
                case .none:
                    return HTTPMCPTransport(endpoint: url)
                }
            case .stdio:
                return StdioMCPTransport(command: server.command, args: server.args, env: server.env, cwd: server.cwd)
            }
        }
    }

    // MARK: - Aggregation

    private func rebuildAggregate() {
        routes.removeAll()
        var aggregated: [MCPTool] = []

        // Deterministic connection order so the advertised tool list (and thus the
        // serialized `tools[]` bytes) is stable across reconnects.
        for connID in connections.keys.sorted() {
            guard let conn = connections[connID], conn.isConnected else { continue }
            for tool in conn.tools.sorted(by: { $0.name < $1.name }) {
                let advertisedName = uniqueName(for: tool.name, connection: conn)
                routes[advertisedName] = (connID, tool.name)
                aggregated.append(MCPTool(
                    name: advertisedName,
                    description: tool.description,
                    inputSchema: tool.inputSchema
                ))
            }
        }
        tools = aggregated
    }

    /// Resolve a collision-free advertised name. On a clash, prefix with a sanitized
    /// server name, then fall back to the connection id.
    private func uniqueName(for original: String, connection conn: MCPConnection) -> String {
        if routes[original] == nil { return original }
        let prefixed = Self.sanitize(conn.name) + "__" + original
        if routes[prefixed] == nil { return prefixed }
        return Self.sanitize(conn.id) + "__" + original
    }

    private static func sanitize(_ value: String) -> String {
        let allowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-")
        let mapped = value.map { allowed.contains($0) ? $0 : "_" }
        return String(mapped)
    }

    // MARK: - Tool calls

    /// OpenAI-compatible tool definitions for all aggregated MCP tools (advertised
    /// names). Callers may re-sort; names are already collision-free.
    public func openAIToolDefinitions() -> [[String: Any]] {
        tools.map { tool in
            var function: [String: Any] = ["name": tool.name]
            if let description = tool.description {
                function["description"] = description
            }
            function["parameters"] = tool.inputSchema.isEmpty
                ? ["type": "object", "properties": [:] as [String: Any]]
                : tool.inputSchema
            return ["type": "function", "function": function]
        }
    }

    public func callTool(name: String, arguments: [String: Any]) async throws -> String {
        guard let route = routes[name], let conn = connections[route.connectionID] else {
            throw MCPError.noConnection(toolName: name)
        }
        do {
            let result = try await conn.callTool(name: route.originalName, arguments: arguments)
            return Self.truncateResult(result)
        } catch let MCPError.rpcError(code, message) {
            // `isError` tool results arrive as rpcError and flow into the
            // conversation just like success output, so cap them the same way.
            throw MCPError.rpcError(code: code, message: Self.truncateResult(message))
        }
    }

    /// Cap MCP tool output the same way builtin tools do (16KB), so a chatty
    /// external server can't blow up `tool_result_bytes_total` and tank TTFT in
    /// long sessions. External MCPs are of unknown origin and can't be trusted to
    /// self-limit, so the clamp lives at this boundary.
    private static let maxResultChars = 16 * 1024

    private static func truncateResult(_ text: String) -> String {
        guard text.count > maxResultChars else { return text }
        let head = String(text.prefix(maxResultChars))
        return head + "\n... (MCP output truncated at \(maxResultChars) chars; "
            + "request a narrower scope or fewer items from this tool)"
    }

    // MARK: - Status (for UI)

    /// Connection state for an external server id: nil if not yet attempted.
    public func isConnected(_ serverID: String) -> Bool {
        connections[serverID]?.isConnected ?? false
    }

    public func toolCount(_ serverID: String) -> Int {
        connections[serverID]?.tools.count ?? 0
    }

    public func error(_ serverID: String) -> String? {
        connections[serverID]?.lastError
    }

    // MARK: - Lifecycle

    /// Synchronous teardown of all stdio child processes at app termination.
    public func shutdownAllSync(timeout: TimeInterval) {
        let conns = Array(connections.values)
        guard !conns.isEmpty else { return }
        let per = max(timeout / Double(conns.count), 0.2)
        for conn in conns {
            conn.terminateSync(timeout: per)
        }
        connections.removeAll()
    }
}
