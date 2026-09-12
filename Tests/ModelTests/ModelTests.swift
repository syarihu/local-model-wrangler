import Foundation
@testable import Model
import Testing

@Suite("Model Tests")
struct ModelTests {
    // MARK: - AppSettings & SessionMode

    @Test("AppSettings default values and JSON round-trip")
    func appSettingsRoundTrip() throws {
        let defaults = AppSettings.default
        #expect(defaults.baseDirectory == "~/.local-model-wrangler")
        #expect(defaults.maxToolRounds == 30)
        #expect(defaults.defaultSessionMode == .explore)
        #expect(defaults.enableCodeAutoRAG == true)

        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = try encoder.encode(defaults)

        let decoder = JSONDecoder()
        let decoded = try decoder.decode(AppSettings.self, from: data)
        #expect(decoded.baseDirectory == defaults.baseDirectory)
        #expect(decoded.maxToolRounds == defaults.maxToolRounds)
        #expect(decoded.defaultSessionMode == defaults.defaultSessionMode)
        #expect(decoded.enableCodeAutoRAG == defaults.enableCodeAutoRAG)
        #expect(decoded.statusBarDisplayMode == defaults.statusBarDisplayMode)
    }

    @Test("SessionMode ranking and comparability")
    func sessionModeRanking() {
        #expect(SessionMode.explore < SessionMode.edit)
        #expect(SessionMode.edit < SessionMode.command)
        #expect(SessionMode.command < SessionMode.autoCommand)
        #expect(!(SessionMode.autoCommand < SessionMode.command))
        #expect(SessionMode.explore.shortDescription.contains("Read-only"))
        #expect(SessionMode.edit.shortDescription.contains("Read + write"))
        #expect(SessionMode.command.shortDescription.contains("Full access"))
        #expect(SessionMode.autoCommand.shortDescription.contains("Auto"))
    }

    @Test("AppLanguage appleLanguagesValue mapping")
    func appLanguageMapping() {
        #expect(AppLanguage.system.appleLanguagesValue == nil)
        #expect(AppLanguage.en.appleLanguagesValue == ["en"])
        #expect(AppLanguage.ja.appleLanguagesValue == ["ja"])
    }

    // MARK: - ModelsConfig

    @Test("ModelsConfig and ModelConfig Codable round-trip")
    func modelsConfigRoundTrip() throws {
        let model = ModelConfig(
            id: "test-model",
            name: "Test Model",
            backend: "mlx",
            modelPath: "/path/to/model",
            alias: "test-alias",
            ctxSize: 4096,
            ngl: 33,
            flashAttn: true
        )
        #expect(model.isMLX == true)

        let config = ModelsConfig(models: ["test-model": model], order: ["test-model"])
        let encoder = JSONEncoder()
        let data = try encoder.encode(config)
        let decoded = try JSONDecoder().decode(ModelsConfig.self, from: data)
        #expect(decoded.models["test-model"]?.name == "Test Model")
        #expect(decoded.models["test-model"]?.backend == "mlx")
        #expect(decoded.models["test-model"]?.ctxSize == 4096)
        #expect(decoded.models["test-model"]?.flashAttn == true)
    }

    @Test("ModelConfig yamlDict initialization")
    func modelConfigYamlDict() {
        let dict: [String: Any] = [
            "name": "YAML Model",
            "backend": "llama.cpp",
            "ctx_size": 8192,
            "temp": 0.7,
            "top_p": 0.95,
            "flash_attn": true
        ]
        let model = ModelConfig(yamlDict: dict, id: "yaml-model")
        #expect(model != nil)
        #expect(model?.name == "YAML Model")
        #expect(model?.backend == "llama.cpp")
        #expect(model?.ctxSize == 8192)
        #expect(model?.temp == 0.7)
        #expect(model?.topP == 0.95)
        #expect(model?.flashAttn == true)
        #expect(model?.isMLX == false)
    }

    // MARK: - ExternalMCPServer

    @Test("ExternalMCPServer args line parsing and formatting")
    func externalMCPArgsLine() {
        let rawLine = "run --flag \"hello world\" 'single quote' --path=/foo/bar"
        let parsed = ExternalMCPServer.parseArgsLine(rawLine)
        #expect(parsed == ["run", "--flag", "hello world", "single quote", "--path=/foo/bar"])

        let formatted = ExternalMCPServer.formatArgsLine(parsed)
        let reparsed = ExternalMCPServer.parseArgsLine(formatted)
        #expect(reparsed == parsed)
    }

