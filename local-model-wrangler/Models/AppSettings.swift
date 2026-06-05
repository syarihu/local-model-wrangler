import Foundation

enum StatusBarDisplayMode: String, Codable, CaseIterable {
    case iconOnly = "icon_only"
    case iconAndDot = "icon_and_dot"
    case iconAndModelName = "icon_and_model_name"

    var label: String {
        switch self {
        case .iconOnly: "アイコンのみ"
        case .iconAndDot: "アイコン + 状態ドット"
        case .iconAndModelName: "アイコン + モデル名"
        }
    }
}

enum SemanticSearchState: String, Codable {
    case undecided // まだ提案していない (デフォルト)
    case enabled // モデル DL 済み + 有効
    case declined // ユーザーが「使わない」を選択
}

/// PoC #1 用のツール定義フィルタ。動的ツールロード設計を入れる前の検証として、
/// 同じプロンプトで `tools[]` の量を変えて TTFT (first byte) を比較するためのスイッチ。
/// 通常は `.full` で運用、計測時だけ削減モードに切り替える。
enum ToolBenchmarkMode: String, Codable, CaseIterable {
    /// 全ツールを送る (本番動作)
    case full
    /// 探索系コア + Write/Edit。git・gh・MCP は外す。書き込み系タスクを完遂
    /// させながら計測したい場合に使う。
    case coreOnly = "core_only"
    /// 極小: read_file 1 個だけ。tools 自体ほぼゼロ近似でベースライン取る用。
    case minimal

    var label: String {
        switch self {
        case .full: "全ツール（通常）"
        case .coreOnly: "コア + Write/Edit（git・MCP除外）"
        case .minimal: "最小（read_file のみ）"
        }
    }
}

enum EmbeddingModelVariant: String, Codable, CaseIterable {
    case q4kM = "Q4_K_M"
    case q8 = "Q8_0"
    case q2k = "Q2_K"

    var label: String {
        switch self {
        case .q4kM: "Q4_K_M（標準・230MB）"
        case .q8: "Q8_0（高品質・330MB）"
        case .q2k: "Q2_K（最小・212MB）"
        }
    }

    var fileName: String {
        "embeddinggemma-300m-\(rawValue).gguf"
    }

    var downloadURL: URL {
        // second-state ミラーから複数 variant をまとめて取得できる
        URL(string: "https://huggingface.co/second-state/embeddinggemma-300m-GGUF/resolve/main/\(fileName)")!
    }
}

/// 補助 LLM (タイトル生成・将来の slash 補完 / 要約用) のオプトイン状態。
/// SemanticSearchState と完全同形に揃えて UI 実装を対称にする。
enum AuxiliaryLLMState: String, Codable {
    case undecided // まだ提案していない (デフォルト)
    case enabled // モデル DL 済み + 有効
    case declined // ユーザーが「使わない」を選択
}

/// 補助 LLM のモデル variant。embedding と同じく「標準 / 高品質 / 最小」の 3 枠で、
/// 「標準」を既定にする。1B は今日 (2026-05-17) のサンプル評価で日本語タイトル生成
/// に不適格 (system prompt 漏洩 / format 崩壊 / 拒否応答が頻発) と判明したため、
/// 4B を中心に据えて 1B は「実験的・英語中心」枠に降格した。
enum AuxiliaryModelVariant: String, Codable, CaseIterable {
    /// Unsloth Dynamic 2.0 量子化の Q4 系。同サイズ帯の標準 Q4 より format 遵守と
    /// instruction-following が強い、tile 生成タスクとの相性が良い。
    case udQ4KXL = "UD-Q4_K_XL"
    /// 標準 Q5_K_M。UD-Q4 より精度に余裕が欲しい用途向け。
    case q5KM = "Q5_K_M"
    /// 1B-Q4_K_M。実験用フォールバック。4B が CPU で遅すぎる環境向けの逃げ道で、
    /// 日本語タイトル品質は劣化することを UI で明示する。
    case q4kM1BExperimental = "1B-Q4_K_M-EXPERIMENTAL"

    /// `/v1/chat/completions` の `model` フィールドに渡すエイリアス。
    /// llama-server の `--alias` と一致させて、リクエスト側のモデル名と
    /// llama-server 内部の identifier をズラさない。
    var serverAlias: String {
        switch self {
        case .udQ4KXL, .q5KM: "gemma-3-4b-it"
        case .q4kM1BExperimental: "gemma-3-1b-it"
        }
    }

