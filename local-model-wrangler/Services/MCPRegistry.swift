import Foundation

/// One live connection to a single MCP server (any transport). Holds the server's
/// advertised tools after a successful handshake.
@MainActor
final class MCPConnection {
    let id: String
    let name: String
    let transport: MCPTransport

    private(set) var tools: [MCPTool] = []
    private(set) var isConnected: Bool = false
    private(set) var lastError: String?

    init(id: String, name: String, transport: MCPTransport) {
        self.id = id
        self.name = name
        self.transport = transport
    }

    func connect() async {
        do {
            try await transport.initializeSession()
            tools = try await transport.listTools()
            isConnected = true
            lastError = nil
        } catch {
            isConnected = false
            tools = []
            lastError = error.localizedDescription
        }
    }

    func callTool(name: String, arguments: [String: Any]) async throws -> String {
        try await transport.callTool(name: name, arguments: arguments)
    }

    func disconnect() {
        transport.shutdown()
        isConnected = false
        tools = []
    }

    func terminateSync(timeout: TimeInterval) {
        transport.terminateSync(timeout: timeout)
    }
}

/// Aggregates tools across all active MCP connections (the legacy local HTTP server
/// plus every enabled external MCP) and routes `tools/call` to the owning
/// connection. Replaces the former single-endpoint `MCPClient.shared`.
@MainActor
final class MCPRegistry: ObservableObject {
    static let shared = MCPRegistry()

    /// Aggregated tools under their *advertised* names (collision-resolved). This is
    /// what `ChatService` reads and exposes to the model.
    @Published private(set) var tools: [MCPTool] = []
    @Published private(set) var isInitialized: Bool = false
    @Published var lastError: String?

    private var connections: [String: MCPConnection] = [:]
    /// advertised tool name -> owning connection + the server's original tool name.
    private var routes: [String: (connectionID: String, originalName: String)] = [:]

    private let externalService = ExternalMCPService.shared

    /// Legacy single local HTTP MCP endpoint, kept so existing setups keep working.
    private static let localHTTPID = "__local_http__"
    private let localHTTPEndpoint = URL(string: "http://127.0.0.1:9000/mcp")!

    // MARK: - Setup

    /// Connect every desired server (legacy local + enabled external) that isn't
    /// already connected, then rebuild the aggregated tool list.
    ///
    /// NOTE (prompt-cache): callers gate this behind `!isInitialized` so the tool
    /// set is resolved ONCE and frozen for the session. Connecting more servers mid
    /// session would grow `tools[]` and break llama.cpp's prefix cache.
    func setup() async {
        let specs = desiredConnections()
        let desiredIDs = Set(specs.map(\.id))

        // Drop connections no longer desired (server disabled/removed).
        for (id, conn) in connections where !desiredIDs.contains(id) {
            conn.disconnect()
            connections.removeValue(forKey: id)
        }

        // Connect any missing.
        for spec in specs {
            if connections[spec.id]?.isConnected == true { continue }
            let conn = MCPConnection(id: spec.id, name: spec.name, transport: makeTransport(spec.kind))
            await conn.connect()
            connections[spec.id] = conn
        }

        rebuildAggregate()
        isInitialized = true
    }

    /// Marks the registry dirty so the next `setup()` re-resolves connections. Call
    /// this when the user changes external MCP config; takes effect on the next chat
    /// turn (intentionally not mid-stream, to protect the prompt cache).
    func markDirty() {
        isInitialized = false
    }

    private enum ConnectionKind {
        case localHTTP
        case external(ExternalMCPServer)
    }

    private func desiredConnections() -> [(id: String, name: String, kind: ConnectionKind)] {
        var result: [(String, String, ConnectionKind)] = [
            (Self.localHTTPID, "Local MCP (9000)", .localHTTP)
        ]
        for server in externalService.enabledServers {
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
                let url = URL(string: server.url) ?? URL(string: "http://127.0.0.1")!
                switch server.authMode {
                case .oauth:
                    return HTTPMCPTransport(
                        endpoint: url,
                        authProvider: OAuthMCPAuthProvider(serverID: server.id)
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
    func openAIToolDefinitions() -> [[String: Any]] {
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

    func callTool(name: String, arguments: [String: Any]) async throws -> String {
        guard let route = routes[name], let conn = connections[route.connectionID] else {
            throw MCPError.rpcError(code: -1, message: "ツール '\(name)' を提供する MCP 接続が見つかりません")
        }
        let result = try await conn.callTool(name: route.originalName, arguments: arguments)
        return Self.truncateResult(result)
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
    func isConnected(_ serverID: String) -> Bool {
        connections[serverID]?.isConnected ?? false
    }

    func toolCount(_ serverID: String) -> Int {
        connections[serverID]?.tools.count ?? 0
    }

    func error(_ serverID: String) -> String? {
        connections[serverID]?.lastError
    }

    // MARK: - Lifecycle

    /// Synchronous teardown of all stdio child processes at app termination.
    func shutdownAllSync(timeout: TimeInterval) {
        let conns = Array(connections.values)
        guard !conns.isEmpty else { return }
        let per = max(timeout / Double(conns.count), 0.2)
        for conn in conns {
            conn.terminateSync(timeout: per)
        }
        connections.removeAll()
    }
}
