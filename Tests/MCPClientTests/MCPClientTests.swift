import Foundation
@testable import MCPClient
import Model
import Storage
import Testing
import ToolDomain

@Suite("MCPClient Tests")
struct MCPClientTests {
    @Test("MCPRPC parses JSON-RPC envelopes correctly")
    func mCPRPC() throws {
        let successPayload: [String: Any] = [
            "jsonrpc": "2.0",
            "id": 1,
            "result": [
                "tools": [
                    [
                        "name": "echo",
                        "description": "Echoes text",
                        "inputSchema": ["type": "object"]
                    ]
                ]
            ]
        ]

        let result = try MCPRPC.extractResult(successPayload)
        let tools = MCPRPC.parseTools(result)
        #expect(tools.count == 1)
        #expect(tools.first?.name == "echo")
        #expect(tools.first?.description == "Echoes text")

        let errorPayload: [String: Any] = [
            "jsonrpc": "2.0",
            "id": 2,
            "error": [
                "code": -32601,
                "message": "Method not found"
            ]
        ]
        #expect(throws: MCPError.self) {
            _ = try MCPRPC.extractResult(errorPayload)
        }
    }

    @Test("MCPRPC parses tool call result and error flags")
    func mCPRPCToolCallResult() throws {
        let contentResult: [String: Any] = [
            "content": [
                ["type": "text", "text": "hello"],
                ["type": "text", "text": "world"]
            ]
        ]
        let text = try MCPRPC.parseToolCallResult(contentResult)
        #expect(text == "hello\nworld")

        let isErrorResult: [String: Any] = [
            "isError": true,
            "content": [
                ["type": "text", "text": "Something broke"]
            ]
        ]
        #expect(throws: MCPError.self) {
            _ = try MCPRPC.parseToolCallResult(isErrorResult)
        }
    }

    @Test("MCPOAuthService canonicalResource normalizes URLs")
    func testCanonicalResource() {
        #expect(MCPOAuthService.canonicalResource("HTTPS://Example.COM:8080/mcp/") == "https://example.com:8080/mcp/")
        #expect(MCPOAuthService.canonicalResource("https://example.com/") == "https://example.com")
        #expect(MCPOAuthService.canonicalResource("https://example.com/api#fragment") == "https://example.com/api")
    }

    @Test("ExternalMCPService CRUD and duplicate rejection")
    @MainActor
    func externalMCPServiceCRUD() {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("mcp_test_\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let configURL = tempDir.appendingPathComponent("external_mcp.yaml")
        let service = ExternalMCPService(configURL: configURL, ensureDirectory: {})

        let server1 = ExternalMCPServer(id: "srv1", name: "Server 1", url: "https://example.com/mcp")
        service.add(server1)
        #expect(service.servers.count == 1)
        #expect(service.servers.first?.id == "srv1")

        // Duplicate rejection
        let duplicate = ExternalMCPServer(id: "srv1", name: "Duplicate", url: "https://example.com/mcp2")
        service.add(duplicate)
        #expect(service.servers.count == 1)
        #expect(service.lastError != nil)

        // Reserved ID rejection
        let reserved = ExternalMCPServer(id: MCPRegistry.localHTTPID, name: "Local", url: "https://example.com")
        service.add(reserved)
        #expect(service.servers.count == 1)

        // Delete
        service.delete(id: "srv1")
        #expect(service.servers.isEmpty)
    }

    @Test("FailingMCPTransport throws configured error")
    @MainActor
    func failingMCPTransport() async {
        let transport = FailingMCPTransport(error: .authRequired)
        await #expect(throws: MCPError.self) {
            try await transport.initializeSession()
        }
        await #expect(throws: MCPError.self) {
            _ = try await transport.listTools()
        }
        await #expect(throws: MCPError.self) {
            _ = try await transport.callTool(name: "dummy", arguments: [:])
        }
    }
}
