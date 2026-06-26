import Foundation

enum StatusBarDisplayMode: String, Codable, CaseIterable {
    case iconOnly = "icon_only"
    case iconAndDot = "icon_and_dot"
    case iconAndModelName = "icon_and_model_name"

    var label: String {
        switch self {
        case .iconOnly: L10n.menubarModeIconOnly
        case .iconAndDot: L10n.menubarModeIconAndDot
        case .iconAndModelName: L10n.menubarModeIconAndModelName
        }
    }
}

/// UI language preference. `.system` follows the OS default (no override);
/// `.en` / `.ja` pin the app to that language. The selection is persisted in
/// settings.yaml and mirrored into `UserDefaults` `AppleLanguages`, which macOS
/// reads only at process launch — so a change takes effect after a restart.
enum AppLanguage: String, Codable, CaseIterable {
    case system
    case en
    case ja

    var label: String {
        switch self {
        case .system: L10n.settingsLanguageSystem
        case .en: L10n.settingsLanguageEnglish
        case .ja: L10n.settingsLanguageJapanese
        }
    }

    /// Value to write into `UserDefaults` `AppleLanguages`. `nil` means "remove the
    /// override" so the app follows the system language list.
    var appleLanguagesValue: [String]? {
        switch self {
        case .system: nil
        case .en: ["en"]
        case .ja: ["ja"]
        }
    }
}

enum SemanticSearchState: String, Codable {
    case undecided // not yet proposed (default)
    case enabled // model downloaded + enabled
    case declined // user chose "don't use"
}

/// How the model list is ordered in the UI (model settings list, server-management
/// picker, status-bar submenu). This is a *display-only* preference; the on-disk
/// order in `models.yaml` is always preserved as-is (load reads the file order,
/// save writes it back unchanged, new models append to the end), so switching this
/// never rewrites the file.
enum ModelListSortOrder: String, Codable, CaseIterable {
    /// Show models in the exact order they appear in `models.yaml`.
    case configOrder = "config_order"
    /// Sort by display name (ascending, case-insensitive).
    case alphabetical

    var label: String {
        switch self {
        case .configOrder: L10n.modelListSortConfigOrder
        case .alphabetical: L10n.modelListSortAlphabetical
        }
    }
}

/// Tool definition filter for PoC #1. As a check before introducing the dynamic
/// tool-loading design, this switch compares TTFT (first byte) for the same
/// prompt while varying the size of `tools[]`.
/// Normally runs as `.full`; switch to a reduced mode only when measuring.
enum ToolBenchmarkMode: String, Codable, CaseIterable {
    /// Send all tools (production behavior).
    case full
    /// Exploration core + Write/Edit. Excludes git/gh/MCP. Use when you want to
    /// measure while still completing write-type tasks.
    case coreOnly = "core_only"
    /// Minimal: only read_file. For taking a baseline with tools near zero.
    case minimal

    var label: String {
        switch self {
        case .full: L10n.benchToolModeFull
        case .coreOnly: L10n.benchToolModeCoreOnly
        case .minimal: L10n.benchToolModeMinimal
        }
    }
}

enum EmbeddingModelVariant: String, Codable, CaseIterable {
    case q4kM = "Q4_K_M"
    case q8 = "Q8_0"
    case q2k = "Q2_K"

    var label: String {
        switch self {
        case .q4kM: L10n.embeddingVariantQ4KM
        case .q8: L10n.embeddingVariantQ8
        case .q2k: L10n.embeddingVariantQ2K
        }
    }

    var fileName: String {
        "embeddinggemma-300m-\(rawValue).gguf"
    }

    var downloadURL: URL {
        // The second-state mirror lets us fetch multiple variants from one place.
        URL(string: "https://huggingface.co/second-state/embeddinggemma-300m-GGUF/resolve/main/\(fileName)")!
    }
}

