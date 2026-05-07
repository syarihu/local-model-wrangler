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

    static let defaultBaseDirectory = "~/.local-agent-base"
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
            benchSlug: defaultBenchSlug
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
        benchSlug: String?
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
    }
}
