import Foundation

struct MCPTool: @unchecked Sendable {
    let name: String
    let description: String?
    let inputSchema: [String: Any]
}

enum MCPError: Error, LocalizedError {
    case invalidResponse
    case noResponse
    case rpcError(code: Int, message: String)
    case http(status: Int)

    var errorDescription: String? {
        switch self {
        case .invalidResponse: return "MCP応答の形式が不正です"
        case .noResponse: return "MCP応答が空です"
        case let .rpcError(code, message): return "MCPエラー (\(code)): \(message)"
        case let .http(status): return "MCP HTTPエラー: \(status)"
        }
    }
}

@MainActor
class MCPClient: ObservableObject {
    static let shared = MCPClient()

    @Published var tools: [MCPTool] = []
    @Published var lastError: String?
    @Published var isInitialized: Bool = false

    private var sessionID: String?
    private var requestID: Int = 0
    private let endpoint: URL = .init(string: "http://127.0.0.1:9000/mcp")!

    private func nextID() -> Int {
        requestID += 1
        return requestID
    }

    /// Initialize handshake then fetch tool list.
    @discardableResult
    func setup() async -> Bool {
        do {
            try await initialize()
            try await sendInitialized()
            tools = try await fetchTools()
            isInitialized = true
            lastError = nil
            return true
        } catch {
            lastError = error.localizedDescription
            isInitialized = false
            return false
        }
    }

    func reset() {
        sessionID = nil
        requestID = 0
        tools = []
        isInitialized = false
        lastError = nil
    }

    // MARK: - JSON-RPC Methods

    private func initialize() async throws {
        let body: [String: Any] = [
            "jsonrpc": "2.0",
            "id": nextID(),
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
        let (data, response) = try await postJSONRPC(body, expectsResponse: true)
        if let httpResponse = response as? HTTPURLResponse,
           let id = httpResponse.value(forHTTPHeaderField: "Mcp-Session-Id") {
            sessionID = id
        }
        // Validate response shape
        _ = try parseRPCResult(data: data, contentType: contentType(of: response))
    }

    private func sendInitialized() async throws {
        let body: [String: Any] = [
            "jsonrpc": "2.0",
            "method": "notifications/initialized"
        ]
        _ = try await postJSONRPC(body, expectsResponse: false)
    }

    private func fetchTools() async throws -> [MCPTool] {
        let body: [String: Any] = [
            "jsonrpc": "2.0",
            "id": nextID(),
            "method": "tools/list"
        ]
        let (data, response) = try await postJSONRPC(body, expectsResponse: true)
        let result = try parseRPCResult(data: data, contentType: contentType(of: response))
        guard let toolsArray = result["tools"] as? [[String: Any]] else { return [] }
        return toolsArray.compactMap { dict in
            guard let name = dict["name"] as? String else { return nil }
            let description = dict["description"] as? String
            let inputSchema = (dict["inputSchema"] as? [String: Any]) ?? [:]
            return MCPTool(name: name, description: description, inputSchema: inputSchema)
        }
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
        let (data, response) = try await postJSONRPC(body, expectsResponse: true)
        let result = try parseRPCResult(data: data, contentType: contentType(of: response))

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

    // MARK: - HTTP / RPC plumbing

    private func postJSONRPC(_ body: [String: Any], expectsResponse _: Bool) async throws -> (Data, URLResponse) {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        if let sessionID {
            request.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id")
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])

        let (data, response) = try await URLSession.shared.data(for: request)
        if let httpResponse = response as? HTTPURLResponse {
            if !(200 ... 299).contains(httpResponse.statusCode) {
                throw MCPError.http(status: httpResponse.statusCode)
            }
        }
        return (data, response)
    }

    private func contentType(of response: URLResponse) -> String {
        if let httpResponse = response as? HTTPURLResponse,
           let value = httpResponse.value(forHTTPHeaderField: "Content-Type") {
            return value
        }
        return ""
    }

    /// Parse the JSON-RPC response body (handling both plain JSON and SSE-wrapped JSON).
    private func parseRPCResult(data: Data, contentType: String) throws -> [String: Any] {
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
                    throw MCPError.rpcError(code: -1, message: "SSE応答パース失敗: \(snippet)")
                }
            }
        } else {
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                let snippet = String(data: data, encoding: .utf8)?.prefix(200).description ?? "<binary>"
                throw MCPError.rpcError(code: -1, message: "JSON応答パース失敗: \(snippet)")
            }
            payload = json
        }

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
            throw MCPError.rpcError(code: -1, message: "SSE応答にdata行なし: \(snippet)")
        }

        let combined = dataLines.joined(separator: "\n")
        guard let payloadData = combined.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: payloadData) as? [String: Any]
        else {
            let snippet = String(combined.prefix(200))
            throw MCPError.rpcError(code: -1, message: "SSE応答のJSONパース失敗: \(snippet)")
        }
        return json
    }

    // MARK: - Tool Format Conversion

    /// Convert MCP tools to OpenAI-compatible tool definitions.
    func openAIToolDefinitions() -> [[String: Any]] {
        tools.map { tool in
            var function: [String: Any] = ["name": tool.name]
            if let description = tool.description {
                function["description"] = description
            }
            function["parameters"] = tool.inputSchema.isEmpty
                ? ["type": "object", "properties": [:] as [String: Any]]
                : tool.inputSchema
            return [
                "type": "function",
                "function": function
            ]
        }
    }
}
