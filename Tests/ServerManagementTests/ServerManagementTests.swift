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
}
