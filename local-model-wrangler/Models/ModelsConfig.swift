import Foundation

// MARK: - Top-level config

struct ModelsConfig: Codable {
    var models: [String: ModelConfig]
    /// Model IDs in the order they appear in `models.yaml`. `models` is an unordered
    /// dictionary, so this array is the source of truth for "config file order".
    /// Not part of `CodingKeys` (managed by `ConfigService` during YAML load/save),
    /// so it carries a default to keep the synthesized `Codable` happy.
    var order: [String] = []

    enum CodingKeys: String, CodingKey {
        case models
    }
}

// MARK: - Individual model configuration

struct ModelConfig: Codable, Identifiable {
    var id: String
    var name: String
    var backend: String?
    var modelPath: String?
    var hfRepo: String?
    var alias: String?
    var chatTemplateFile: String?
    var chatTemplateArgs: String?
    var trustRemoteCode: Bool?
    var ctxSize: Int = 2048
    var batchSize: Int?
    var ubatchSize: Int?
    var ngl: Int = 99
    var flashAttn: Bool = false
    var ctxCheckpoints: Int?
    var ctk: String?
    var ctv: String?
    var numParallel: Int?
    var cacheRam: Int?
    var slots: Bool?
    var contBatching: Bool?
    var temp: Double?
    var topP: Double?
    var topK: Int?
    var minP: Double?
    var presencePenalty: Double?
    var repeatPenalty: Double?
    var logitBias: [String]?
    var reasoning: String?
    var maxTokens: Int?

    // Speculative decoding (MTP)
    var noMmproj: Bool?
    var specDefault: Bool?
    var specDraftNMax: Int?
    var specDraftPMin: Double?
    var specNgramModNMatch: Int?
    var specNgramModNMin: Int?
    var specNgramModNMax: Int?

    var isMLX: Bool {
        backend == "mlx"
    }

    init(
        id: String,
        name: String = "",
        backend: String? = nil,
        modelPath: String? = nil,
        hfRepo: String? = nil,
        alias: String? = nil,
        chatTemplateFile: String? = nil,
        chatTemplateArgs: String? = nil,
        trustRemoteCode: Bool? = nil,
        ctxSize: Int = 2048,
        batchSize: Int? = nil,
        ubatchSize: Int? = nil,
        ngl: Int = 99,
        flashAttn: Bool = false,
        ctxCheckpoints: Int? = nil,
        ctk: String? = nil,
        ctv: String? = nil,
        numParallel: Int? = nil,
        cacheRam: Int? = nil,
        slots: Bool? = nil,
        contBatching: Bool? = nil,
        temp: Double? = nil,
        topP: Double? = nil,
        topK: Int? = nil,
        minP: Double? = nil,
        presencePenalty: Double? = nil,
        repeatPenalty: Double? = nil,
        logitBias: [String]? = nil,
        reasoning: String? = nil,
        maxTokens: Int? = nil,
        noMmproj: Bool? = nil,
        specDefault: Bool? = nil,
        specDraftNMax: Int? = nil,
        specDraftPMin: Double? = nil,
        specNgramModNMatch: Int? = nil,
        specNgramModNMin: Int? = nil,
        specNgramModNMax: Int? = nil
    ) {
        self.id = id
        self.name = name
        self.backend = backend
        self.modelPath = modelPath
        self.hfRepo = hfRepo
        self.alias = alias
        self.chatTemplateFile = chatTemplateFile
        self.chatTemplateArgs = chatTemplateArgs
        self.trustRemoteCode = trustRemoteCode
        self.ctxSize = ctxSize
        self.batchSize = batchSize
        self.ubatchSize = ubatchSize
        self.ngl = ngl
        self.flashAttn = flashAttn
        self.ctxCheckpoints = ctxCheckpoints
        self.ctk = ctk
        self.ctv = ctv
        self.numParallel = numParallel
        self.cacheRam = cacheRam
        self.slots = slots
        self.contBatching = contBatching
        self.temp = temp
        self.topP = topP
        self.topK = topK
        self.minP = minP
        self.presencePenalty = presencePenalty
        self.repeatPenalty = repeatPenalty
        self.logitBias = logitBias
        self.reasoning = reasoning
        self.maxTokens = maxTokens
        self.noMmproj = noMmproj
        self.specDefault = specDefault
        self.specDraftNMax = specDraftNMax
        self.specDraftPMin = specDraftPMin
        self.specNgramModNMatch = specNgramModNMatch
        self.specNgramModNMin = specNgramModNMin
        self.specNgramModNMax = specNgramModNMax
    }