/// Opt-in state for the auxiliary LLM (title generation, future slash completion /
/// summarization). Kept exactly isomorphic to SemanticSearchState to make the UI
/// implementation symmetric.
enum AuxiliaryLLMState: String, Codable {
    case undecided // not yet proposed (default)
    case enabled // model downloaded + enabled
    case declined // user chose "don't use"
}

/// Auxiliary LLM model variant. Like embedding, three slots ("standard / high
/// quality / minimal") with "standard" as the default. As of today (2026-05-17),
/// sample evaluation found 1B unsuitable for Japanese title generation (frequent
/// system-prompt leakage / format breakdown / refusal responses), so 4B is the
/// center choice and 1B was demoted to the "experimental, English-centric" slot.
enum AuxiliaryModelVariant: String, Codable, CaseIterable {
    /// Q4 of the Unsloth Dynamic 2.0 quantization. Stronger format adherence and
    /// instruction-following than the standard Q4 of the same size band; good fit
    /// for the title generation task.
    case udQ4KXL = "UD-Q4_K_XL"
    /// Standard Q5_K_M. For uses that want more accuracy headroom than UD-Q4.
    case q5KM = "Q5_K_M"
    /// 1B-Q4_K_M. Experimental fallback. An escape hatch for environments where 4B
    /// is too slow on CPU; the UI makes clear that Japanese title quality degrades.
    case q4kM1BExperimental = "1B-Q4_K_M-EXPERIMENTAL"

    /// Alias passed to the `model` field of `/v1/chat/completions`. Kept in sync
    /// with llama-server's `--alias` so the request-side model name and
    /// llama-server's internal identifier don't drift apart.
    var serverAlias: String {
        switch self {
        case .udQ4KXL, .q5KM: "gemma-3-4b-it"
        case .q4kM1BExperimental: "gemma-3-1b-it"
        }
    }

    var label: String {
        switch self {
        case .udQ4KXL: L10n.auxVariantUDQ4KXL
        case .q5KM: L10n.auxVariantQ5KM
        case .q4kM1BExperimental: L10n.auxVariant1BQ4KMExperimental
        }
    }

    var fileName: String {
        switch self {
        case .udQ4KXL: "gemma-3-4b-it-UD-Q4_K_XL.gguf"
        case .q5KM: "gemma-3-4b-it-Q5_K_M.gguf"
        case .q4kM1BExperimental: "gemma-3-1b-it-Q4_K_M.gguf"
        }
    }

