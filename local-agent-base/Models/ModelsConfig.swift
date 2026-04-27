import Foundation

// MARK: - Top-level config

struct ModelsConfig: Codable, Sendable {
    var models: [String: ModelConfig]

    enum CodingKeys: String, CodingKey {
        case models
    }
}

// MARK: - Individual model configuration

struct ModelConfig: Codable, Identifiable, Sendable {
    let id: String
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

    var isMLX: Bool { backend == "mlx" }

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
        maxTokens: Int? = nil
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
    }
}

// Custom init for YAML parsing (Yams returns [String: Any] trees)
extension ModelConfig {
    init?(yamlDict: [String: Any], id: String) {
        self.id = id

        self.name = yamlDict["name"] as? String ?? ""
        self.backend = yamlDict["backend"] as? String
        self.modelPath = yamlDict["model_path"] as? String
        self.hfRepo = yamlDict["hf_repo"] as? String
        self.alias = yamlDict["alias"] as? String
        self.chatTemplateFile = yamlDict["chat_template_file"] as? String
        self.chatTemplateArgs = yamlDict["chat_template_args"] as? String
        self.trustRemoteCode = yamlDict["trust_remote_code"] as? Bool

        if let v = yamlDict["ctx_size"] as? Int { ctxSize = v }
        self.batchSize = yamlDict["batch_size"] as? Int
        self.ubatchSize = yamlDict["ubatch_size"] as? Int

        if let v = yamlDict["ngl"] as? Int { ngl = v }
        self.flashAttn = yamlDict["flash_attn"] as? Bool ?? false

        self.ctxCheckpoints = yamlDict["ctx_checkpoints"] as? Int
        self.ctk = yamlDict["ctk"] as? String
        self.ctv = yamlDict["ctv"] as? String
        self.numParallel = yamlDict["num_parallel"] as? Int
        self.slots = yamlDict["slots"] as? Bool

        self.contBatching = yamlDict["cont_batching"] as? Bool

        self.temp = yamlDict.doubleValue("temp")
        self.topP = yamlDict.doubleValue("top_p")
        self.topK = yamlDict["top_k"] as? Int
        self.minP = yamlDict.doubleValue("min_p")
        self.presencePenalty = yamlDict.doubleValue("presence_penalty")
        self.repeatPenalty = yamlDict.doubleValue("repeat_penalty")

        if let arr = yamlDict["logit_bias"] as? [Any] {
            self.logitBias = arr.compactMap { $0 as? String }
        }

        self.reasoning = yamlDict["reasoning"] as? String
        self.maxTokens = yamlDict["max_tokens"] as? Int
    }
}

private extension Dictionary where Key == String, Value == Any {
    func doubleValue(_ key: String) -> Double? {
        if let v = self[key] as? Double { return v }
        if let v = self[key] as? Int { return Double(v) }
        return nil
    }
}