    var label: String {
        switch self {
        case .udQ4KXL: "Gemma 3 4B UD-Q4_K_XL（標準・推奨・2.54GB）"
        case .q5KM: "Gemma 3 4B Q5_K_M（高品質・2.83GB）"
        case .q4kM1BExperimental: "Gemma 3 1B Q4_K_M（実験・英語中心・720MB）"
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
    /// 1 ターン (= ユーザー発話 → 最終回答) で許容するツール呼び出しラウンド数。
    /// ローカル LLM は frontier モデルに比べてループ計画が弱く、思ったより
    /// 多めに必要なケースもあるので設定で上書きできるようにする。
    var maxToolRounds: Int
    /// チャットの各ターンで、ユーザー発話に対して semantic_search を自動的にかけ、
    /// ヒットしたコードチャンクを system message として注入するかどうか。
    /// LLM がツールを叩いて探索する手数を減らせる一方、関係薄いチャンクが混じると
    /// コンテキストを圧迫するので minScore 等で厳しめに濾している。
    /// 切り戻しできるようトグルにしておく。
    var enableCodeAutoRAG: Bool
    /// 計測 / デバッグ用に `tools[]` を絞り込むスイッチ。`.full` 以外は本番動作と
    /// 違うのでチャットの正常動作は壊れる前提 (LLM が呼びたいツールが無い)。
    /// PoC のサンプル取得が終わったら必ず `.full` に戻すこと。
    var toolBenchmarkMode: ToolBenchmarkMode
    /// 新規セッション作成時に snapshot される既定のセッション権限モード。
    /// 「探索 / 編集 / コマンド実行」のいずれか。`runConversation` や `ChatView`
    /// は **必ず `session.mode` を参照** し、この値を直接読むのは
    /// `ChatService.newSession()` の中だけにすること: 既存セッションへ
    /// retroactive に効かせると、進行中の prompt cache prefix と権限境界を
    /// 同時に壊してしまう。
    var defaultSessionMode: SessionMode

    /// 1 セッション (= ChatSession 単位) で許可する `web_search` ツールの呼び出し
    /// 回数上限。Gemini API は 1 リクエストあたり grounding 課金が発生する有償
    /// サービスなので、LLM がループで暴走したときの実費被害を抑える上限として
    /// 機能する。0 以下に設定すると web_search は事実上無効化される。
    /// 環境変数 `GEMINI_API_KEY` が未設定なら、この上限とは別にツール側で
    /// 「キー未設定」エラーを返してそもそも API を叩かない。
    var webSearchMaxCallsPerSession: Int

    /// `web_search` で叩く Gemini モデル ID。`generateContent` エンドポイントの
    /// パスに埋め込まれる。default は公式の grounding 対応モデル一覧に載って
    /// いる `gemini-2.5-flash`。新しいモデルを試したい時に書き換えられるが、
    /// preview モデル (`*-preview`) は grounding の free 枠対象外で 429 が
    /// 早期に返るケースが観測されているので注意。grounding 未対応モデルを
    /// 指定すると `groundingChunks` が空のまま返ってきて、ツール側で
    /// UNGROUNDED 警告付き出力にフォールバックする (= 安全側に倒れる)。
    var webSearchModel: String

    /// `web_fetch` ツールが `sandbox-exec` を介さずに curl を起動するのを許可
    /// するかどうか。default は `false` (= sandbox-exec が無い / 失敗するなら
    /// web_fetch 自体を unavailable にする fail-closed 方針)。
    /// `true` にするのは「sandbox-exec が将来 macOS から完全削除されたが
    /// それでも web_fetch を使いたい」上級者向けエスケープハッチ。プロセス
    /// 単位の sandboxing が外れる代わりに、Swift 側の URL 検証 / SSRF block /
    /// curl の引数ガード / 出力サニタイズだけが防御層になる。
    var webFetchAllowUnsandboxed: Bool

    /// ベンチマーク run のタグ。`stream_round` JSONL に `bench_slug` として乗る。
    /// 値を user message に混ぜると `user_bytes` 等の計測値を汚すので、別経路で
    /// 渡してログにだけ出す設計。`bench/` 配下のプロンプトを実行する前に
    /// `settings.yaml` で `bench_slug: bench-shallow` のように設定し、計測完了後に
    /// 空文字に戻す運用を想定。空文字 / nil の通常運用では JSONL に出さない。
    var benchSlug: String?

    /// 補助 LLM 機能 (タイトル自動生成・将来の slash 補完 / 要約) のオプトイン状態。
    /// SemanticSearchState と対称。
    var auxiliaryLLMState: AuxiliaryLLMState

    /// 補助 LLM のモデル variant。default は `.udQ4KXL` (Gemma 3 4B Unsloth Dynamic)。
    var auxiliaryModelVariant: AuxiliaryModelVariant

    /// 直近の補助 LLM サーバー起動失敗の理由 (UI 表示 / バックオフ判定用)。
    /// 成功すると nil にリセットされる。永続化することで、アプリ再起動を跨いだ
    /// 失敗状態の継続を表現できる。
    var auxiliaryLastStartFailureReason: String?

    /// 補助 LLM サーバーの自動起動を抑制するクールダウン期限。
    /// 起動失敗が連続したときに `AuxiliaryLLMService` が設定する。この期限を過ぎる
    /// まで `refreshStatus()` は自動 start を skip して `.backoffCoolingDown` に
    /// 留まる。codex review (M4) の起動ループ防止策。
    var auxiliaryStartBackoffUntil: Date?

    /// `run_command` の labeled 出力で末尾に表示する行数 (`tail`)。ローカル LLM の
    /// プロンプト膨張を抑えるための調整ノブ。handler が呼び出しごとに live 読みする
    /// ので、`yq` で書き換えればアプリ再起動なしで次回呼び出しから反映される。
    var runCommandTailLines: Int

    /// `run_command` の labeled 出力に inline 表示する error/warning マッチ行の最大数。
    /// これを超えたマッチ行はフルログ (`read_command_log`) 側に回す。
    var runCommandErrorLineCap: Int

    /// `run_command` のフルログ (`logs/commands/cmd-*.log`) の保持日数。
    /// 呼び出しごとに best-effort で古いログを掃除する閾値。
    var runCommandLogRetentionDays: Int

    static let defaultBaseDirectory = "~/.local-model-wrangler"
    static let defaultUvPath = "~/.local/bin/uv"
    static let defaultMlxVenvPath = "~/venvs/mlx/bin/mlx_lm.server"
    static let defaultMaxToolRounds = 30
    static let defaultEnableCodeAutoRAG = true
    static let defaultToolBenchmarkMode: ToolBenchmarkMode = .full
    static let defaultDefaultSessionMode: SessionMode = .explore
    static let defaultWebSearchMaxCallsPerSession = 50
    /// `gemini-2.5-flash` を default に採用。理由:
    /// - 公式の grounding 対応モデル一覧に掲載されている安定版
    ///   (https://ai.google.dev/gemini-api/docs/grounding)
    /// - preview モデル (`*-preview`) は AI Studio のレート制限表示上は RPD が
    ///   大きく見えても、grounding 経由で叩くと free tier だと 429
    ///   RESOURCE_EXHAUSTED が早期に返るケースが実機で確認されている。
    ///   free 枠の grounding 対象から外れている可能性が高く、billing 設定
    ///   なしの運用には向かない
    /// - 万一 grounding が外された / 動かなくなった場合も、UNGROUNDED 警告
    ///   付き出力にフォールバックするので安全側に倒れる
    ///
    /// NOTE: Gemini API のレート制限値 (RPM / TPM / RPD) と grounding の課金
    /// 構造 (free 枠 / 超過時単価) は Google が予告なく変更しうる。最新値は
    /// AI Studio の「レート制限」ページと公式 pricing ドキュメントで確認する
    /// こと。実用的に web_search を回したい場合は AI Studio で billing を
    /// 有効化して Tier 1+ にするのが無難 (free tier だとモデル全体の RPD が
    /// 厳しく、grounding 専用の free 枠も実質使えない構造)。
    static let defaultWebSearchModel = "gemini-2.5-flash"
    static let defaultWebFetchAllowUnsandboxed = false
    static let defaultBenchSlug: String? = nil
    static let defaultAuxiliaryLLMState: AuxiliaryLLMState = .undecided
    static let defaultAuxiliaryModelVariant: AuxiliaryModelVariant = .udQ4KXL
    static let defaultRunCommandTailLines = 20
    static let defaultRunCommandErrorLineCap = 8
    static let defaultRunCommandLogRetentionDays = 7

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
            runCommandLogRetentionDays: defaultRunCommandLogRetentionDays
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
        runCommandLogRetentionDays: Int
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
    }

    init(from decoder: Decoder) throws {
        // 全フィールドを `decodeIfPresent ?? デフォルト` で読む。1 フィールドでも
        // 失敗すると `init(from:)` が throw して `AppSettingsService.load` が
        // `settings = .default` で全体を巻き戻す挙動になっていた。例えば新しい enum 値
        // が追加された後に古い YAML を開くと `embeddingModelVariant` で失敗 →
        // `maxToolRounds: 50` も含めて全部 default に戻る、という事故が起きる。
        // 各フィールドが個別にデフォルトに落ちるだけにして、無関係な設定が
        // 巻き添えで消えないようにする。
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
        // 空文字 / 空白だけでなく path injection 候補文字も decode 時点で弾いて
        // default に救済する。`BuiltinWebSearchTool.isValidModelName` の runtime
        // 検証と同じ判定を共有することで、不正値が memory に載らない。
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
        // 空文字も nil 扱いに正規化 (settings.yaml で空文字を書いた場合の救済)。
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
        // run_command の出力調整ノブ。暴走値 (負数 / 0 / 過大) を sane 範囲に
        // クランプして、labeled 結果が空になったり外側 16KB cap を超えたりしない
        // ように守る。
        let rawTailLines = (try? c.decodeIfPresent(Int.self, forKey: .runCommandTailLines))
            .flatMap { $0 } ?? Self.defaultRunCommandTailLines
        runCommandTailLines = min(max(rawTailLines, 0), 500)
        let rawErrorLineCap = (try? c.decodeIfPresent(Int.self, forKey: .runCommandErrorLineCap))
            .flatMap { $0 } ?? Self.defaultRunCommandErrorLineCap
        runCommandErrorLineCap = min(max(rawErrorLineCap, 0), 100)
        let rawRetentionDays = (try? c.decodeIfPresent(Int.self, forKey: .runCommandLogRetentionDays))
            .flatMap { $0 } ?? Self.defaultRunCommandLogRetentionDays
        runCommandLogRetentionDays = min(max(rawRetentionDays, 0), 365)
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
    }
}