    var downloadURL: URL {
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

struct AppSettings: Codable {
    var baseDirectory: String
    var uvPath: String
    var mlxVenvPath: String
    var statusBarDisplayMode: StatusBarDisplayMode
    var semanticSearchState: SemanticSearchState
    var embeddingModelVariant: EmbeddingModelVariant
    /// Number of tool-call rounds allowed in one turn (= user utterance → final
    /// answer). Local LLMs plan loops more weakly than frontier models and
    /// sometimes need more rounds than expected, so allow overriding via settings.
    var maxToolRounds: Int
    /// Whether, on each chat turn, to automatically run semantic_search against the
    /// user's utterance and inject the matching code chunks as a system message.
    /// This cuts the number of tool-driven exploration steps the LLM has to take,
    /// but loosely-related chunks crowd the context, so we filter strictly via
    /// minScore etc. Kept as a toggle so it can be rolled back.
    var enableCodeAutoRAG: Bool
    /// Switch to narrow `tools[]` for measurement / debugging. Anything other than
    /// `.full` differs from production, so normal chat operation is expected to
    /// break (the LLM lacks tools it wants to call).
    /// Always return to `.full` once PoC sample collection is done.
    var toolBenchmarkMode: ToolBenchmarkMode
    /// Default session permission mode snapshotted when creating a new session.
    /// One of "explore / edit / command". `runConversation` and `ChatView` MUST
    /// reference `session.mode`; only `ChatService.newSession()` should read this
    /// value directly: applying it retroactively to an existing session would break
    /// the in-flight prompt cache prefix and the permission boundary at the same time.
    var defaultSessionMode: SessionMode

    /// Cap on `web_search` tool calls allowed per session (= per ChatSession). The
    /// Gemini API is a paid service that charges grounding per request, so this acts
    /// as a cap to limit real-cost damage when the LLM runs away in a loop. Setting
    /// it to 0 or below effectively disables web_search.
    /// If the `GEMINI_API_KEY` environment variable is unset, the tool returns a
    /// "key not configured" error and never hits the API, independent of this cap.
    var webSearchMaxCallsPerSession: Int

    /// Gemini model ID used by `web_search`. Embedded in the path of the
    /// `generateContent` endpoint. Default is `gemini-2.5-flash`, which is on the
    /// official list of grounding-capable models. Can be rewritten to try newer
    /// models, but note that preview models (`*-preview`) are outside the free
    /// grounding tier and 429s have been observed returning early. Specifying a
    /// model without grounding support returns empty `groundingChunks`, and the
    /// tool falls back to UNGROUNDED-warning output (= fails safe).
    var webSearchModel: String

    /// Whether to allow the `web_fetch` tool to launch curl without going through
    /// `sandbox-exec`. Default is `false` (= fail-closed: if sandbox-exec is absent
    /// or fails, make web_fetch itself unavailable).
    /// Set to `true` only as an advanced-user escape hatch for "sandbox-exec has
    /// been fully removed from a future macOS but I still want web_fetch". Process-
    /// level sandboxing is dropped, leaving only the Swift-side URL validation /
    /// SSRF block / curl argument guard / output sanitization as defense layers.
    var webFetchAllowUnsandboxed: Bool

    /// Benchmark run tag. Carried into `stream_round` JSONL as `bench_slug`. Mixing
    /// the value into user messages would pollute measurements like `user_bytes`,
    /// so it's passed via a separate path and only emitted to logs. Expected usage:
    /// set `bench_slug: bench-shallow` in `settings.yaml` before running prompts
    /// under `bench/`, and reset to empty string once measurement is done. Not
    /// emitted to JSONL during normal operation (empty string / nil).
    var benchSlug: String?

    /// Opt-in state for the auxiliary LLM feature (automatic title generation,
    /// future slash completion / summarization). Symmetric with SemanticSearchState.
    var auxiliaryLLMState: AuxiliaryLLMState

    /// Auxiliary LLM model variant. Default is `.udQ4KXL` (Gemma 3 4B Unsloth Dynamic).
    var auxiliaryModelVariant: AuxiliaryModelVariant

    /// Reason for the most recent auxiliary LLM server start failure (for UI display
    /// / backoff decisions). Reset to nil on success. Persisting it lets the failure
    /// state survive across app restarts.
    var auxiliaryLastStartFailureReason: String?

    /// Cooldown deadline that suppresses auto-start of the auxiliary LLM server.
    /// Set by `AuxiliaryLLMService` when starts fail consecutively. Until this
    /// deadline passes, `refreshStatus()` skips auto start and stays in
    /// `.backoffCoolingDown`. Start-loop prevention from codex review (M4).
    var auxiliaryStartBackoffUntil: Date?

    /// Number of trailing lines (`tail`) to show in `run_command`'s labeled output.
    /// A tuning knob to curb prompt bloat for local LLMs. The handler reads it live
    /// on each call, so rewriting via `yq` takes effect from the next call without
    /// an app restart.
    var runCommandTailLines: Int

    /// Max number of error/warning match lines shown inline in `run_command`'s
    /// labeled output. Match lines beyond this go to the full log (`read_command_log`).
    var runCommandErrorLineCap: Int

    /// Retention days for `run_command` full logs (`logs/commands/cmd-*.log`).
    /// Threshold for best-effort cleanup of old logs on each call.
    var runCommandLogRetentionDays: Int

    /// Display ordering for the model list across the UI. Does not affect the
    /// on-disk `models.yaml` order. Default is `.configOrder`.
    var modelListSortOrder: ModelListSortOrder

    /// UI language preference (system / en / ja). Mirrored into `UserDefaults`
    /// `AppleLanguages`; takes effect on the next app restart. Default is `.system`.
    var appLanguage: AppLanguage

    static let defaultBaseDirectory = "~/.local-model-wrangler"
    static let defaultUvPath = "~/.local/bin/uv"
    static let defaultMlxVenvPath = "~/venvs/mlx/bin/mlx_lm.server"
    static let defaultMaxToolRounds = 30
    static let defaultEnableCodeAutoRAG = true
    static let defaultToolBenchmarkMode: ToolBenchmarkMode = .full
    static let defaultDefaultSessionMode: SessionMode = .explore
    static let defaultWebSearchMaxCallsPerSession = 50
    /// Use `gemini-2.5-flash` as the default. Reasons:
    /// - It's a stable release on the official grounding-capable model list
    ///   (https://ai.google.dev/gemini-api/docs/grounding)
    /// - Even though preview models (`*-preview`) appear to have large RPD in AI
    ///   Studio's rate-limit display, calling them via grounding on the free tier
    ///   has been observed on real hardware to return 429 RESOURCE_EXHAUSTED early.
    ///   They're likely excluded from the free grounding tier and unsuitable for
    ///   use without billing configured.
    /// - Even if grounding is removed / stops working, it falls back to
    ///   UNGROUNDED-warning output, so it fails safe.
    ///
    /// NOTE: Gemini API rate-limit values (RPM / TPM / RPD) and the grounding
    /// billing structure (free tier / overage unit price) may change without
    /// notice from Google. Check the latest values on AI Studio's "rate limits"
    /// page and the official pricing docs. To run web_search practically, enabling
    /// billing in AI Studio to reach Tier 1+ is safest (on the free tier, overall
    /// model RPD is tight and the grounding-only free tier is effectively unusable).
    static let defaultWebSearchModel = "gemini-2.5-flash"
    static let defaultWebFetchAllowUnsandboxed = false
    static let defaultBenchSlug: String? = nil
    static let defaultAuxiliaryLLMState: AuxiliaryLLMState = .undecided
    static let defaultAuxiliaryModelVariant: AuxiliaryModelVariant = .udQ4KXL
    static let defaultRunCommandTailLines = 20
    static let defaultRunCommandErrorLineCap = 8
    static let defaultRunCommandLogRetentionDays = 7
    static let defaultModelListSortOrder: ModelListSortOrder = .configOrder
    static let defaultAppLanguage: AppLanguage = .system

    static var `default`: AppSettings {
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
            benchSlug: defaultBenchSlug,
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

    init(
        baseDirectory: String,
        uvPath: String,
        mlxVenvPath: String,
        statusBarDisplayMode: StatusBarDisplayMode,
        semanticSearchState: SemanticSearchState,
        embeddingModelVariant: EmbeddingModelVariant,
        maxToolRounds: Int,
        enableCodeAutoRAG: Bool,
        toolBenchmarkMode: ToolBenchmarkMode,
        defaultSessionMode: SessionMode,
        webSearchMaxCallsPerSession: Int,
        webSearchModel: String,
        webFetchAllowUnsandboxed: Bool,
        benchSlug: String?,
        auxiliaryLLMState: AuxiliaryLLMState,
        auxiliaryModelVariant: AuxiliaryModelVariant,
        auxiliaryLastStartFailureReason: String?,
        auxiliaryStartBackoffUntil: Date?,
        runCommandTailLines: Int,
        runCommandErrorLineCap: Int,
        runCommandLogRetentionDays: Int,
        modelListSortOrder: ModelListSortOrder,
        appLanguage: AppLanguage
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

    init(from decoder: Decoder) throws {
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
        if let candidate = rawWebSearchModel, BuiltinWebSearchTool.isValidModelName(candidate) {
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
}
