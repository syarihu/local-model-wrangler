import Foundation
import Model

/// Live context-window / token-throughput stats for the chat backend.
///
/// - `maxContext`: model's total context window. Resolved lazily from
///   llama-server's `/props` endpoint or, when unavailable, the model's
///   HuggingFace-cached `config.json`.
/// - `displayedTotalContext`: best-effort estimate of "tokens currently in
///   the context". Authoritative when usage chunks arrive (`stream_options:
///   include_usage: true`); incremented per token between usage events.
/// - `turnOutputTokens`: tokens generated in the current user turn, across
///   all tool-call rounds.
/// - `tokensPerSecond`: derived from first→last token time within the turn.
@MainActor
public final class BackendStatsService: ObservableObject {
    public static let shared = BackendStatsService()

    @Published public var maxContext: Int?
    @Published public var displayedTotalContext: Int = 0
    @Published public var turnOutputTokens: Int = 0
    @Published public var firstTokenAt: Date?
    @Published public var lastTokenAt: Date?

    private var lastModelKey: String?

    public init() {}

    public var tokensPerSecond: Double? {
        guard let first = firstTokenAt,
              let last = lastTokenAt,
              turnOutputTokens > 1
        else { return nil }
        let elapsed = last.timeIntervalSince(first)
        guard elapsed > 0.05 else { return nil }
        return Double(turnOutputTokens - 1) / elapsed
    }

    // MARK: - Turn lifecycle

    public func startTurn() {
        turnOutputTokens = 0
        firstTokenAt = nil
        lastTokenAt = nil
    }

    public func recordOutputToken() {
        recordOutputTokens(count: 1)
    }

    /// Adds the token count observed over a window in one shot. During
    /// streaming, the SSE receive loop buffers for ~30ms before calling this,
    /// compressing @Published firings from one-per-token to one-per-flush.
    public func recordOutputTokens(count: Int) {
        guard count > 0 else { return }
        let now = Date()
        if firstTokenAt == nil { firstTokenAt = now }
        lastTokenAt = now
        turnOutputTokens += count
        displayedTotalContext += count
    }

    public func setUsage(promptTokens: Int, completionTokens _: Int, totalTokens: Int) {
        // `totalTokens` is authoritative for the just-completed request and
        // matches the full prompt + completion at that point in time, so we
        // overwrite our running estimate with it.
        displayedTotalContext = totalTokens
        _ = promptTokens
    }

    // MARK: - Max context resolution

    /// Resolve and cache `maxContext` for the current model. Cheap (returns
    /// immediately if already cached for the same model), so safe to call on
    /// every send.
    public func refreshMaxContext(serverURL: URL, model: ModelConfig?) async {
        let key = modelKey(for: model)
        if maxContext != nil, lastModelKey == key { return }

        if let nCtx = await fetchLlamaProps(serverURL: serverURL) {
            maxContext = nCtx
            lastModelKey = key
            return
        }
        if let model, let nCtx = readModelConfig(model: model) {
            maxContext = nCtx
            lastModelKey = key
            return
        }
        // Couldn't resolve — leave nil so the UI suppresses the context panel.
        maxContext = nil
        lastModelKey = key
    }

    private func modelKey(for model: ModelConfig?) -> String {
        if let model { return model.hfRepo ?? model.modelPath ?? model.id }
        return "<none>"
    }

    private func fetchLlamaProps(serverURL: URL) async -> Int? {
        guard var components = URLComponents(url: serverURL, resolvingAgainstBaseURL: false) else { return nil }
        components.path = "/props"
        components.query = nil
        guard let url = components.url else { return nil }

        var request = URLRequest(url: url)
        request.timeoutInterval = 2.0
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { return nil }
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            if let settings = json["default_generation_settings"] as? [String: Any],
               let nCtx = settings["n_ctx"] as? Int {
                return nCtx
            }
            if let nCtx = json["n_ctx"] as? Int {
                return nCtx
            }
            return nil
        } catch {
            return nil
        }
    }

    private func readModelConfig(model: ModelConfig) -> Int? {
        if let hfRepo = model.hfRepo, !hfRepo.isEmpty,
           let nCtx = readHuggingFaceCacheConfig(hfRepo: hfRepo) {
            return nCtx
        }
        if let modelPath = model.modelPath, !modelPath.isEmpty {
            let expanded = (modelPath as NSString).expandingTildeInPath
            let url = URL(fileURLWithPath: expanded)
            let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if isDir,
               let nCtx = readConfigJSON(at: url.appendingPathComponent("config.json")) {
                return nCtx
            }
        }
        return nil
    }

    private func readHuggingFaceCacheConfig(hfRepo: String) -> Int? {
        let dirName = "models--" + hfRepo.replacingOccurrences(of: "/", with: "--")
        let cachePath = ("~/.cache/huggingface/hub/\(dirName)/snapshots" as NSString).expandingTildeInPath
        let cacheURL = URL(fileURLWithPath: cachePath)
        guard let snapshots = try? FileManager.default.contentsOfDirectory(
            at: cacheURL,
            includingPropertiesForKeys: nil
        ) else { return nil }
        for snapshot in snapshots {
            let configURL = snapshot.appendingPathComponent("config.json")
            if let nCtx = readConfigJSON(at: configURL) {
                return nCtx
            }
        }
        return nil
    }

    private func readConfigJSON(at url: URL) -> Int? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        guard let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        if let nCtx = json["max_position_embeddings"] as? Int { return nCtx }
        if let nCtx = json["max_sequence_length"] as? Int { return nCtx }
        if let nCtx = json["max_seq_len"] as? Int { return nCtx }
        if let nCtx = json["n_positions"] as? Int { return nCtx }
        return nil
    }
}
