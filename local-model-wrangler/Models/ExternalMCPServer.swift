import Foundation

/// Transport kind for an externally-registered MCP server (one the app does NOT
/// clone/build from a git repo). Either a remote/local HTTP(streamable) endpoint
/// or a locally-spawned stdio process (npx / uvx style).
enum ExternalMCPTransportKind: String, Codable, CaseIterable {
    case http
    case stdio

    var displayName: String {
        switch self {
        case .http: return "HTTP / SSE"
        case .stdio: return "stdio (コマンド)"
        }
    }
}

/// An external MCP server registered by the user. Flat (non-nested) on purpose so
/// it round-trips cleanly through Yams and maps 1:1 onto the edit form fields.
struct ExternalMCPServer: Codable, Identifiable, Equatable {
    var id: String
    var name: String
    var enabled: Bool
    var transportKind: ExternalMCPTransportKind

    // HTTP transport
    var url: String
    var headers: [String: String]

    // stdio transport
    var command: String
    var args: [String]
    var env: [String: String]
    var cwd: String?

    init(
        id: String,
        name: String,
        enabled: Bool = true,
        transportKind: ExternalMCPTransportKind = .stdio,
        url: String = "",
        headers: [String: String] = [:],
        command: String = "",
        args: [String] = [],
        env: [String: String] = [:],
        cwd: String? = nil
    ) {
        self.id = id
        self.name = name
        self.enabled = enabled
        self.transportKind = transportKind
        self.url = url
        self.headers = headers
        self.command = command
        self.args = args
        self.env = env
        self.cwd = cwd
    }

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case enabled
        case transportKind = "transport_kind"
        case url
        case headers
        case command
        case args
        case env
        case cwd
    }

    /// One-line summary of where this server connects, for card display.
    var endpointSummary: String {
        switch transportKind {
        case .http:
            return url.isEmpty ? "(URL 未設定)" : url
        case .stdio:
            let joined = ([command] + args).joined(separator: " ")
            return joined.isEmpty ? "(コマンド未設定)" : joined
        }
    }
}

/// YAML persistence container for external MCP servers.
struct ExternalMCPConfig: Codable {
    var servers: [ExternalMCPServer]

    init(servers: [ExternalMCPServer] = []) {
        self.servers = servers
    }
}
