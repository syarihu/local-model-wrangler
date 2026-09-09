import Foundation

struct MCPTool: @unchecked Sendable {
    let name: String
    let description: String?
    let inputSchema: [String: Any]
}

enum MCPError: Error, LocalizedError {
    /// Which payload failed to parse. The cases exist separately from a plain
    /// message so the failure can be rendered twice — see `llmDescription`.
    enum ParseFailure {
        case sse
        case json
        case sseMissingDataLine
        case sseJSON
    }

    case invalidResponse
    case noResponse
    /// An `error` envelope from the server. `message` is the server's own text,
    /// so it is passed through untranslated by both renderings.
    case rpcError(code: Int, message: String)
    case http(status: Int)
    case authRequired
    case responseTooLarge
    case parseFailure(ParseFailure, snippet: String)
    case noConnection(toolName: String)
    case invalidServerURL(String)

    /// User-facing text, localized like any other UI string.
    ///
    /// Numbers go through `%@` rather than `%lld` because `String(format:locale:)`
    /// groups integers by the locale's thousands separator, which would render the
    /// JSON-RPC code -32700 as "-32,700".
    var errorDescription: String? {
        switch self {
        case .invalidResponse: return L10n.mcpErrorInvalidResponse
        case .noResponse: return L10n.mcpErrorNoResponse
        case let .rpcError(code, message): return L10n.mcpErrorRPC(String(code), message)
        case let .http(status): return L10n.mcpErrorHTTP(String(status))
        case .authRequired: return L10n.mcpErrorAuthRequired
        case .responseTooLarge: return L10n.mcpErrorResponseTooLarge
        case let .parseFailure(kind, snippet):
            switch kind {
            case .sse: return L10n.mcpErrorParseSSE(snippet)
            case .json: return L10n.mcpErrorParseJSON(snippet)
            case .sseMissingDataLine: return L10n.mcpErrorParseSSEMissingDataLine(snippet)
            case .sseJSON: return L10n.mcpErrorParseSSEJSON(snippet)
            }
        case let .noConnection(toolName): return L10n.mcpErrorNoConnection(toolName)
        case let .invalidServerURL(url): return L10n.mcpErrorInvalidServerURL(url)
        }
    }

    /// Text for a failed tool call, which is handed to the model as the tool
    /// result. Deliberately **not** localized: the prompt must not change with the
    /// UI language (see CLAUDE.md on keeping prompt bytes stable).
    var llmDescription: String {
        switch self {
        case .invalidResponse: return "Malformed MCP response"
        case .noResponse: return "Empty MCP response (timed out)"
        case let .rpcError(code, message): return "MCP error (\(code)): \(message)"
        case let .http(status): return "MCP HTTP error: \(status)"
        case .authRequired: return "Authentication required (log in with OAuth)"
        case .responseTooLarge: return "The MCP response is too large (over 4MB)"
        case let .parseFailure(kind, snippet):
            switch kind {
            case .sse: return "Failed to parse the SSE response: \(snippet)"
            case .json: return "Failed to parse the JSON response: \(snippet)"
            case .sseMissingDataLine: return "The SSE response had no data line: \(snippet)"
            case .sseJSON: return "Failed to parse the JSON in the SSE response: \(snippet)"
            }
        case let .noConnection(toolName): return "No MCP connection provides the tool '\(toolName)'"
        case let .invalidServerURL(url): return "Invalid MCP server URL: \(url)"
        }
    }
}

/// Supplies (and refreshes) the `Authorization` header for an HTTP MCP transport.
/// Implemented by the OAuth layer; nil for unauthenticated / static-header servers.
@MainActor
protocol MCPAuthProvider: AnyObject {
    /// Current bearer header (e.g. "Bearer xyz"), refreshing proactively if the
    /// stored token is near expiry. nil means the user must (re)authorize.
    func authorizationHeader() async -> String?
    /// Force a token refresh after a server-side 401 and return the new header,
    /// or nil if refresh failed.
    func refreshedAuthorizationHeader() async -> String?
    /// Flag that interactive re-authorization is required.
    func onUnauthorized()
}

