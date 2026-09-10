import Foundation

public enum StatusBarDisplayMode: String, Codable, CaseIterable, Sendable {
    case iconOnly = "icon_only"
    case iconAndDot = "icon_and_dot"
    case iconAndModelName = "icon_and_model_name"
}

/// UI language preference. `.system` follows the OS default (no override);
/// `.en` / `.ja` pin the app to that language. The selection is persisted in
/// settings.yaml and mirrored into `UserDefaults` `AppleLanguages`, which macOS
/// reads only at process launch — so a change takes effect after a restart.
public enum AppLanguage: String, Codable, CaseIterable, Sendable {
    case system
    case en
    case ja

    /// Value to write into `UserDefaults` `AppleLanguages`. `nil` means "remove the
    /// override" so the app follows the system language list.
    public var appleLanguagesValue: [String]? {
        switch self {
        case .system: nil
        case .en: ["en"]
        case .ja: ["ja"]
        }
    }
}

public enum SemanticSearchState: String, Codable, Sendable {
    case undecided // not yet proposed (default)
    case enabled // model downloaded + enabled
    case declined // user chose "don't use"
}

/// How the model list is ordered in the UI (model settings list, server-management
/// picker, status-bar submenu). This is a *display-only* preference; the on-disk
/// order in `models.yaml` is always preserved as-is.
public enum ModelListSortOrder: String, Codable, CaseIterable, Sendable {
    /// Show models in the exact order they appear in `models.yaml`.
    case configOrder = "config_order"
    /// Sort by display name (ascending, case-insensitive).
    case alphabetical
}

/// Tool definition filter for PoC #1.
public enum ToolBenchmarkMode: String, Codable, CaseIterable, Sendable {
    /// Send all tools (production behavior).
    case full
    /// Exploration core + Write/Edit. Excludes git/gh/MCP.
    case coreOnly = "core_only"
    /// Minimal: only read_file.
    case minimal
}

public enum EmbeddingModelVariant: String, Codable, CaseIterable, Sendable {
    case q4kM = "Q4_K_M"
    case q8 = "Q8_0"
    case q2k = "Q2_K"

    public var fileName: String {
        "embeddinggemma-300m-\(rawValue).gguf"
    }

    public var downloadURL: URL {
        URL(string: "https://huggingface.co/second-state/embeddinggemma-300m-GGUF/resolve/main/\(fileName)")!
    }
}

/// Opt-in state for the auxiliary LLM (title generation, future slash completion /
/// summarization). Kept exactly isomorphic to SemanticSearchState.
public enum AuxiliaryLLMState: String, Codable, Sendable {
    case undecided // not yet proposed (default)
    case enabled // model downloaded + enabled
    case declined // user chose "don't use"
}

/// Auxiliary LLM model variant.
public enum AuxiliaryModelVariant: String, Codable, CaseIterable, Sendable {
    case udQ4KXL = "UD-Q4_K_XL"
    case q5KM = "Q5_K_M"
    case q4kM1BExperimental = "1B-Q4_K_M-EXPERIMENTAL"

    public var serverAlias: String {
        switch self {
        case .udQ4KXL, .q5KM: "gemma-3-4b-it"
        case .q4kM1BExperimental: "gemma-3-1b-it"
        }
    }

    public var fileName: String {
        switch self {
        case .udQ4KXL: "gemma-3-4b-it-UD-Q4_K_XL.gguf"
        case .q5KM: "gemma-3-4b-it-Q5_K_M.gguf"
        case .q4kM1BExperimental: "gemma-3-1b-it-Q4_K_M.gguf"
        }
    }

    public var downloadURL: URL {
        let base: String
        switch self {
        case .udQ4KXL, .q5KM:
            base = "https://huggingface.co/unsloth/gemma-3-4b-it-GGUF/resolve/main/"
        case .q4kM1BExperimental:
            base = "https://huggingface.co/ggml-org/gemma-3-1b-it-GGUF/resolve/main/"
        }
        return URL(string: base + fileName)!
    }
}

