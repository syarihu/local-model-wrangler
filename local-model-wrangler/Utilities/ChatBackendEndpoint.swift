import Foundation

/// Resolves "where the in-app chat sends completions and as which model".
/// Extracted from ChatView so the CLI bridge can drive `ChatService` with the
/// exact same endpoint/model selection as the app UI.
@MainActor
enum ChatBackendEndpoint {
    /// The in-app chat connects directly to the backend (llama-server /
    /// mlx_lm.server) as OpenAI compatible. It does not go through the MLX
    /// Proxy (8888), which is Anthropic compatible (/v1/messages).
    static let serverPort = 8080

    static var serverEndpoint: String {
        "127.0.0.1:\(serverPort)"
    }

    /// nil while the chat LLM server is not running.
    static func activeServerURL() -> URL? {
        guard ProcessManager.shared.status == .running else { return nil }
        return URL(string: "http://\(serverEndpoint)/v1/chat/completions")
    }

    /// OpenAI-compatible base URL (`.../v1`) for external agents (Codex etc.),
    /// or nil while the chat server is not running. The agent appends paths
    /// like `/chat/completions` itself, so this stops at `/v1`.
    static func openAIBaseURL() -> String? {
        guard ProcessManager.shared.status == .running else { return nil }
        return "http://\(serverEndpoint)/v1"
    }

    /// Anthropic-compatible base URL for Claude Code, served by the proxy, or
    /// nil while the proxy is not running.
    static func anthropicBaseURL() -> String? {
        guard ProcessManager.shared.anthropicProxyRunning else { return nil }
        return "http://127.0.0.1:\(CommandLineBuilder.mlxProxyPort)"
    }

    /// mlx_lm.server requires an identifier matching the --model argument given
    /// at startup, so prefer hfRepo or modelPath.
    static func modelIdentifier() -> String {
        guard let model = ConfigService.shared.selectedModel() else { return "default" }
        if let hfRepo = model.hfRepo, !hfRepo.isEmpty {
            return hfRepo
        }
        if let modelPath = model.modelPath, !modelPath.isEmpty {
            return PathResolver.expandTilde(modelPath)
        }
        return model.id
    }
}
