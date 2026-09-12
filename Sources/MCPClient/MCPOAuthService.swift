import AppKit
import CryptoKit
import Foundation
import Model
import Security
import Storage

/// Per-server OAuth token bundle, persisted in the Keychain (never the YAML
/// config). Carries enough to refresh without re-running discovery.
public struct OAuthTokenSet: Codable, Sendable {
    public var accessToken: String
    public var refreshToken: String?
    public var expiresAt: Date?
    public var tokenEndpoint: String
    public var clientID: String
    public var clientSecret: String?
    public var scopes: [String]
    /// MCP server URL the token was issued for. Tokens are keyed by serverID in
    /// the Keychain, so without this a URL edit under the same id would send the
    /// old token to the new endpoint.
    public var resource: String?

    public init(
        accessToken: String,
        refreshToken: String? = nil,
        expiresAt: Date? = nil,
        tokenEndpoint: String,
        clientID: String,
        clientSecret: String? = nil,
        scopes: [String] = [],
        resource: String? = nil
    ) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
        self.tokenEndpoint = tokenEndpoint
        self.clientID = clientID
        self.clientSecret = clientSecret
        self.scopes = scopes
        self.resource = resource
    }
}

/// UI-facing authorization state for an external MCP server.
public enum MCPAuthState: Equatable, Sendable {
    case unauthenticated
    case authenticating
    case authenticated
    case needsReauth
    case failed(String)
}

/// Drives the MCP Authorization (OAuth 2.1) flow: metadata discovery, optional
/// Dynamic Client Registration, the PKCE authorization-code dance via a loopback
/// redirect, and token storage/refresh. Tokens live in the Keychain under
/// `mcp_oauth_<serverID>`.
@MainActor
public final class MCPOAuthService: ObservableObject {
    public static var shared: MCPOAuthService {
        get {
            if let instance = _shared { return instance }
            let instance = MCPOAuthService()
            _shared = instance
            return instance
        }
        set {
            _shared = newValue
        }
    }

    private static var _shared: MCPOAuthService?

    /// Published overrides so the UI can reflect in-flight/just-changed state. When
    /// absent, state is derived from Keychain presence.
    @Published public private(set) var states: [String: MCPAuthState] = [:]

    /// Optional callback invoked when auth generation bumps (decoupling from MCPRegistry.shared).
    public var onDirty: (@MainActor () -> Void)?

    /// In-flight refresh per server. Parallel tool calls hitting an expired token
    /// must share one refresh — racing a rotating refresh token invalidates it and
    /// would flag `.needsReauth` spuriously.
    private var refreshTasks: [String: Task<OAuthTokenSet?, Never>] = [:]

    /// Bumped on every auth lifecycle change (authorize / signOut / needsReauth).
    /// `MCPRegistry` folds this into its connection fingerprint so the next
    /// `setup()` rebuilds the transport (and drops its `Mcp-Session-Id`) instead
    /// of keeping a session that outlives the credentials.
    private var authGenerations: [String: Int] = [:]

    private static let clientName = "Local Model Wrangler"

    public enum OAuthError: Error, LocalizedError, Sendable, Equatable {
        case discoveryFailed
        case registrationFailed(String)
        case stateMismatch
        case authorizationDenied(String)
        case tokenExchangeFailed(String)
        case noToken

        /// Localization hook. The app target installs an `L10n`-backed renderer at
        /// launch; this module can't reach the app's string catalog, so it ships the
        /// English text below as the fallback.
        public nonisolated(unsafe) static var messageProvider: (@Sendable (OAuthError) -> String?)?

        public var errorDescription: String? {
            if let localized = Self.messageProvider?(self) { return localized }
            switch self {
            case .discoveryFailed: return "OAuth authorization server discovery failed"
            case let .registrationFailed(m): return "OAuth client registration failed: \(m)"
            case .stateMismatch: return "OAuth state mismatch (possible CSRF)"
            case let .authorizationDenied(m): return "OAuth authorization was denied: \(m)"
            case let .tokenExchangeFailed(m): return "OAuth token exchange failed: \(m)"
            case .noToken: return "No OAuth access token was returned"
            }
        }
    }

    /// The "why" strings stuffed into an `OAuthError`'s associated value. They are
    /// modeled as cases rather than literals so they can be localized the same way
    /// the error itself is — see `detailProvider` / `detailText(_:)`.
    public enum OAuthErrorDetail: Sendable, Equatable {
        case noRegistrationEndpoint
        case missingCode
        case invalidRegistrationEndpoint
        case invalidTokenEndpoint

