import Foundation
import Yams

@MainActor
class ConfigService: ObservableObject {
    static let shared = ConfigService()

    @Published var config: ModelsConfig = .init(models: [:])
    @Published var selectedModelID: String?
    @Published var lastError: String?

    private var configPath: URL

    init(configPath: URL? = nil) {
        let appSettings = AppSettingsService.shared
        let defaultPath = appSettings.modelsConfigURL
        self.configPath = configPath ?? defaultPath
        _ = load()
    }

    // MARK: - Load

    @discardableResult
    func load() -> Bool {
        do {
            let content = try String(contentsOf: configPath, encoding: .utf8)
            let yamlNode = try Yams.load(yaml: content)

            if let dict = yamlNode as? [String: Any],
               let modelsDict = dict["models"] as? [String: [String: Any]] {
                var models: [String: ModelConfig] = [:]
                for (key, value) in modelsDict {
                    if let model = ModelConfig(yamlDict: value, id: key) {
                        models[key] = model
                    }
                }
                config = ModelsConfig(models: models)

                if let savedID = UserDefaults.standard.string(forKey: "selectedModelID"),
                   models.keys.contains(savedID) {
                    selectedModelID = savedID
                } else if !models.isEmpty {
                    selectedModelID = models.keys.sorted().first
                }
            }

            lastError = nil
            return true
        } catch {
            lastError = "設定ファイルの読み込みに失敗しました: \(error.localizedDescription)"
            return false
        }
    }

    // MARK: - Save

    @discardableResult
    func save() -> Bool {
        do {
            var root: [String: Any] = [:]
            var modelsDict: [String: [String: Any]] = [:]

            for (key, model) in config.models.sorted(by: { $0.key < $1.key }) {
                var m: [String: Any] = [:]
                m["name"] = model.name
                if let v = model.backend { m["backend"] = v }
                if let v = model.modelPath { m["model_path"] = v }
                if let v = model.hfRepo { m["hf_repo"] = v }
                if let v = model.alias { m["alias"] = v }
                if let v = model.chatTemplateFile { m["chat_template_file"] = v }
                if let v = model.chatTemplateArgs { m["chat_template_args"] = v }
                if let v = model.trustRemoteCode { m["trust_remote_code"] = v }
                m["ctx_size"] = model.ctxSize
                if let v = model.batchSize { m["batch_size"] = v }
                if let v = model.ubatchSize { m["ubatch_size"] = v }
                m["ngl"] = model.ngl
                if model.flashAttn { m["flash_attn"] = true }
                if let v = model.ctxCheckpoints { m["ctx_checkpoints"] = v }
                if let v = model.ctk { m["ctk"] = v }
                if let v = model.ctv { m["ctv"] = v }
                if let v = model.numParallel { m["num_parallel"] = v }
                if let v = model.cacheRam { m["cache_ram"] = v }
                if let v = model.slots { m["slots"] = v }
                if let v = model.contBatching { m["cont_batching"] = v }
                if let v = model.temp { m["temp"] = v }
                if let v = model.topP { m["top_p"] = v }
                if let v = model.topK { m["top_k"] = v }
                if let v = model.minP { m["min_p"] = v }
                if let v = model.presencePenalty { m["presence_penalty"] = v }
                if let v = model.repeatPenalty { m["repeat_penalty"] = v }
                if let v = model.logitBias, !v.isEmpty { m["logit_bias"] = v }
                if let v = model.reasoning { m["reasoning"] = v }
                if let v = model.maxTokens { m["max_tokens"] = v }
                if let v = model.noMmproj { m["no_mmproj"] = v }
                if let v = model.specDefault { m["spec_default"] = v }
                if let v = model.specDraftNMax { m["spec_draft_n_max"] = v }
                if let v = model.specDraftPMin { m["spec_draft_p_min"] = v }
                if let v = model.specNgramModNMatch { m["spec_ngram_mod_n_match"] = v }
                if let v = model.specNgramModNMin { m["spec_ngram_mod_n_min"] = v }
                if let v = model.specNgramModNMax { m["spec_ngram_mod_n_max"] = v }
                modelsDict[key] = m
            }

            root["models"] = modelsDict

            let yamlString = try Yams.dump(object: root)
            try yamlString.write(to: configPath, atomically: true, encoding: .utf8)

            lastError = nil
            return true
        } catch {
            lastError = "設定ファイルの保存に失敗しました: \(error.localizedDescription)"
            return false
        }
    }

    // MARK: - CRUD

    @discardableResult
    func addModel(id: String, model: ModelConfig) -> Bool {
        // Invariant: the dict key and ModelConfig.id must always match.
        var m = model
        m.id = id
        let snapshot = config.models
        config.models[id] = m
        if !save() {
            config.models = snapshot
            return false
        }
        return true
    }

    @discardableResult
    func deleteModel(id: String) -> Bool {
        let snapshot = config.models
        let snapshotSelectedID = selectedModelID
        config.models.removeValue(forKey: id)
        if selectedModelID == id {
            // Go through selectModel to rewrite UserDefaults consistently.
            // (Passing nil also removes the key.)
            selectModel(config.models.keys.sorted().first)
        }
        if !save() {
            config.models = snapshot
            if selectedModelID != snapshotSelectedID {
                selectModel(snapshotSelectedID)
            }
            return false
        }
        return true
    }

    /// Returns the new ID only on success. On save failure, rolls back the in-memory state and returns `nil`.
    func duplicateModel(id: String) -> String? {
        guard let original = config.models[id] else { return nil }
        var newModel = original
        newModel.name = "\(original.name) (コピー)"
        let newID = "\(id)_copy_\(Int(Date().timeIntervalSince1970))"
        // Invariant: the dict key and ModelConfig.id must always match.
        newModel.id = newID
        let snapshot = config.models
        config.models[newID] = newModel
        if !save() {
            config.models = snapshot
            return nil
        }
        return newID
    }

    // MARK: - Selection

    func selectModel(_ id: String?) {
        selectedModelID = id
        if let id = id {
            UserDefaults.standard.set(id, forKey: "selectedModelID")
        } else {
            UserDefaults.standard.removeObject(forKey: "selectedModelID")
        }
    }

    func selectedModel() -> ModelConfig? {
        guard let id = selectedModelID else { return nil }
        return config.models[id]
    }
}
