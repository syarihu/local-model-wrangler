import Foundation
import Model
@testable import ServerManagement
import Storage
import Testing

@Suite("ServerManagement Tests")
struct ServerManagementTests {
    @Test("CommandLineBuilder builds llama arguments correctly")
    @MainActor
    func llamaArguments() {
        var model = ModelConfig(id: "test-llama", name: "Test Llama")
        model.modelPath = "~/models/llama-3.gguf"
        model.ngl = 99
        model.ctxSize = 8192
        model.flashAttn = true
        model.batchSize = 512
        model.temp = 0.7

        let args = CommandLineBuilder.buildLlamaArguments(for: model)
        #expect(args.contains("--port"))
        #expect(args.contains("8080"))
        #expect(args.contains("-ngl"))
        #expect(args.contains("99"))
        #expect(args.contains("-c"))
        #expect(args.contains("8192"))
        #expect(args.contains("--flash-attn"))
        #expect(args.contains("-b"))
        #expect(args.contains("512"))
        #expect(args.contains("--temp"))
        #expect(args.contains("0.7"))

        model.modelDraft = "~/models/draft.gguf"
        model.specType = "draft-dflash2"
        model.specDraftNMax = 15
        model.specDraftPMin = 0.0
        model.specDraftSampling = "probabilistic"
        model.reasoningEffort = "low"
        model.chatTemplateArgs = "{\"reasoning_effort\":\"low\"}"
        let specArgs = CommandLineBuilder.buildLlamaArguments(for: model)
        #expect(specArgs.contains("--spec-type"))
        #expect(specArgs.contains("draft-dflash2"))
        #expect(specArgs.contains("--spec-draft-sampling"))
        #expect(specArgs.contains("probabilistic"))
        #expect(specArgs.contains("--reasoning-effort"))
        #expect(specArgs.contains("low"))
        #expect(specArgs.contains("--chat-template-kwargs"))
    }

    @Test("The health URL is the proxy's whenever the proxy is used", arguments: [
        ("llama", false, "http://localhost:8080/health"),
        ("llama", true, "http://localhost:8888/health"),
        ("mlx", false, "http://localhost:8080/v1/models"),
        ("mlx", true, "http://localhost:8888/health")
    ])
    @MainActor
    func healthCheckURL(backend: String, useProxy: Bool, expected: String) {
        var model = ModelConfig(id: "test", name: "Test")
        model.backend = backend
        #expect(CommandLineBuilder.healthCheckURL(for: model, useMLXProxy: useProxy) == expected)
    }

    @Test("KV cache types default to q8_0 and respect explicit values")
    @MainActor
    func llamaKVCacheTypes() throws {
        var model = ModelConfig(id: "test-kv", name: "Test KV")
        model.modelPath = "~/models/llama-3.gguf"
        model.ctxCheckpoints = 4

        func value(after flag: String) throws -> String {
            let args = CommandLineBuilder.buildLlamaArguments(for: model)
            let index = try #require(args.firstIndex(of: flag))
            return args[index + 1]
        }

        #expect(try value(after: "-ctk") == "q8_0")
        #expect(try value(after: "-ctv") == "q8_0")

        model.ctk = "f16"
        model.ctv = "f16"
        #expect(try value(after: "-ctk") == "f16")
        #expect(try value(after: "-ctv") == "f16")
    }

    @Test("Embedding server offloads to the GPU only when selected", arguments: [
        (EmbeddingDevice.gpu, "99"),
        (EmbeddingDevice.cpu, "0")
    ])
    func embeddingServerDevice(device: EmbeddingDevice, expected: String) throws {
        let args = EmbeddingServerService.launchArguments(modelPath: "/tmp/embed.gguf", device: device)
        let index = try #require(args.firstIndex(of: "--n-gpu-layers"))
        #expect(args[index + 1] == expected)
    }

    @Test("CommandLineBuilder builds MLX arguments correctly")
    @MainActor
    func mLXArguments() {
        var model = ModelConfig(id: "test-mlx", name: "Test MLX")
        model.backend = "mlx"
        model.hfRepo = "mlx-community/Qwen2.5-7B"
        model.temp = 0.5
        model.topP = 0.9

        let args = CommandLineBuilder.buildMLXArguments(for: model)
        #expect(args.contains("--model"))
        #expect(args.contains("mlx-community/Qwen2.5-7B"))
        #expect(args.contains("--port"))
        #expect(args.contains("8080"))
        #expect(args.contains("--temp"))
        #expect(args.contains("0.5"))
        #expect(args.contains("--top-p"))
        #expect(args.contains("0.9"))
    }

    @Test("BackendStatsService tracks turn tokens and throughput")
    @MainActor
    func backendStatsService() {
        let stats = BackendStatsService()
        stats.startTurn()
        #expect(stats.turnOutputTokens == 0)
        #expect(stats.displayedTotalContext == 0)

        stats.recordOutputTokens(count: 10)
        #expect(stats.turnOutputTokens == 10)
        #expect(stats.displayedTotalContext == 10)

        stats.setUsage(promptTokens: 100, completionTokens: 10, totalTokens: 110)
        #expect(stats.displayedTotalContext == 110)
    }

    @Test("ServerHealthMonitor lifecycle")
    @MainActor
    func serverHealthMonitor() {
        let monitor = ServerHealthMonitor()
        monitor.startMonitoring(id: "test-server", url: "http://127.0.0.1:9999/health") { _ in }
        monitor.stopMonitoring(id: "test-server")
        monitor.stopAll()
    }

    @Test("The command preview keeps a value one literal argument", arguments: [
        "=ls",
        "a'\u{301};false;'",
        "it's",
        "a b",
        "$HOME"
    ])
    @MainActor
    func commandArgumentStaysLiteral(value: String) throws {
        var model = ModelConfig(id: "test-mlx", name: "Test MLX")
        model.backend = "mlx"
        model.hfRepo = value

        let command = "/usr/bin/printf '%s\\0' "
            + CommandLineBuilder.buildCommand(for: model, sandboxEnabled: false, useMLXProxy: false)
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-f", "-c", command]
        process.standardOutput = pipe
        try process.run()
        let data = try pipe.fileHandleForReading.readToEnd() ?? Data()
        process.waitUntilExit()

        // Compare bytes: `String ==` treats canonically equivalent text as equal.
        let words = data.split(separator: 0, omittingEmptySubsequences: false).dropLast().map { Array($0) }
        let expected = [CommandLineBuilder.mlxServerPath.path] + CommandLineBuilder.buildMLXArguments(for: model)
        #expect(process.terminationStatus == 0, "\(value)")
        #expect(words == expected.map { Array($0.utf8) }, "\(value)")
    }

    @Test("Ordinary values are quoted as before", arguments: [
        ("org/Qwen2.5-7B", "org/Qwen2.5-7B"),
        ("/m/a+b@c", "'/m/a+b@c'"),
        ("key=value", "key=value"),
        ("a b", "'a b'")
    ])
    @MainActor
    func commandQuotingOfOrdinaryValues(value: String, quoted: String) {
        var model = ModelConfig(id: "test-mlx", name: "Test MLX")
        model.backend = "mlx"
        model.hfRepo = value

        let command = CommandLineBuilder.buildCommand(for: model, sandboxEnabled: false, useMLXProxy: false)
        #expect(command.hasSuffix(" --model \(quoted) --port 8080"), "\(command)")
    }
}