    enum CodingKeys: String, CodingKey {
        case id = "__id__"
        case name
        case backend
        case modelPath = "model_path"
        case hfRepo = "hf_repo"
        case alias
        case chatTemplateFile = "chat_template_file"
        case chatTemplateArgs = "chat_template_args"
        case trustRemoteCode = "trust_remote_code"
        case ctxSize = "ctx_size"
        case batchSize = "batch_size"
        case ubatchSize = "ubatch_size"
        case ngl
        case flashAttn = "flash_attn"
        case ctxCheckpoints = "ctx_checkpoints"
        case ctk
        case ctv
        case numParallel = "num_parallel"
        case cacheRam = "cache_ram"
        case slots
        case contBatching = "cont_batching"
        case temp
        case topP = "top_p"
        case topK = "top_k"
        case minP = "min_p"
        case presencePenalty = "presence_penalty"
        case repeatPenalty = "repeat_penalty"
        case logitBias = "logit_bias"
        case reasoning
        case maxTokens = "max_tokens"
        case noMmproj = "no_mmproj"
        case specDefault = "spec_default"
        case specDraftNMax = "spec_draft_n_max"
        case specDraftPMin = "spec_draft_p_min"
        case specNgramModNMatch = "spec_ngram_mod_n_match"
        case specNgramModNMin = "spec_ngram_mod_n_min"
        case specNgramModNMax = "spec_ngram_mod_n_max"
    }
}

/// Custom init for YAML parsing (Yams returns [String: Any] trees)
extension ModelConfig {
    init?(yamlDict: [String: Any], id: String) {
        self.id = id

        name = yamlDict["name"] as? String ?? ""
        backend = yamlDict["backend"] as? String
        modelPath = yamlDict["model_path"] as? String
        hfRepo = yamlDict["hf_repo"] as? String
        alias = yamlDict["alias"] as? String
        chatTemplateFile = yamlDict["chat_template_file"] as? String
        chatTemplateArgs = yamlDict["chat_template_args"] as? String
        trustRemoteCode = yamlDict["trust_remote_code"] as? Bool

        if let v = yamlDict["ctx_size"] as? Int { ctxSize = v }
        batchSize = yamlDict["batch_size"] as? Int
        ubatchSize = yamlDict["ubatch_size"] as? Int

        if let v = yamlDict["ngl"] as? Int { ngl = v }
        flashAttn = yamlDict["flash_attn"] as? Bool ?? false

        ctxCheckpoints = yamlDict["ctx_checkpoints"] as? Int
        ctk = yamlDict["ctk"] as? String
        ctv = yamlDict["ctv"] as? String
        numParallel = yamlDict["num_parallel"] as? Int
        cacheRam = yamlDict["cache_ram"] as? Int
        slots = yamlDict["slots"] as? Bool

        contBatching = yamlDict["cont_batching"] as? Bool

        temp = yamlDict.doubleValue("temp")
        topP = yamlDict.doubleValue("top_p")
        topK = yamlDict["top_k"] as? Int
        minP = yamlDict.doubleValue("min_p")
        presencePenalty = yamlDict.doubleValue("presence_penalty")
        repeatPenalty = yamlDict.doubleValue("repeat_penalty")

        if let arr = yamlDict["logit_bias"] as? [Any] {
            logitBias = arr.compactMap { $0 as? String }
        }

        reasoning = yamlDict["reasoning"] as? String
        maxTokens = yamlDict["max_tokens"] as? Int

        noMmproj = yamlDict["no_mmproj"] as? Bool
        specDefault = yamlDict["spec_default"] as? Bool
        specDraftNMax = yamlDict["spec_draft_n_max"] as? Int
        specDraftPMin = yamlDict.doubleValue("spec_draft_p_min")
        specNgramModNMatch = yamlDict["spec_ngram_mod_n_match"] as? Int
        specNgramModNMin = yamlDict["spec_ngram_mod_n_min"] as? Int
        specNgramModNMax = yamlDict["spec_ngram_mod_n_max"] as? Int
    }
}

private extension Dictionary where Key == String, Value == Any {
    func doubleValue(_ key: String) -> Double? {
        if let v = self[key] as? Double { return v }
        if let v = self[key] as? Int { return Double(v) }
        return nil
    }
}
