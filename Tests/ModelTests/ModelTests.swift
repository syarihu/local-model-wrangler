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
        #expect(defaults.embeddingDevice == .gpu)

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

    @Test("AppSettings decode keeps unrelated fields when one field is invalid")
    func appSettingsDecodeIsFieldLocalized() throws {
        // `embedding_model_variant` holds an unknown enum value and
        // `max_tool_rounds` holds a type mismatch-free valid value. The invalid
        // field must fall back on its own without dragging the rest to default.
        let json = """
        {
          "embedding_model_variant": "NOT_A_REAL_VARIANT",
          "max_tool_rounds": 50,
          "base_directory": "/tmp/custom",
          "enable_code_auto_rag": false
        }
        """
        let decoded = try JSONDecoder().decode(AppSettings.self, from: Data(json.utf8))
        #expect(decoded.embeddingModelVariant == .q4kM)
        #expect(decoded.maxToolRounds == 50)
        #expect(decoded.baseDirectory == "/tmp/custom")
        #expect(decoded.enableCodeAutoRAG == false)

        // A type mismatch (string where Int is expected) is equally contained.
        let mismatch = """
        {
          "max_tool_rounds": "not-a-number",
          "base_directory": "/tmp/custom"
        }
        """
        let decodedMismatch = try JSONDecoder().decode(AppSettings.self, from: Data(mismatch.utf8))
        #expect(decodedMismatch.maxToolRounds == AppSettings.defaultMaxToolRounds)
        #expect(decodedMismatch.baseDirectory == "/tmp/custom")
    }

    @Test("AppSettings decodes embedding_device and falls back to GPU")
    func appSettingsEmbeddingDevice() throws {
        func decode(_ json: String) throws -> EmbeddingDevice {
            try JSONDecoder().decode(AppSettings.self, from: Data(json.utf8)).embeddingDevice
        }
        #expect(try decode(#"{"embedding_device": "cpu"}"#) == .cpu)
        #expect(try decode("{}") == .gpu)
        #expect(try decode(#"{"embedding_device": "tpu"}"#) == .gpu)
    }

    @Test("AppSettings decode clamps run_command knobs into range")
    func appSettingsDecodeClampsRunCommandKnobs() throws {
        let json = """
        {
          "run_command_tail_lines": -5,
          "run_command_error_line_cap": 9999,
          "run_command_log_retention_days": 99999
        }
        """
        let decoded = try JSONDecoder().decode(AppSettings.self, from: Data(json.utf8))
        #expect(decoded.runCommandTailLines == 0)
        #expect(decoded.runCommandErrorLineCap == 100)
        #expect(decoded.runCommandLogRetentionDays == 365)

        let upper = """
        {
          "run_command_tail_lines": 9999,
          "run_command_error_line_cap": -1,
          "run_command_log_retention_days": -30
        }
        """
        let decodedUpper = try JSONDecoder().decode(AppSettings.self, from: Data(upper.utf8))
        #expect(decodedUpper.runCommandTailLines == 500)
        #expect(decodedUpper.runCommandErrorLineCap == 0)
        #expect(decodedUpper.runCommandLogRetentionDays == 0)
    }

    @Test("AppSettings decode normalizes empty strings to nil")
    func appSettingsDecodeNormalizesEmptyStrings() throws {
        let json = """
        {
          "bench_slug": "",
          "auxiliary_last_start_failure_reason": ""
        }
        """
        let decoded = try JSONDecoder().decode(AppSettings.self, from: Data(json.utf8))
        #expect(decoded.benchSlug == nil)
        #expect(decoded.auxiliaryLastStartFailureReason == nil)

        let nonEmpty = """
        {
          "bench_slug": "bench-medium",
          "auxiliary_last_start_failure_reason": "boom"
        }
        """
        let decodedNonEmpty = try JSONDecoder().decode(AppSettings.self, from: Data(nonEmpty.utf8))
        #expect(decodedNonEmpty.benchSlug == "bench-medium")
        #expect(decodedNonEmpty.auxiliaryLastStartFailureReason == "boom")
    }

    @Test("AppSettings decode validates web_search_model")
    func appSettingsDecodeValidatesWebSearchModel() throws {
        for invalid in ["../evil", "foo/bar", "", "   ", "model?x=1", String(repeating: "a", count: 65)] {
            let data = try JSONEncoder().encode(["web_search_model": invalid])
            let decoded = try JSONDecoder().decode(AppSettings.self, from: data)
            #expect(decoded.webSearchModel == AppSettings.defaultWebSearchModel)
        }

        let validData = try JSONEncoder().encode(["web_search_model": "  gemini-2.5-pro  "])
        let decodedValid = try JSONDecoder().decode(AppSettings.self, from: validData)
        #expect(decodedValid.webSearchModel == "gemini-2.5-pro")
    }

    @Test("AppSettings.isValidWebSearchModelName accepts and rejects the expected shapes")
    func appSettingsIsValidWebSearchModelName() {
        #expect(AppSettings.isValidWebSearchModelName("gemini-2.5-flash"))
        #expect(AppSettings.isValidWebSearchModelName("model_name.v1"))
        #expect(!AppSettings.isValidWebSearchModelName(""))
        #expect(!AppSettings.isValidWebSearchModelName("   "))
        #expect(!AppSettings.isValidWebSearchModelName("../evil"))
        #expect(!AppSettings.isValidWebSearchModelName("a/b"))
        #expect(!AppSettings.isValidWebSearchModelName("a#b"))
        #expect(!AppSettings.isValidWebSearchModelName(String(repeating: "a", count: 65)))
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

@Suite("Turn exit reason")
struct TurnExitReasonTests {
    @Test("Every ending maps to a turn_done reason, and an unknown one is not complete")
    func turnDoneReasons() {
        let expected: [TurnExitReason: String] = [
            .maxRounds: "completed",
            .finalAnswer: "completed",
            .emptyResponse: "completed",
            .streamError: "error",
            .cancelled: "cancelled"
        ]
        #expect(expected.count == TurnExitReason.allCases.count)
        for reason in TurnExitReason.allCases {
            #expect(TurnExitReason.turnDoneReason(for: reason) == expected[reason])
        }
        #expect(TurnExitReason.turnDoneReason(for: nil) == "cancelled")
    }

    @Test("Raw values, which the logs carry, stay as they are")
    func rawValues() {
        #expect(TurnExitReason.allCases.map(\.rawValue) == [
            "max_rounds", "final_answer", "empty_response", "stream_error", "cancelled"
        ])
    }
}