        /// Fallback used when no provider is installed.
        var englishDescription: String {
            switch self {
            case .noRegistrationEndpoint: return "No registration endpoint found"
            case .missingCode: return "Missing authorization code"
            case .invalidRegistrationEndpoint: return "Invalid registration endpoint URL"
            case .invalidTokenEndpoint: return "Invalid token endpoint URL"
            }
        }
    }

    /// Localization hook for `OAuthErrorDetail`. Installed by the app target at
    /// launch, same as `OAuthError.messageProvider`.
    public nonisolated(unsafe) static var detailProvider: (@Sendable (OAuthErrorDetail) -> String?)?

    static func detailText(_ detail: OAuthErrorDetail) -> String {
        detailProvider?(detail) ?? detail.englishDescription
    }

    public init() {}

    // MARK: - State

    private func account(_ serverID: String) -> String {
        "mcp_oauth_\(serverID)"
    }

    /// RFC 8707 canonical resource URI (MCP Authorization 2025-06-18): lowercase
    /// scheme/host, no fragment, and a bare origin instead of a lone trailing
    /// slash. Used for the `resource` parameter and for token matching, so the
    /// same endpoint typed differently doesn't fracture into distinct resources.
    public nonisolated static func canonicalResource(_ urlString: String) -> String {
        guard var components = URLComponents(string: urlString) else { return urlString }
        components.scheme = components.scheme?.lowercased()
        components.host = components.host?.lowercased()
        components.fragment = nil
        if components.path == "/" { components.path = "" }
        return components.string ?? urlString
    }

    public func authState(_ serverID: String) -> MCPAuthState {
        if let override = states[serverID] { return override }
        return KeychainService.has(account: account(serverID)) ? .authenticated : .unauthenticated
    }

    private func loadTokens(_ serverID: String) -> OAuthTokenSet? {
        guard let json = KeychainService.get(account: account(serverID)),
              let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder.iso.decode(OAuthTokenSet.self, from: data)
    }

    private func saveTokens(_ tokens: OAuthTokenSet, serverID: String) {
        guard let data = try? JSONEncoder.iso.encode(tokens),
              let json = String(data: data, encoding: .utf8) else { return }
        KeychainService.set(json, account: account(serverID))
    }

    public func signOut(_ serverID: String) {
        KeychainService.delete(account: account(serverID))
        states[serverID] = .unauthenticated
        bumpAuthGeneration(serverID)
    }

    /// Called by the transport on a 401 it couldn't refresh past.
    public func markNeedsReauth(_ serverID: String) {
        states[serverID] = .needsReauth
        bumpAuthGeneration(serverID)
    }

    public func authGeneration(_ serverID: String) -> Int {
        authGenerations[serverID] ?? 0
    }

    private func bumpAuthGeneration(_ serverID: String) {
        authGenerations[serverID, default: 0] += 1
        // The generation only matters once setup() re-resolves connections, and
        // setup() is gated behind !isInitialized — without this the bumped
        // fingerprint would never be re-evaluated. Takes effect on the next chat
        // turn; never mid-stream.
        if let onDirty {
            onDirty()
        } else {
            MCPRegistry.shared.markDirty()
        }
    }

    // MARK: - Token access (used by the transport)

    /// Returns a usable access token, refreshing if expired. nil means the user
    /// needs to (re)authorize.
    public func validAccessToken(for server: ExternalMCPServer) async -> String? {
        guard var tokens = matchedTokens(for: server) else { return nil }
        if let expiry = tokens.expiresAt, expiry.timeIntervalSinceNow < 60 {
            guard let refreshed = await coalescedRefresh(tokens, serverID: server.id) else {
                markNeedsReauth(server.id)
                return nil
            }
            tokens = refreshed
        }
        return tokens.accessToken
    }

    /// Force a refresh (after a hard 401). nil marks the server as needing reauth.
    public func forceRefreshToken(for server: ExternalMCPServer) async -> String? {
        guard let tokens = matchedTokens(for: server),
              let refreshed = await coalescedRefresh(tokens, serverID: server.id)
        else {
            markNeedsReauth(server.id)
            return nil
        }
        return refreshed.accessToken
    }

