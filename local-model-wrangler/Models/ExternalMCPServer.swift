import Foundation

/// Transport kind for an externally-registered MCP server (one the app does NOT
/// clone/build from a git repo). Either a remote/local HTTP(streamable) endpoint
/// or a locally-spawned stdio process (npx / uvx style).
enum ExternalMCPTransportKind: String, Codable, CaseIterable {
    case http
    case stdio

    var displayName: String {
        switch self {
        case .http: return "HTTP / SSE" // Protocol name; not localized.
        case .stdio: return L10n.externalMcpTransportStdio
        }
    }
}

/// Authentication strategy for an HTTP-transport external MCP server. Irrelevant
/// for stdio servers.
enum ExternalMCPAuthMode: String, Codable, CaseIterable {
    /// No auth header attached.
    case none
    /// User-supplied static headers (e.g. a long-lived `Authorization` token).
    case staticHeaders = "static_headers"
    /// OAuth 2.1 authorization-code flow (MCP Authorization spec). Tokens live in
    /// the Keychain, never in the YAML config.
    case oauth

    var displayName: String {
        switch self {
        case .none: return L10n.externalMcpAuthNone
        case .staticHeaders: return L10n.externalMcpAuthStaticHeaders
        case .oauth: return "OAuth" // Protocol name; not localized.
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
    /// Auth strategy for HTTP transport (ignored for stdio).
    var authMode: ExternalMCPAuthMode
    /// Pre-registered OAuth client id. When empty, Dynamic Client Registration
    /// (RFC 7591) is attempted. Non-secret, so it's fine in the YAML; the
    /// client_secret and tokens live in the Keychain.
    var oauthClientID: String?
    /// Optional OAuth scopes to request.
    var oauthScopes: [String]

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
        authMode: ExternalMCPAuthMode = .none,
        oauthClientID: String? = nil,
        oauthScopes: [String] = [],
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
        self.authMode = authMode
        self.oauthClientID = oauthClientID
        self.oauthScopes = oauthScopes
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
        case authMode = "auth_mode"
        case oauthClientID = "oauth_client_id"
        case oauthScopes = "oauth_scopes"
        case command
        case args
        case env
        case cwd
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        transportKind = try c.decodeIfPresent(ExternalMCPTransportKind.self, forKey: .transportKind) ?? .stdio
        url = try c.decodeIfPresent(String.self, forKey: .url) ?? ""
        headers = try c.decodeIfPresent([String: String].self, forKey: .headers) ?? [:]
        authMode = try c.decodeIfPresent(ExternalMCPAuthMode.self, forKey: .authMode) ?? .none
        oauthClientID = try c.decodeIfPresent(String.self, forKey: .oauthClientID)
        oauthScopes = try c.decodeIfPresent([String].self, forKey: .oauthScopes) ?? []
        command = try c.decodeIfPresent(String.self, forKey: .command) ?? ""
        args = try c.decodeIfPresent([String].self, forKey: .args) ?? []
        env = try c.decodeIfPresent([String: String].self, forKey: .env) ?? [:]
        cwd = try c.decodeIfPresent(String.self, forKey: .cwd)
    }

    /// Quote-aware split of a single-line args field into an argument array.
    /// Supports `'...'` and `"..."` quoting (with `\"` / `\\` escapes inside
    /// double quotes) so an argument containing spaces survives the edit form.
    static func parseArgsLine(_ line: String) -> [String] {
        var args: [String] = []
        var current = ""
        var inToken = false
        var quote: Character?
        var escaping = false

        for ch in line {
            if let activeQuote = quote {
                if escaping {
                    current.append(ch)
                    escaping = false
                } else if ch == "\\", activeQuote == "\"" {
                    escaping = true
                } else if ch == activeQuote {
                    quote = nil
                } else {
                    current.append(ch)
                }
            } else if ch == "'" || ch == "\"" {
                quote = ch
                inToken = true
            } else if ch == " " || ch == "\t" {
                if inToken {
                    args.append(current)
                    current = ""
                    inToken = false
                }
            } else {
                current.append(ch)
                inToken = true
            }
        }
        if inToken { args.append(current) }
        return args
    }

    /// Inverse of `parseArgsLine`: join args into one line, quoting any that
    /// would otherwise be split or re-tokenized.
    static func formatArgsLine(_ args: [String]) -> String {
        args.map { arg in
            guard arg.isEmpty || arg.contains(where: { " \t'\"\\".contains($0) }) else {
                return arg
            }
            let escaped = arg
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            return "\"\(escaped)\""
        }.joined(separator: " ")
    }

    /// One-line summary of where this server connects, for card display.
    var endpointSummary: String {
        switch transportKind {
        case .http:
            return url.isEmpty ? L10n.externalMcpEndpointUrlUnset : url
        case .stdio:
            let joined = ([command] + args).joined(separator: " ")
            return joined.isEmpty ? L10n.externalMcpEndpointCommandUnset : joined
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