/// Transport-agnostic interface to a single MCP server. Both the HTTP and stdio
/// transports speak JSON-RPC; the differences are framing (HTTP body / SSE vs.
/// newline-delimited stdio) and lifecycle (no process vs. spawned process).
@MainActor
protocol MCPTransport: AnyObject {
    /// `initialize` handshake + `notifications/initialized`.
    func initializeSession() async throws
    func listTools() async throws -> [MCPTool]
    func callTool(name: String, arguments: [String: Any]) async throws -> String
    /// Graceful teardown (async, fire-and-forget for stdio processes).
    func shutdown()
    /// Synchronous teardown used at app termination. HTTP is a no-op; stdio kills
    /// its child process within `timeout`.
    func terminateSync(timeout: TimeInterval)
}

/// Transport whose every operation fails with a fixed message. Used when a
/// server's config is invalid (e.g. malformed URL) so the connection surfaces a
/// clear error instead of silently dialing a wrong endpoint.
@MainActor
final class FailingMCPTransport: MCPTransport {
    private let error: MCPError

    init(error: MCPError) {
        self.error = error
    }

    func initializeSession() async throws {
        throw error
    }

    func listTools() async throws -> [MCPTool] {
        throw error
    }

    func callTool(name _: String, arguments _: [String: Any]) async throws -> String {
        throw error
    }

    func shutdown() {}

    func terminateSync(timeout _: TimeInterval) {}
}

/// Shared JSON-RPC envelope parsing reused by every transport.
enum MCPRPC {
    /// Extract the `result` object from a decoded JSON-RPC payload, throwing on an
    /// `error` envelope.
    static func extractResult(_ payload: [String: Any]) throws -> [String: Any] {
        if let error = payload["error"] as? [String: Any] {
            let code = (error["code"] as? Int) ?? -1
            let message = (error["message"] as? String) ?? "unknown"
            throw MCPError.rpcError(code: code, message: message)
        }
        guard let result = payload["result"] as? [String: Any] else {
            throw MCPError.invalidResponse
        }
        return result
    }

    static func parseTools(_ result: [String: Any]) -> [MCPTool] {
        guard let toolsArray = result["tools"] as? [[String: Any]] else { return [] }
        return toolsArray.compactMap { dict in
            guard let name = dict["name"] as? String else { return nil }
            let description = dict["description"] as? String
            let inputSchema = (dict["inputSchema"] as? [String: Any]) ?? [:]
            return MCPTool(name: name, description: description, inputSchema: inputSchema)
        }
    }

    /// Flatten a `tools/call` result's `content[]` into a single string, throwing
    /// when `isError` is set.
    static func parseToolCallResult(_ result: [String: Any]) throws -> String {
        let isError = (result["isError"] as? Bool) ?? false
        var parts: [String] = []
        if let content = result["content"] as? [[String: Any]] {
            for item in content {
                if let text = item["text"] as? String {
                    parts.append(text)
                }
            }
        }
        let combined = parts.joined(separator: "\n")
        if isError {
            throw MCPError.rpcError(code: -1, message: combined.isEmpty ? "tool call failed" : combined)
        }
        return combined
    }

    static func initializeBody(id: Int) -> [String: Any] {
        [
            "jsonrpc": "2.0",
            "id": id,
            "method": "initialize",
            "params": [
                "protocolVersion": "2024-11-05",
                "capabilities": [:] as [String: Any],
                "clientInfo": [
                    "name": "local-model-wrangler",
                    "version": "0.1.0"
                ]
            ]
        ]
    }
}

/// MCP transport over HTTP (streamable HTTP / SSE). Endpoint and extra headers are
/// configurable so it serves both the legacy local server and remote external MCPs.
@MainActor
final class HTTPMCPTransport: MCPTransport {
    private let endpoint: URL
    private let extraHeaders: [String: String]
    private let authProvider: MCPAuthProvider?
    private var sessionID: String?
    private var requestID: Int = 0

    /// Transport-owned session (not `.shared`) so `shutdown()` can cancel
    /// in-flight requests — after a delete/disable, a result from an already
    /// started call must not flow into the current turn.
    private let urlSession = URLSession(configuration: .default)

    /// Wall-clock cap on waiting for the matching SSE response event. URLSession's
    /// own timeout only covers idle gaps — a server streaming unrelated
    /// notifications forever would never trip it.
    private static let responseTimeout: TimeInterval = 60

    /// Cap on a finite (non-SSE) response body. JSON-RPC envelopes are small;
    /// anything near this is a misbehaving server, and unbounded reads would
    /// both hang the turn and balloon memory.
    private static let maxBodyBytes = 4 * 1024 * 1024

    init(endpoint: URL, extraHeaders: [String: String] = [:], authProvider: MCPAuthProvider? = nil) {
        self.endpoint = endpoint
        self.extraHeaders = extraHeaders
        self.authProvider = authProvider
    }