    @Test("ExternalMCPServer Codable round-trip")
    func externalMCPServerRoundTrip() throws {
        let server = ExternalMCPServer(
            id: "test-mcp",
            name: "Test MCP",
            enabled: true,
            transportKind: .http,
            url: "http://localhost:8080/mcp",
            authMode: .staticHeaders,
            oauthClientID: "client-123",
            oauthScopes: ["read", "write"]
        )
        let encoder = JSONEncoder()
        let data = try encoder.encode(server)
        let decoded = try JSONDecoder().decode(ExternalMCPServer.self, from: data)
        #expect(decoded == server)
    }

    // MARK: - ChatMessage & ChatSession Value Types

    @Test("ChatMessage and ChatSession pure value-type round-trip")
    func chatValueTypesRoundTrip() throws {
        let invocation = ToolInvocation(
            id: "call_123",
            name: "read_file",
            arguments: "{\"path\":\"/foo/bar.txt\"}",
            resultText: "content",
            isError: false
        )
        let contextRef = PreassemblyContextRef(
            scopeLabel: "project",
            sourceLabel: "CLAUDE.md",
            startLine: 1,
            endLine: 20,
            score: 0.92
        )
        let recovery = RecoveryMetadata(
            eventID: UUID(),
            triggerRound: 2,
            outcome: .finalAnswer
        )
        let msg = ChatMessage(
            id: UUID(),
            role: .assistant,
            content: "I will check the file.",
            createdAt: Date(),
            completedAt: Date(),
            toolCalls: [invocation],
            toolCallID: nil,
            displayContent: nil,
            preassemblyContexts: [contextRef],
            transportRoleOverride: nil,
            recoveryMetadata: recovery,
            payloadContentOverride: nil
        )

        let session = ChatSession(
            id: UUID(),
            title: "Test Session",
            titleGenerationState: .done,
            lastGeneratedTitle: "Test Session",
            createdAt: Date(),
            messages: [msg],
            targetIDs: [UUID()],
            mode: .edit
        )
        #expect(session.isLockedForSettingsChange == false)

        let encoder = JSONEncoder()
        let data = try encoder.encode(session)
        let decoded = try JSONDecoder().decode(ChatSession.self, from: data)

        #expect(decoded.id == session.id)
        #expect(decoded.title == "Test Session")
        #expect(decoded.mode == .edit)
        #expect(decoded.messages.count == 1)
        #expect(decoded.messages[0].role == .assistant)
        #expect(decoded.messages[0].toolCalls?.count == 1)
        #expect(decoded.messages[0].toolCalls?[0].name == "read_file")
        #expect(decoded.messages[0].preassemblyContexts?[0].sourceLabel == "CLAUDE.md")
        #expect(decoded.messages[0].recoveryMetadata?.outcome == .finalAnswer)
    }

    @Test("ChatSession locks after user message")
    func chatSessionLock() {
        var session = ChatSession(
            title: "Open Session",
            messages: [ChatMessage(role: .system, content: "system prompt")]
        )
        #expect(session.isLockedForSettingsChange == false)

        session.messages.append(ChatMessage(role: .user, content: "Hello"))
        #expect(session.isLockedForSettingsChange == true)
    }

    @Test("ExplorationTarget and ServerStatus Codable")
    func explorationTargetAndServerStatus() throws {
        let target = ExplorationTarget(id: UUID(), name: "Repo", path: "/path/to/repo")
        let targetData = try JSONEncoder().encode(target)
        let decodedTarget = try JSONDecoder().decode(ExplorationTarget.self, from: targetData)
        #expect(decodedTarget.name == "Repo")
        #expect(decodedTarget.path == "/path/to/repo")

        let status = ServerStatus.running
        let statusData = try JSONEncoder().encode(status)
        let decodedStatus = try JSONDecoder().decode(ServerStatus.self, from: statusData)
        #expect(decodedStatus == .running)
    }

    @Test("ToolOutcome initialization, equality, Hashable, and Codable")
    func toolOutcome() throws {
        let outcome1 = ToolOutcome(callID: "call_1", text: "Success", isError: false)
        let outcome2 = ToolOutcome(callID: "call_1", text: "Success", isError: false)
        let outcome3 = ToolOutcome(callID: "call_1", text: "Error: failed", isError: true)

        #expect(outcome1 == outcome2)
        #expect(outcome1 != outcome3)
        #expect(outcome1.callID == "call_1")
        #expect(outcome1.text == "Success")
        #expect(outcome1.isError == false)

        let outcomeSet: Set<ToolOutcome> = [outcome1, outcome2, outcome3]
        #expect(outcomeSet.count == 2)

        let encoded = try JSONEncoder().encode(outcome1)
        let decoded = try JSONDecoder().decode(ToolOutcome.self, from: encoded)
        #expect(decoded == outcome1)
    }
}
