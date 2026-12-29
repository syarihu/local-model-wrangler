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

/// Where the embedding server runs. Vectors from the two are interchangeable, so
/// switching does not require a reindex.
public enum EmbeddingDevice: String, Codable, CaseIterable, Sendable {
    /// Much faster indexing, but shares the GPU with the chat model.
    case gpu
    /// Slower indexing that leaves the GPU to the chat model.
    case cpu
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
    public var embeddingDevice: EmbeddingDevice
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
    public static let defaultEmbeddingDevice: EmbeddingDevice = .gpu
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

    /// Characters allowed in a web-search model ID: alphanumerics + hyphen + period +
    /// underscore. All current Gemini model names (`gemini-2.5-flash` etc.) fit in
    /// this set. Rejecting `/` `?` `#` `@` etc. prevents typo / attack inputs of the
    /// "swap the whole path to hit a different API" kind. Empty / whitespace-only is
    /// invalid. The 64-char length cap leaves headroom over the observation that
    /// "real Gemini model names are under 50 chars even including `-preview-DDDDDD`".
    /// The same check is shared across three places — `BuiltinWebSearchTool`'s
    /// runtime endpoint build, `AppSettings` decode, and `GeneralSettingsView` save —
    /// to reject invalid values before they load into memory. It lives here (in the
    /// `Model` module) because the decoder below needs it and cannot reach the app
    /// target; `BuiltinWebSearchTool.isValidModelName` delegates to this.
    public static func isValidWebSearchModelName(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.count > 64 { return false }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._")
        return !trimmed.unicodeScalars.contains(where: { !allowed.contains($0) })
    }