    private func nextID() -> Int {
        requestID += 1
        return requestID
    }

    func initializeSession() async throws {
        let (data, response) = try await post(MCPRPC.initializeBody(id: nextID()), expectsResponse: true)
        if let httpResponse = response as? HTTPURLResponse,
           let id = httpResponse.value(forHTTPHeaderField: "Mcp-Session-Id") {
            sessionID = id
        }
        _ = try parseRPCResult(data: data, response: response)

        _ = try await post(
            ["jsonrpc": "2.0", "method": "notifications/initialized"],
            expectsResponse: false
        )
    }

    func listTools() async throws -> [MCPTool] {
        let (data, response) = try await post(
            ["jsonrpc": "2.0", "id": nextID(), "method": "tools/list"],
            expectsResponse: true
        )
        let result = try parseRPCResult(data: data, response: response)
        return MCPRPC.parseTools(result)
    }

    func callTool(name: String, arguments: [String: Any]) async throws -> String {
        let body: [String: Any] = [
            "jsonrpc": "2.0",
            "id": nextID(),
            "method": "tools/call",
            "params": [
                "name": name,
                "arguments": arguments
            ]
        ]
        let (data, response) = try await post(body, expectsResponse: true)
        let result = try parseRPCResult(data: data, response: response)
        return try MCPRPC.parseToolCallResult(result)
    }

    func shutdown() {
        sessionID = nil
        // Terminal: the registry always builds a fresh transport to reconnect,
        // so killing the session (and its in-flight requests) is safe.
        urlSession.invalidateAndCancel()
    }

    func terminateSync(timeout _: TimeInterval) {
        // No child process to terminate for HTTP transports.
    }

    // MARK: - HTTP / RPC plumbing

    private func post(_ body: [String: Any], expectsResponse: Bool) async throws -> (Data, URLResponse) {
        let payload = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        let requestID = expectsResponse ? (body["id"] as? Int) : nil

        var authHeader = await authProvider?.authorizationHeader()
        var (data, response) = try await send(payload, authHeader: authHeader, requestID: requestID)

        // On a server-side 401, force a token refresh and retry once before
        // surfacing `authRequired` (which marks the connection "needs auth").
        if let http = response as? HTTPURLResponse, http.statusCode == 401, let provider = authProvider {
            authHeader = await provider.refreshedAuthorizationHeader()
            if authHeader == nil {
                provider.onUnauthorized()
                throw MCPError.authRequired
            }
            (data, response) = try await send(payload, authHeader: authHeader, requestID: requestID)
            if let retry = response as? HTTPURLResponse, retry.statusCode == 401 {
                provider.onUnauthorized()
                throw MCPError.authRequired
            }
        }

        if let httpResponse = response as? HTTPURLResponse,
           !(200 ... 299).contains(httpResponse.statusCode) {
            throw MCPError.http(status: httpResponse.statusCode)
        }
        return (data, response)
    }

    /// POST the payload and collect the response body. Finite bodies (plain JSON,
    /// error pages) are read to EOF; a successful `text/event-stream` is read
    /// incrementally and returns as soon as the event carrying `requestID`'s
    /// response arrives, because a streamable-HTTP server may keep the stream open
    /// indefinitely (reading it to EOF would hang).
    private func send(_ payload: Data, authHeader: String?, requestID: Int?) async throws -> (Data, URLResponse) {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        if let sessionID {
            request.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id")
        }
        for (key, value) in extraHeaders {
            request.setValue(value, forHTTPHeaderField: key)
        }
        if let authHeader {
            request.setValue(authHeader, forHTTPHeaderField: "Authorization")
        }
        request.httpBody = payload

        let (bytes, response) = try await urlSession.bytes(for: request)
        let http = response as? HTTPURLResponse
        let isEventStream = (http?.value(forHTTPHeaderField: "Content-Type") ?? "")
            .contains("text/event-stream")
        let isSuccess = (200 ... 299).contains(http?.statusCode ?? 0)

        guard isEventStream, isSuccess else {
            // Finite bodies get the same wall-clock guard as SSE — a dripping
            // JSON or error body resets URLSession's idle timeout forever — plus
            // a size cap so a misbehaving server can't balloon memory.
            let deadline = Date().addingTimeInterval(Self.responseTimeout)
            var data = Data()
            for try await byte in bytes {
                data.append(byte)
                if data.count > Self.maxBodyBytes {
                    throw MCPError.responseTooLarge
                }
                if Date() >= deadline { throw MCPError.noResponse }
            }
            return (data, response)
        }

        // Notifications get no response; don't wait on a stream the server may
        // hold open.
        guard let requestID else { return (Data(), response) }

        guard let json = try await firstResponse(withID: requestID, in: bytes) else {
            throw MCPError.noResponse
        }
        return (json, response)
    }