    /// Stored tokens are keyed only by serverID, so verify they were actually
    /// issued for this server's current URL / client / scopes before use — a
    /// token granted to one endpoint must never be sent to an edited one, and a
    /// token from an old client registration can't refresh under a new client_id.
    private func matchedTokens(for server: ExternalMCPServer) -> OAuthTokenSet? {
        guard let tokens = loadTokens(server.id) else { return nil }
        let manualClientID = server.oauthClientID ?? ""
        // Scopes are an unordered set in OAuth; comparing arrays would force a
        // spurious reauth on mere reordering. An empty config means "whatever
        // the server granted", so any stored grant passes — too-narrow tokens
        // then surface through the normal 401 path.
        guard tokens.resource == Self.canonicalResource(server.url),
              manualClientID.isEmpty || manualClientID == tokens.clientID,
              server.oauthScopes.isEmpty || Set(server.oauthScopes) == Set(tokens.scopes)
        else {
            markNeedsReauth(server.id)
            return nil
        }
        return tokens
    }

    /// Share one in-flight refresh per server; late callers await the same task
    /// instead of issuing a competing request with the same refresh token.
    private func coalescedRefresh(_ tokens: OAuthTokenSet, serverID: String) async -> OAuthTokenSet? {
        if let inflight = refreshTasks[serverID] {
            return await inflight.value
        }
        let task = Task { await self.refresh(tokens, serverID: serverID) }
        refreshTasks[serverID] = task
        let result = await task.value
        refreshTasks[serverID] = nil
        return result
    }

    // MARK: - Authorize

    public func authorize(_ server: ExternalMCPServer) async {
        states[server.id] = .authenticating
        do {
            try await runAuthorization(server)
            states[server.id] = .authenticated
        } catch {
            states[server.id] = .failed(error.localizedDescription)
        }
    }

    private func runAuthorization(_ server: ExternalMCPServer) async throws {
        let endpoints = try await discoverEndpoints(serverURL: server.url)

        // Loopback redirect must be known before DCR (redirect_uris must match).
        let callback = try LoopbackCallbackServer()
        let port = try await callback.start()
        let redirectURI = "http://127.0.0.1:\(port)/callback"

        // Resolve the client (manual id, or Dynamic Client Registration).
        var clientID = server.oauthClientID ?? ""
        var clientSecret: String?
        if clientID.isEmpty {
            guard let registrationEndpoint = endpoints.registrationEndpoint else {
                throw OAuthError.registrationFailed(Self.detailText(.noRegistrationEndpoint))
            }
            let reg = try await registerClient(registrationEndpoint: registrationEndpoint, redirectURI: redirectURI)
            clientID = reg.clientID
            clientSecret = reg.clientSecret
        }

        // PKCE + state.
        let verifier = Self.randomURLSafe(byteCount: 32)
        let challenge = Self.codeChallenge(for: verifier)
        let state = Self.randomURLSafe(byteCount: 16)

        let scopes = server.oauthScopes.isEmpty ? endpoints.scopesSupported : server.oauthScopes

        guard var authComponents = URLComponents(string: endpoints.authorizationEndpoint) else {
            throw OAuthError.discoveryFailed
        }
        var query: [URLQueryItem] = [
            .init(name: "response_type", value: "code"),
            .init(name: "client_id", value: clientID),
            .init(name: "redirect_uri", value: redirectURI),
            .init(name: "code_challenge", value: challenge),
            .init(name: "code_challenge_method", value: "S256"),
            .init(name: "state", value: state),
            // RFC 8707: bind the token to this MCP resource.
            .init(name: "resource", value: Self.canonicalResource(server.url))
        ]
        if !scopes.isEmpty {
            query.append(.init(name: "scope", value: scopes.joined(separator: " ")))
        }
        var items = authComponents.queryItems ?? []
        items.append(contentsOf: query)
        authComponents.queryItems = items
        guard let authURL = authComponents.url else {
            throw OAuthError.discoveryFailed
        }

        NSWorkspace.shared.open(authURL)

        let params = try await callback.waitForCallback()
        if let err = params["error"] {
            throw OAuthError.authorizationDenied(params["error_description"] ?? err)
        }
        guard params["state"] == state else { throw OAuthError.stateMismatch }
        guard let code = params["code"] else { throw OAuthError.authorizationDenied(Self.detailText(.missingCode)) }

        var tokens = try await exchangeCode(
            code: code,
            redirectURI: redirectURI,
            verifier: verifier,
            clientID: clientID,
            clientSecret: clientSecret,
            tokenEndpoint: endpoints.tokenEndpoint,
            scopes: scopes,
            resource: Self.canonicalResource(server.url)
        )
        tokens.resource = Self.canonicalResource(server.url)
        saveTokens(tokens, serverID: server.id)
        bumpAuthGeneration(server.id)
    }

    // MARK: - Discovery

    private struct Endpoints {
        let authorizationEndpoint: String
        let tokenEndpoint: String
        let registrationEndpoint: String?
        let scopesSupported: [String]
    }

