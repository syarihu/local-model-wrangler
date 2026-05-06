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
        case benchSlug = "bench_slug"
    }
}