    public static var `default`: AppSettings {
        AppSettings(
            baseDirectory: defaultBaseDirectory,
            uvPath: defaultUvPath,
            mlxVenvPath: defaultMlxVenvPath,
            statusBarDisplayMode: .iconOnly,
            semanticSearchState: .undecided,
            embeddingModelVariant: .q4kM,
            embeddingDevice: defaultEmbeddingDevice,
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
        embeddingDevice: EmbeddingDevice = defaultEmbeddingDevice,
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
        self.embeddingDevice = embeddingDevice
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
        case embeddingDevice = "embedding_device"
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
        // Read every field as `decodeIfPresent ?? default`. Previously, if even one
        // field failed, `init(from:)` threw and `AppSettingsService.load` rolled the
        // whole thing back with `settings = .default`. For example, opening an old
        // YAML after a new enum value was added would fail on `embeddingModelVariant`
        // → everything including `maxToolRounds: 50` reverts to default. Make each
        // field fall back to its own default instead, so unrelated settings aren't
        // wiped as collateral damage.
        let c = try decoder.container(keyedBy: CodingKeys.self)
        baseDirectory = (try? c.decodeIfPresent(String.self, forKey: .baseDirectory))
            .flatMap { $0 } ?? Self.defaultBaseDirectory
        uvPath = (try? c.decodeIfPresent(String.self, forKey: .uvPath))
            .flatMap { $0 } ?? Self.defaultUvPath
        mlxVenvPath = (try? c.decodeIfPresent(String.self, forKey: .mlxVenvPath))
            .flatMap { $0 } ?? Self.defaultMlxVenvPath
        statusBarDisplayMode = (try? c.decodeIfPresent(StatusBarDisplayMode.self, forKey: .statusBarDisplayMode))
            .flatMap { $0 } ?? .iconOnly
        semanticSearchState = (try? c.decodeIfPresent(SemanticSearchState.self, forKey: .semanticSearchState))
            .flatMap { $0 } ?? .undecided
        embeddingModelVariant = (try? c.decodeIfPresent(EmbeddingModelVariant.self, forKey: .embeddingModelVariant))
            .flatMap { $0 } ?? .q4kM
        embeddingDevice = (try? c.decodeIfPresent(EmbeddingDevice.self, forKey: .embeddingDevice))
            .flatMap { $0 } ?? Self.defaultEmbeddingDevice
        maxToolRounds = (try? c.decodeIfPresent(Int.self, forKey: .maxToolRounds))
            .flatMap { $0 } ?? Self.defaultMaxToolRounds
        enableCodeAutoRAG = (try? c.decodeIfPresent(Bool.self, forKey: .enableCodeAutoRAG))
            .flatMap { $0 } ?? Self.defaultEnableCodeAutoRAG
        toolBenchmarkMode = (try? c.decodeIfPresent(ToolBenchmarkMode.self, forKey: .toolBenchmarkMode))
            .flatMap { $0 } ?? Self.defaultToolBenchmarkMode
        defaultSessionMode = (try? c.decodeIfPresent(SessionMode.self, forKey: .defaultSessionMode))
            .flatMap { $0 } ?? Self.defaultDefaultSessionMode
        webSearchMaxCallsPerSession = (try? c.decodeIfPresent(Int.self, forKey: .webSearchMaxCallsPerSession))
            .flatMap { $0 } ?? Self.defaultWebSearchMaxCallsPerSession
        // Reject not only empty / whitespace-only but also path-injection candidate
        // characters at decode time, falling back to default. Sharing the same check
        // as `BuiltinWebSearchTool.isValidModelName`'s runtime validation keeps
        // invalid values from ever loading into memory.
        let rawWebSearchModel = (try? c.decodeIfPresent(String.self, forKey: .webSearchModel))
            .flatMap { $0 }?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let candidate = rawWebSearchModel, Self.isValidWebSearchModelName(candidate) {
            webSearchModel = candidate
        } else {
            webSearchModel = Self.defaultWebSearchModel
        }
        webFetchAllowUnsandboxed = (try? c.decodeIfPresent(Bool.self, forKey: .webFetchAllowUnsandboxed))
            .flatMap { $0 } ?? Self.defaultWebFetchAllowUnsandboxed
        // Normalize empty string to nil (rescue for an empty string written in settings.yaml).
        let rawSlug = (try? c.decodeIfPresent(String.self, forKey: .benchSlug))
            .flatMap { $0 }
        benchSlug = (rawSlug?.isEmpty ?? true) ? nil : rawSlug
        auxiliaryLLMState = (try? c.decodeIfPresent(AuxiliaryLLMState.self, forKey: .auxiliaryLLMState))
            .flatMap { $0 } ?? Self.defaultAuxiliaryLLMState
        auxiliaryModelVariant = (try? c.decodeIfPresent(AuxiliaryModelVariant.self, forKey: .auxiliaryModelVariant))
            .flatMap { $0 } ?? Self.defaultAuxiliaryModelVariant
        let rawFailureReason = (try? c.decodeIfPresent(String.self, forKey: .auxiliaryLastStartFailureReason))
            .flatMap { $0 }
        auxiliaryLastStartFailureReason = (rawFailureReason?.isEmpty ?? true) ? nil : rawFailureReason
        auxiliaryStartBackoffUntil = (try? c.decodeIfPresent(Date.self, forKey: .auxiliaryStartBackoffUntil))
            .flatMap { $0 }
        // run_command output tuning knobs. Clamp runaway values (negative / 0 /
        // excessive) into a sane range so the labeled result can't become empty or
        // exceed the outer 16KB cap.
        let rawTailLines = (try? c.decodeIfPresent(Int.self, forKey: .runCommandTailLines))
            .flatMap { $0 } ?? Self.defaultRunCommandTailLines
        runCommandTailLines = min(max(rawTailLines, 0), 500)
        let rawErrorLineCap = (try? c.decodeIfPresent(Int.self, forKey: .runCommandErrorLineCap))
            .flatMap { $0 } ?? Self.defaultRunCommandErrorLineCap
        runCommandErrorLineCap = min(max(rawErrorLineCap, 0), 100)
        let rawRetentionDays = (try? c.decodeIfPresent(Int.self, forKey: .runCommandLogRetentionDays))
            .flatMap { $0 } ?? Self.defaultRunCommandLogRetentionDays
        runCommandLogRetentionDays = min(max(rawRetentionDays, 0), 365)
        modelListSortOrder = (try? c.decodeIfPresent(ModelListSortOrder.self, forKey: .modelListSortOrder))
            .flatMap { $0 } ?? Self.defaultModelListSortOrder
        appLanguage = (try? c.decodeIfPresent(AppLanguage.self, forKey: .appLanguage))
            .flatMap { $0 } ?? Self.defaultAppLanguage
    }
}