public struct AppSettings: Codable, Sendable, Equatable {
    public var baseDirectory: String
    public var uvPath: String
    public var mlxVenvPath: String
    public var statusBarDisplayMode: StatusBarDisplayMode
    public var semanticSearchState: SemanticSearchState
    public var embeddingModelVariant: EmbeddingModelVariant
    public var maxToolRounds: Int
    public var enableCodeAutoRAG: Bool
    public var toolBenchmarkMode: ToolBenchmarkMode
    public var defaultSessionMode: SessionMode
    public var webSearchMaxCallsPerSession: Int
    public var webSearchModel: String
    public var webFetchAllowUnsandboxed: Bool
    public var benchSlug: String?
    public var auxiliaryLLMState: AuxiliaryLLMState
    public var auxiliaryModelVariant: AuxiliaryModelVariant
    public var auxiliaryLastStartFailureReason: String?
    public var auxiliaryStartBackoffUntil: Date?
    public var runCommandTailLines: Int
    public var runCommandErrorLineCap: Int
    public var runCommandLogRetentionDays: Int
    public var modelListSortOrder: ModelListSortOrder
    public var appLanguage: AppLanguage

    public static let defaultBaseDirectory = "~/.local-model-wrangler"
    public static let defaultUvPath = "~/.local/bin/uv"
    public static let defaultMlxVenvPath = "~/venvs/mlx/bin/mlx_lm.server"
    public static let defaultMaxToolRounds = 30
    public static let defaultEnableCodeAutoRAG = true
    public static let defaultToolBenchmarkMode: ToolBenchmarkMode = .full
    public static let defaultDefaultSessionMode: SessionMode = .explore
    public static let defaultWebSearchMaxCallsPerSession = 50
    public static let defaultWebSearchModel = "gemini-2.5-flash"
    public static let defaultWebFetchAllowUnsandboxed = false
    public static let defaultAuxiliaryLLMState: AuxiliaryLLMState = .undecided
    public static let defaultAuxiliaryModelVariant: AuxiliaryModelVariant = .udQ4KXL
    public static let defaultRunCommandTailLines = 30
    public static let defaultRunCommandErrorLineCap = 20
    public static let defaultRunCommandLogRetentionDays = 7
    public static let defaultModelListSortOrder: ModelListSortOrder = .configOrder
    public static let defaultAppLanguage: AppLanguage = .system

    public static var `default`: AppSettings {
        AppSettings(
            baseDirectory: defaultBaseDirectory,
            uvPath: defaultUvPath,
            mlxVenvPath: defaultMlxVenvPath,
            statusBarDisplayMode: .iconOnly,
            semanticSearchState: .undecided,
            embeddingModelVariant: .q4kM,
            maxToolRounds: defaultMaxToolRounds,
            enableCodeAutoRAG: defaultEnableCodeAutoRAG,
            toolBenchmarkMode: defaultToolBenchmarkMode,
            defaultSessionMode: defaultDefaultSessionMode,
            webSearchMaxCallsPerSession: defaultWebSearchMaxCallsPerSession,
            webSearchModel: defaultWebSearchModel,
            webFetchAllowUnsandboxed: defaultWebFetchAllowUnsandboxed,
            benchSlug: nil,
            auxiliaryLLMState: defaultAuxiliaryLLMState,
            auxiliaryModelVariant: defaultAuxiliaryModelVariant,
            auxiliaryLastStartFailureReason: nil,
            auxiliaryStartBackoffUntil: nil,
            runCommandTailLines: defaultRunCommandTailLines,
            runCommandErrorLineCap: defaultRunCommandErrorLineCap,
            runCommandLogRetentionDays: defaultRunCommandLogRetentionDays,
            modelListSortOrder: defaultModelListSortOrder,
            appLanguage: defaultAppLanguage
        )
    }

