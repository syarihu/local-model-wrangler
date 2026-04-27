import Foundation
import Yams

@MainActor
class ConfigService: ObservableObject {
    static let shared = ConfigService()

    @Published var config: ModelsConfig = ModelsConfig(models: [:])
    @Published var selectedModelID: String?
    @Published var lastError: String?

    private var configPath: URL

    init(configPath: URL? = nil) {
        let appSettings = AppSettingsService.shared
        let defaultPath = appSettings.modelsConfigURL
        self.configPath = configPath ?? defaultPath

        // If the new path doesn't exist, fall back to legacy path
        if !FileManager.default.fileExists(atPath: self.configPath.path) {
            let legacyPath = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("dotfiles/config/models.yaml")
            if FileManager.default.fileExists(atPath: legacyPath.path) {
                self.configPath = legacyPath
            }
        }

        _ = load()
    }

    func updateConfigPath(_ newPath: URL) {
        configPath = newPath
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

    func addModel(id: String, model: ModelConfig) {
        config.models[id] = model
        _ = save()
    }

    func deleteModel(id: String) {
        config.models.removeValue(forKey: id)
        if selectedModelID == id {
            selectedModelID = config.models.keys.sorted().first
            if let newID = selectedModelID {
                UserDefaults.standard.set(newID, forKey: "selectedModelID")
            }
        }
        _ = save()
    }

    func duplicateModel(id: String) -> String? {
        guard let original = config.models[id] else { return nil }
        var newModel = original
        newModel.name = "\(original.name) (コピー)"
        let newID = "\(id)_copy_\(Int(Date().timeIntervalSince1970))"
        config.models[newID] = newModel
        _ = save()
        return newID
    }

    // MARK: - Selection

    func selectModel(_ id: String?) {
        selectedModelID = id
        if let id = id {
            UserDefaults.standard.set(id, forKey: "selectedModelID")
        }
    }

    func selectedModel() -> ModelConfig? {
        guard let id = selectedModelID else { return nil }
        return config.models[id]
    }
}