    private func discoverEndpoints(serverURL: String) async throws -> Endpoints {
        var issuer = originString(of: serverURL) ?? serverURL

        // Probe the MCP endpoint unauthenticated to read WWW-Authenticate
        // (RFC 9728 Protected Resource Metadata pointer).
        if let resourceMetadataURL = await probeResourceMetadataURL(serverURL),
           let prm = await fetchJSON(url: resourceMetadataURL),
           let servers = prm["authorization_servers"] as? [String],
           let first = servers.first {
            issuer = first
        }

        // Authorization Server Metadata (RFC 8414 / OIDC discovery).
        let candidates = [
            "\(issuer.trimmedSlash)/.well-known/oauth-authorization-server",
            "\(issuer.trimmedSlash)/.well-known/openid-configuration"
        ]
        for candidate in candidates {
            guard let url = URL(string: candidate), let meta = await fetchJSON(url: url) else { continue }
            guard let auth = meta["authorization_endpoint"] as? String,
                  let token = meta["token_endpoint"] as? String else { continue }
            return Endpoints(
                authorizationEndpoint: auth,
                tokenEndpoint: token,
                registrationEndpoint: meta["registration_endpoint"] as? String,
                scopesSupported: (meta["scopes_supported"] as? [String]) ?? []
            )
        }
        throw OAuthError.discoveryFailed
    }

    /// Send an unauthenticated request and parse `resource_metadata="..."` out of
    /// any `WWW-Authenticate` header on a 401.
    private func probeResourceMetadataURL(_ serverURL: String) async -> URL? {
        guard let url = URL(string: serverURL) else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        request.httpBody = try? JSONSerialization.data(withJSONObject: MCPRPC.initializeBody(id: 1), options: [.sortedKeys])
        guard let (_, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse,
              let header = http.value(forHTTPHeaderField: "WWW-Authenticate") else { return nil }
        // e.g. Bearer resource_metadata="https://.../.well-known/oauth-protected-resource"
        guard let range = header.range(of: "resource_metadata=") else { return nil }
        var value = String(header[range.upperBound...])
        if let semicolon = value.firstIndex(of: ",") { value = String(value[..<semicolon]) }
        value = value.trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
        return URL(string: value)
    }

    // MARK: - Dynamic Client Registration (RFC 7591)

    private func registerClient(registrationEndpoint: String, redirectURI: String) async throws -> (clientID: String, clientSecret: String?) {
        guard let url = URL(string: registrationEndpoint) else {
            throw OAuthError.registrationFailed(Self.detailText(.invalidRegistrationEndpoint))
        }
        let body: [String: Any] = [
            "client_name": Self.clientName,
            "redirect_uris": [redirectURI],
            "grant_types": ["authorization_code", "refresh_token"],
            "response_types": ["code"],
            "token_endpoint_auth_method": "none"
        ]
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200 ... 299).contains(http.statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let clientID = json["client_id"] as? String
        else {
            let snippet = String(data: data, encoding: .utf8)?.prefix(200).description ?? ""
            throw OAuthError.registrationFailed(snippet)
        }
        return (clientID, json["client_secret"] as? String)
    }

    // MARK: - Token exchange / refresh

    private func exchangeCode(
        code: String,
        redirectURI: String,
        verifier: String,
        clientID: String,
        clientSecret: String?,
        tokenEndpoint: String,
        scopes: [String],
        resource: String
    ) async throws -> OAuthTokenSet {
        var form: [String: String] = [
            "grant_type": "authorization_code",
            "code": code,
            "redirect_uri": redirectURI,
            "client_id": clientID,
            "code_verifier": verifier,
            // RFC 8707: MCP Authorization requires the resource indicator on the
            // token request as well, not just the authorization request.
            "resource": resource
        ]
        if let clientSecret { form["client_secret"] = clientSecret }

        let json = try await postForm(tokenEndpoint, form: form)
        guard let accessToken = json["access_token"] as? String else {
            throw OAuthError.tokenExchangeFailed(jsonError(json))
        }
        return OAuthTokenSet(
            accessToken: accessToken,
            refreshToken: json["refresh_token"] as? String,
            expiresAt: expiry(from: json),
            tokenEndpoint: tokenEndpoint,
            clientID: clientID,
            clientSecret: clientSecret,
            scopes: scopes
        )
    }

    private func refresh(_ tokens: OAuthTokenSet, serverID: String) async -> OAuthTokenSet? {
        guard let refreshToken = tokens.refreshToken else { return nil }
        // A signOut / re-auth landing while postForm is in flight must win:
        // saving the refreshed token afterwards would resurrect credentials the
        // user just revoked. Snapshot the generation and verify before saving.
        let generation = authGeneration(serverID)
        var form: [String: String] = [
            "grant_type": "refresh_token",
            "refresh_token": refreshToken,
            "client_id": tokens.clientID
        ]
        if let secret = tokens.clientSecret { form["client_secret"] = secret }
        // RFC 8707: keep the token bound to the same MCP resource on refresh.
        if let resource = tokens.resource { form["resource"] = resource }

        guard let json = try? await postForm(tokens.tokenEndpoint, form: form),
              let accessToken = json["access_token"] as? String
        else {
            return nil
        }
        guard generation == authGeneration(serverID) else { return nil }
        let updated = OAuthTokenSet(
            accessToken: accessToken,
            // Per OAuth, a refresh response may rotate the refresh token.
            refreshToken: (json["refresh_token"] as? String) ?? tokens.refreshToken,
            expiresAt: expiry(from: json),
            tokenEndpoint: tokens.tokenEndpoint,
            clientID: tokens.clientID,
            clientSecret: tokens.clientSecret,
            scopes: tokens.scopes,
            resource: tokens.resource
        )
        saveTokens(updated, serverID: serverID)
        return updated
    }

    // MARK: - HTTP helpers

    private func postForm(_ endpoint: String, form: [String: String]) async throws -> [String: Any] {
        guard let url = URL(string: endpoint) else { throw OAuthError.tokenExchangeFailed(Self.detailText(.invalidTokenEndpoint)) }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = Self.encodeForm(form).data(using: .utf8)

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            let snippet = String(data: data, encoding: .utf8)?.prefix(200).description ?? ""
            throw OAuthError.tokenExchangeFailed(snippet)
        }
        if let http = response as? HTTPURLResponse, !(200 ... 299).contains(http.statusCode) {
            throw OAuthError.tokenExchangeFailed(jsonError(json))
        }
        return json
    }