    public init(
        baseDirectory: String = defaultBaseDirectory,
        uvPath: String = defaultUvPath,
        mlxVenvPath: String = defaultMlxVenvPath,
        statusBarDisplayMode: StatusBarDisplayMode = .iconOnly,
        semanticSearchState: SemanticSearchState = .undecided,
        embeddingModelVariant: EmbeddingModelVariant = .q4kM,
        maxToolRounds: Int = defaultMaxToolRounds,
        enableCodeAutoRAG: Bool = defaultEnableCodeAutoRAG,
        toolBenchmarkMode: ToolBenchmarkMode = defaultToolBenchmarkMode,
        defaultSessionMode: SessionMode = defaultDefaultSessionMode,
        webSearchMaxCallsPerSession: Int = defaultWebSearchMaxCallsPerSession,
        webSearchModel: String = defaultWebSearchModel,
        webFetchAllowUnsandboxed: Bool = defaultWebFetchAllowUnsandboxed,
        benchSlug: String? = nil,
        auxiliaryLLMState: AuxiliaryLLMState = defaultAuxiliaryLLMState,
        auxiliaryModelVariant: AuxiliaryModelVariant = defaultAuxiliaryModelVariant,
        auxiliaryLastStartFailureReason: String? = nil,
        auxiliaryStartBackoffUntil: Date? = nil,
        runCommandTailLines: Int = defaultRunCommandTailLines,
        runCommandErrorLineCap: Int = defaultRunCommandErrorLineCap,
        runCommandLogRetentionDays: Int = defaultRunCommandLogRetentionDays,
        modelListSortOrder: ModelListSortOrder = defaultModelListSortOrder,
        appLanguage: AppLanguage = defaultAppLanguage
    ) {
        self.baseDirectory = baseDirectory
        self.uvPath = uvPath
        self.mlxVenvPath = mlxVenvPath
        self.statusBarDisplayMode = statusBarDisplayMode
        self.semanticSearchState = semanticSearchState
        self.embeddingModelVariant = embeddingModelVariant
        self.maxToolRounds = maxToolRounds
        self.enableCodeAutoRAG = enableCodeAutoRAG
        self.toolBenchmarkMode = toolBenchmarkMode
        self.defaultSessionMode = defaultSessionMode
        self.webSearchMaxCallsPerSession = webSearchMaxCallsPerSession
        self.webSearchModel = webSearchModel
        self.webFetchAllowUnsandboxed = webFetchAllowUnsandboxed
        self.benchSlug = benchSlug
        self.auxiliaryLLMState = auxiliaryLLMState
        self.auxiliaryModelVariant = auxiliaryModelVariant
        self.auxiliaryLastStartFailureReason = auxiliaryLastStartFailureReason
        self.auxiliaryStartBackoffUntil = auxiliaryStartBackoffUntil
        self.runCommandTailLines = runCommandTailLines
        self.runCommandErrorLineCap = runCommandErrorLineCap
        self.runCommandLogRetentionDays = runCommandLogRetentionDays
        self.modelListSortOrder = modelListSortOrder
        self.appLanguage = appLanguage
    }

