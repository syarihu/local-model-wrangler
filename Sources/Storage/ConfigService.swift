import Foundation
import Model
import Utility
import Yams

public enum ConfigError: LocalizedError, Equatable, Sendable {
    case loadFailed(String)
    case saveFailed(String)
    case modelAlreadyExists(String)
    case modelNotFound(String)

    /// Localization hook. The app target installs an `L10n`-backed renderer at
    /// launch; this module can't reach the app's string catalog, so it ships the
    /// English text below as the fallback. Returning `nil` from the provider (for a
    /// case with no catalog entry) also falls through to English.
    public nonisolated(unsafe) static var messageProvider: (@Sendable (ConfigError) -> String?)?

    public var errorDescription: String? {
        if let localized = Self.messageProvider?(self) { return localized }
        switch self {
        case let .loadFailed(msg): return "Failed to load models.yaml: \(msg)"
        case let .saveFailed(msg): return "Failed to save models.yaml: \(msg)"
        case let .modelAlreadyExists(id): return "Model '\(id)' already exists"
        case let .modelNotFound(id): return "Model '\(id)' not found"
        }
    }
}

@MainActor
public final class ConfigService: ObservableObject {
    public static var shared: ConfigService {
        get {
            if let instance = _shared { return instance }
            let instance = if let provider = defaultSettingsProvider?() {
                ConfigService(settingsProvider: provider)
            } else {
                ConfigService(configPath: PathResolver.modelsConfigURL(for: AppSettings.default))
            }
            _shared = instance
            return instance
        }
        set {
            _shared = newValue
        }
    }

    private static var _shared: ConfigService?

    /// Settings source used when `shared` has to create the instance itself.
    ///
    /// Without this the lazy path falls back to `AppSettings.default`, so any access
    /// before the app assigns `ConfigService.shared` would read and write the default
    /// `~/.local-model-wrangler` tree even when the user moved `base_directory`.
    /// The app installs this at launch, which makes `shared` correct regardless of
    /// who touches it first.
    public nonisolated(unsafe) static var defaultSettingsProvider: (@MainActor @Sendable () -> any AppSettingsProviding)?

    @Published public var config: ModelsConfig = .init(models: [:])
    @Published public var selectedModelID: String?
    @Published public var lastError: String?

    private let settingsProvider: (any AppSettingsProviding)?
    private var configPath: URL

    public init(configPath: URL? = nil, settingsProvider: (any AppSettingsProviding)? = nil) {
        self.settingsProvider = settingsProvider
        let defaultPath = settingsProvider?.modelsConfigURL ?? PathResolver.modelsConfigURL(for: AppSettings.default)
        self.configPath = configPath ?? defaultPath
        _ = load()
    }

    // MARK: - Load

    @discardableResult
    public func load() -> Bool {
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
                let order = Self.parseModelOrder(yaml: content, knownKeys: Set(models.keys))
                config = ModelsConfig(models: models, order: order)

                if let savedID = UserDefaults.standard.string(forKey: "selectedModelID"),
                   models.keys.contains(savedID) {
                    selectedModelID = savedID
                } else if !models.isEmpty {
                    selectedModelID = displayOrderedModelIDs().first
                }
            }