    /// Scan SSE events off the byte stream and return the raw JSON of the first
    /// event whose JSON-RPC `id` matches, skipping interleaved notifications /
    /// progress events. nil if the stream ends without it. Throws `noResponse`
    /// when the deadline passes while unrelated events keep the stream busy
    /// (which defeats URLSession's idle timeout).
    private func firstResponse(withID id: Int, in bytes: URLSession.AsyncBytes) async throws -> Data? {
        let deadline = Date().addingTimeInterval(Self.responseTimeout)
        var lineBuffer = Data()
        var dataLines: [String] = []

        func completedEvent() -> Data? {
            defer { dataLines.removeAll() }
            guard !dataLines.isEmpty else { return nil }
            let combined = dataLines.joined(separator: "\n")
            guard let data = combined.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  obj["id"] as? Int == id
            else {
                return nil
            }
            return data
        }

        for try await byte in bytes {
            if byte == 0x0A {
                var line = String(decoding: lineBuffer, as: UTF8.self)
                lineBuffer.removeAll(keepingCapacity: true)
                if line.hasSuffix("\r") { line.removeLast() }
                if line.isEmpty {
                    if let match = completedEvent() { return match }
                } else if line.hasPrefix("data:") {
                    var payload = String(line.dropFirst(5))
                    if payload.hasPrefix(" ") { payload.removeFirst() }
                    dataLines.append(payload)
                }
            } else {
                lineBuffer.append(byte)
            }
            // Per-byte (not per-line): a server dripping bytes without ever
            // sending a newline would otherwise dodge the deadline.
            if Date() >= deadline { throw MCPError.noResponse }
        }
        // Stream closed without a trailing blank line; check the final event.
        return completedEvent()
    }

    private func contentType(of response: URLResponse) -> String {
        if let httpResponse = response as? HTTPURLResponse,
           let value = httpResponse.value(forHTTPHeaderField: "Content-Type") {
            return value
        }
        return ""
    }

    /// Decode the response body (plain JSON or SSE-wrapped JSON) into the RPC result.
    private func parseRPCResult(data: Data, response: URLResponse) throws -> [String: Any] {
        let contentType = contentType(of: response)
        let payload: [String: Any]
        if contentType.contains("text/event-stream") {
            do {
                payload = try parseSSEPayload(data: data)
            } catch {
                // Fallback: some servers send plain JSON despite the SSE content-type.
                if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    payload = json
                } else {
                    let snippet = String(data: data, encoding: .utf8)?.prefix(200).description ?? "<binary>"
                    throw MCPError.parseFailure(.sse, snippet: snippet)
                }
            }
        } else {
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                let snippet = String(data: data, encoding: .utf8)?.prefix(200).description ?? "<binary>"
                throw MCPError.parseFailure(.json, snippet: snippet)
            }
            payload = json
        }
        return try MCPRPC.extractResult(payload)
    }

    private func parseSSEPayload(data: Data) throws -> [String: Any] {
        guard let text = String(data: data, encoding: .utf8) else { throw MCPError.invalidResponse }

        // Normalize CRLF to LF so line splitting works regardless of server style.
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")

        // Per SSE spec, multi-line data fields are concatenated with newlines.
        var dataLines: [String] = []
        for rawLine in normalized.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine)
            guard line.hasPrefix("data:") else { continue }
            // Strip "data:" and one optional leading space (per the SSE spec).
            var payload = String(line.dropFirst(5))
            if payload.hasPrefix(" ") { payload.removeFirst() }
            dataLines.append(payload)
        }

        guard !dataLines.isEmpty else {
            let snippet = String(text.prefix(200))
            throw MCPError.parseFailure(.sseMissingDataLine, snippet: snippet)
        }

        let combined = dataLines.joined(separator: "\n")
        guard let payloadData = combined.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: payloadData) as? [String: Any]
        else {
            let snippet = String(combined.prefix(200))
            throw MCPError.parseFailure(.sseJSON, snippet: snippet)
        }
        return json
    }
}