    enum CodingKeys: String, CodingKey {
        case baseDirectory = "base_directory"
        case uvPath = "uv_path"
        case mlxVenvPath = "mlx_venv_path"
        case statusBarDisplayMode = "status_bar_display_mode"
        case semanticSearchState = "semantic_search_state"
        case embeddingModelVariant = "embedding_model_variant"
        case maxToolRounds = "max_tool_rounds"
        case enableCodeAutoRAG = "enable_code_auto_rag"
        case toolBenchmarkMode = "tool_benchmark_mode"
        case defaultSessionMode = "default_session_mode"
        case webSearchMaxCallsPerSession = "web_search_max_calls_per_session"
        case webSearchModel = "web_search_model"
        case webFetchAllowUnsandboxed = "web_fetch_allow_unsandboxed"
        case benchSlug = "bench_slug"
        case auxiliaryLLMState = "auxiliary_llm_state"
        case auxiliaryModelVariant = "auxiliary_model_variant"
        case auxiliaryLastStartFailureReason = "auxiliary_last_start_failure_reason"
        case auxiliaryStartBackoffUntil = "auxiliary_start_backoff_until"
        case runCommandTailLines = "run_command_tail_lines"
        case runCommandErrorLineCap = "run_command_error_line_cap"
        case runCommandLogRetentionDays = "run_command_log_retention_days"
        case modelListSortOrder = "model_list_sort_order"
        case appLanguage = "app_language"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        baseDirectory = try container.decodeIfPresent(String.self, forKey: .baseDirectory) ?? Self.defaultBaseDirectory
        uvPath = try container.decodeIfPresent(String.self, forKey: .uvPath) ?? Self.defaultUvPath
        mlxVenvPath = try container.decodeIfPresent(String.self, forKey: .mlxVenvPath) ?? Self.defaultMlxVenvPath
        statusBarDisplayMode = try container.decodeIfPresent(StatusBarDisplayMode.self, forKey: .statusBarDisplayMode) ?? .iconOnly
        semanticSearchState = try container.decodeIfPresent(SemanticSearchState.self, forKey: .semanticSearchState) ?? .undecided
        embeddingModelVariant = try container.decodeIfPresent(EmbeddingModelVariant.self, forKey: .embeddingModelVariant) ?? .q4kM
        maxToolRounds = try container.decodeIfPresent(Int.self, forKey: .maxToolRounds) ?? Self.defaultMaxToolRounds
        enableCodeAutoRAG = try container.decodeIfPresent(Bool.self, forKey: .enableCodeAutoRAG) ?? Self.defaultEnableCodeAutoRAG
        toolBenchmarkMode = try container.decodeIfPresent(ToolBenchmarkMode.self, forKey: .toolBenchmarkMode) ?? Self.defaultToolBenchmarkMode
        defaultSessionMode = try container.decodeIfPresent(SessionMode.self, forKey: .defaultSessionMode) ?? Self.defaultDefaultSessionMode
        webSearchMaxCallsPerSession = try container.decodeIfPresent(Int.self, forKey: .webSearchMaxCallsPerSession) ?? Self.defaultWebSearchMaxCallsPerSession
        webSearchModel = try container.decodeIfPresent(String.self, forKey: .webSearchModel) ?? Self.defaultWebSearchModel
        webFetchAllowUnsandboxed = try container.decodeIfPresent(Bool.self, forKey: .webFetchAllowUnsandboxed) ?? Self.defaultWebFetchAllowUnsandboxed
        benchSlug = try container.decodeIfPresent(String.self, forKey: .benchSlug)
        auxiliaryLLMState = try container.decodeIfPresent(AuxiliaryLLMState.self, forKey: .auxiliaryLLMState) ?? Self.defaultAuxiliaryLLMState
        auxiliaryModelVariant = try container.decodeIfPresent(AuxiliaryModelVariant.self, forKey: .auxiliaryModelVariant) ?? Self.defaultAuxiliaryModelVariant
        auxiliaryLastStartFailureReason = try container.decodeIfPresent(String.self, forKey: .auxiliaryLastStartFailureReason)
        auxiliaryStartBackoffUntil = try container.decodeIfPresent(Date.self, forKey: .auxiliaryStartBackoffUntil)
        runCommandTailLines = try container.decodeIfPresent(Int.self, forKey: .runCommandTailLines) ?? Self.defaultRunCommandTailLines
        runCommandErrorLineCap = try container.decodeIfPresent(Int.self, forKey: .runCommandErrorLineCap) ?? Self.defaultRunCommandErrorLineCap
        runCommandLogRetentionDays = try container.decodeIfPresent(Int.self, forKey: .runCommandLogRetentionDays) ?? Self.defaultRunCommandLogRetentionDays
        modelListSortOrder = try container.decodeIfPresent(ModelListSortOrder.self, forKey: .modelListSortOrder) ?? Self.defaultModelListSortOrder
        appLanguage = try container.decodeIfPresent(AppLanguage.self, forKey: .appLanguage) ?? Self.defaultAppLanguage
    }
}