    private func fetchJSON(url: URL) async -> [String: Any]? {
        guard let (data, response) = try? await URLSession.shared.data(from: url),
              let http = response as? HTTPURLResponse, (200 ... 299).contains(http.statusCode) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private func expiry(from json: [String: Any]) -> Date? {
        guard let seconds = json["expires_in"] as? Double ?? (json["expires_in"] as? Int).map(Double.init) else { return nil }
        return Date().addingTimeInterval(seconds)
    }

    private func jsonError(_ json: [String: Any]) -> String {
        let err = (json["error"] as? String) ?? "unknown"
        let desc = json["error_description"] as? String
        return desc.map { "\(err): \($0)" } ?? err
    }

    private func originString(of urlString: String) -> String? {
        guard let url = URL(string: urlString), let scheme = url.scheme, let host = url.host else { return nil }
        if let port = url.port {
            return "\(scheme)://\(host):\(port)"
        }
        return "\(scheme)://\(host)"
    }

    // MARK: - PKCE helpers

    private static func randomURLSafe(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        _ = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        return base64URL(Data(bytes))
    }

    private static func codeChallenge(for verifier: String) -> String {
        let digest = SHA256.hash(data: Data(verifier.utf8))
        return base64URL(Data(digest))
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func encodeForm(_ form: [String: String]) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return form.map { key, value in
            let k = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
            let v = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
            return "\(k)=\(v)"
        }.joined(separator: "&")
    }
}

/// Bridges an external MCP server's OAuth state into the HTTP transport's
/// `Authorization` header.
@MainActor
public final class OAuthMCPAuthProvider: MCPAuthProvider {
    /// Snapshot of the server config this transport was built for. Token lookups
    /// validate against it, so a config edit can't reuse mismatched credentials.
    private let server: ExternalMCPServer

    public init(server: ExternalMCPServer) {
        self.server = server
    }

    public func authorizationHeader() async -> String? {
        guard let token = await MCPOAuthService.shared.validAccessToken(for: server) else { return nil }
        return "Bearer \(token)"
    }

    public func refreshedAuthorizationHeader() async -> String? {
        guard let token = await MCPOAuthService.shared.forceRefreshToken(for: server) else { return nil }
        return "Bearer \(token)"
    }

    public func onUnauthorized() {
        MCPOAuthService.shared.markNeedsReauth(server.id)
    }
}

private extension String {
    /// Drop a single trailing slash so `/.well-known/...` joins cleanly.
    var trimmedSlash: String {
        hasSuffix("/") ? String(dropLast()) : self
    }
}

private extension JSONDecoder {
    static let iso: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()
}

private extension JSONEncoder {
    static let iso: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }()
}