            lastError = nil
            return true
        } catch {
            lastError = ConfigError.loadFailed(error.localizedDescription).errorDescription
            return false
        }
    }

    // MARK: - Save

    @discardableResult
    public func save() -> Bool {
        do {
            // Preserve the on-disk model order: write in `config.order`, with any
            // keys not yet tracked appended (sorted, for determinism). Building a
            // Yams `Node` mapping and serializing with `sortKeys: false` keeps that
            // top-level order; per-model fields are inserted alphabetically to match
            // the previous (Yams default-sorted) output and minimize file churn.
            var modelPairs: [(Node, Node)] = []

            for key in orderedKeysForSave() {
                guard let model = config.models[key] else { continue }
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
                if let v = model.reasoningEffort { m["reasoning_effort"] = v }
                if let v = model.noReasoningPreserve { m["no_reasoning_preserve"] = v }
                if let v = model.maxTokens { m["max_tokens"] = v }
                if let v = model.noMmproj { m["no_mmproj"] = v }
                if let v = model.modelDraft { m["model_draft"] = v }
                if let v = model.specType { m["spec_type"] = v }
                if let v = model.specDefault { m["spec_default"] = v }
                if let v = model.specDraftNMax { m["spec_draft_n_max"] = v }
                if let v = model.specDraftPMin { m["spec_draft_p_min"] = v }
                if let v = model.specDraftSampling { m["spec_draft_sampling"] = v }
                if let v = model.specNgramModNMatch { m["spec_ngram_mod_n_match"] = v }
                if let v = model.specNgramModNMin { m["spec_ngram_mod_n_min"] = v }
                if let v = model.specNgramModNMax { m["spec_ngram_mod_n_max"] = v }

                let fieldPairs: [(Node, Node)] = m.sorted { $0.key < $1.key }
                    .map { (Node($0.key, Tag(.str)), Self.yamlNode(from: $0.value)) }
                modelPairs.append((Node(key, Tag(.str)), Node.mapping(Node.Mapping(fieldPairs))))
            }

            let root = Node.mapping(Node.Mapping([(Node("models", Tag(.str)), Node.mapping(Node.Mapping(modelPairs)))]))
            let yamlString = try Yams.serialize(node: root, sortKeys: false)
            try yamlString.write(to: configPath, atomically: true, encoding: .utf8)

            lastError = nil
            return true
        } catch {
            lastError = ConfigError.saveFailed(error.localizedDescription).errorDescription
            return false
        }
    }

    // MARK: - Ordering

    /// Keys in the order they should be written to disk: the tracked `config.order`
    /// first (skipping any deleted models), then any models not yet present in the
    /// order array, appended in sorted order for determinism.
    public func orderedKeysForSave() -> [String] {
        var result = config.order.filter { config.models[$0] != nil }
        let seen = Set(result)
        for key in config.models.keys.sorted() where !seen.contains(key) {
            result.append(key)
        }
        return result
    }

    /// Model IDs in the order they should be displayed in the UI, honoring the
    /// user's `modelListSortOrder` preference. `.configOrder` mirrors the on-disk
    /// order; `.alphabetical` sorts by display name (case-insensitive).
    public func displayOrderedModelIDs() -> [String] {
        let sortOrder = settingsProvider?.settings.modelListSortOrder ?? .configOrder
        switch sortOrder {
        case .configOrder:
            return orderedKeysForSave()
        case .alphabetical:
            return config.models.keys.sorted { lhs, rhs in
                let lhsName = config.models[lhs]?.name ?? lhs
                let rhsName = config.models[rhs]?.name ?? rhs
                return lhsName.localizedCaseInsensitiveCompare(rhsName) == .orderedAscending
            }
        }
    }

    /// Parse the top-level `models:` mapping in document order. Yams' `load` returns
    /// an unordered dictionary, so a second `compose` pass is used purely to recover
    /// the key order. Keys not present in `knownKeys` (failed to parse) are skipped;
    /// any known key missing from the document is appended (sorted) defensively.
    public static func parseModelOrder(yaml: String, knownKeys: Set<String>) -> [String] {
        var order: [String] = []
        if let root = try? Yams.compose(yaml: yaml),
           let modelsMapping = root["models"]?.mapping {
            for (keyNode, _) in modelsMapping {
                if let key = keyNode.string, knownKeys.contains(key), !order.contains(key) {
                    order.append(key)
                }
            }
        }
        for key in knownKeys.sorted() where !order.contains(key) {
            order.append(key)
        }
        return order
    }

    /// Convert a model field value into a Yams `Node` via the library's representer.
    /// `.represented()` applies *conditional* quoting (e.g. a string `"123"` / `"true"`
    /// / `""` is emitted single-quoted so it reloads as a `String`, while plain
    /// strings like `q8_0` stay unquoted) — the same behavior the old
    /// `Yams.dump(object:)` path had. A hand-rolled `Node(value, Tag(.str))` does NOT
    /// quote ambiguous strings in Yams 6.2.1, so it would silently re-type
    /// number/bool-looking `name`/`alias` values on the next load (verified).
    private static func yamlNode(from value: Any) -> Node {
        switch value {
        case let v as Bool:
            return Node.scalar(v.represented())
        case let v as Int:
            return Node.scalar(v.represented())
        case let v as Double:
            return Node.scalar(v.represented())
        case let v as String:
            return Node.scalar(v.represented())
        case let v as [String]:
            return Node(v.map { Node.scalar($0.represented()) })
        default:
            return Node(String(describing: value), Tag(.str))
        }
    }

    // MARK: - CRUD

    @discardableResult
    public func addModel(id: String, model: ModelConfig) -> Bool {
        // Invariant: the dict key and ModelConfig.id must always match.
        var m = model
        m.id = id
        let snapshot = config
        config.models[id] = m
        // New models go to the end of the config-file order.
        if !config.order.contains(id) {
            config.order.append(id)
        }
        if !save() {
            config = snapshot
            return false
        }
        return true
    }

    @discardableResult
    public func deleteModel(id: String) -> Bool {
        let snapshot = config
        let snapshotSelectedID = selectedModelID
        config.models.removeValue(forKey: id)
        config.order.removeAll { $0 == id }
        if selectedModelID == id {
            // Go through selectModel to rewrite UserDefaults consistently.
            // (Passing nil also removes the key.)
            selectModel(displayOrderedModelIDs().first)
        }
        if !save() {
            config = snapshot
            if selectedModelID != snapshotSelectedID {
                selectModel(snapshotSelectedID)
            }
            return false
        }
        return true
    }

    /// Returns the new ID only on success. On save failure, rolls back the in-memory state and returns `nil`.
    public func duplicateModel(id: String, nameFormatter: ((String) -> String)? = nil) -> String? {
        guard let original = config.models[id] else { return nil }
        var newModel = original
        let format = nameFormatter ?? { "\($0) (Copy)" }
        newModel.name = format(original.name)
        let newID = "\(id)_copy_\(Int(Date().timeIntervalSince1970))"
        // Invariant: the dict key and ModelConfig.id must always match.
        newModel.id = newID
        let snapshot = config
        config.models[newID] = newModel
        // Place the copy right after the original in the config-file order.
        if let idx = config.order.firstIndex(of: id) {
            config.order.insert(newID, at: idx + 1)
        } else {
            config.order.append(newID)
        }
        if !save() {
            config = snapshot
            return nil
        }
        return newID
    }

    /// Apply an edited model, optionally changing its ID. On a pure field edit
    /// (`newID == oldID`) the entry is replaced in place. On an ID rename the old
    /// key is removed, the new one inserted **at the same position in `config.order`**
    /// (so the model keeps its config-file slot instead of jumping to the end), and
    /// the current selection follows the rename. Saves with full rollback on
    /// failure. The caller is responsible for validating that `newID` is non-empty
    /// and not already taken.
    @discardableResult
    public func updateModel(oldID: String, newID: String, model: ModelConfig) -> Bool {
        let snapshot = config
        let snapshotSelectedID = selectedModelID
        // Invariant: the dict key and ModelConfig.id must always match.
        var updated = model
        updated.id = newID
        if newID == oldID {
            config.models[oldID] = updated
        } else {
            config.models.removeValue(forKey: oldID)
            config.models[newID] = updated
            if let idx = config.order.firstIndex(of: oldID) {
                config.order[idx] = newID
            } else if !config.order.contains(newID) {
                config.order.append(newID)
            }
            if selectedModelID == oldID {
                selectModel(newID)
            }
        }
        if !save() {
            config = snapshot
            if selectedModelID != snapshotSelectedID {
                selectModel(snapshotSelectedID)
            }
            return false
        }
        return true
    }

    // MARK: - Selection

    public func selectModel(_ id: String?) {
        selectedModelID = id
        if let id = id {
            UserDefaults.standard.set(id, forKey: "selectedModelID")
        } else {
            UserDefaults.standard.removeObject(forKey: "selectedModelID")
        }
    }

    public func selectedModel() -> ModelConfig? {
        guard let id = selectedModelID else { return nil }
        return config.models[id]
    }
}
