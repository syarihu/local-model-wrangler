# Local Model Wrangler

[English](README.md) | **日本語**

<img alt="local-model-wrangler-logo" src="docs/images/local-model-wrangler-logo.png" />

ローカルLLM (llama.cpp / MLX) を起動・管理し、内蔵チャットで自分のコードベースを探索できる macOS メニューバーアプリです。

## 機能

### サーバー管理
- llama.cpp / mlx_lm.server の起動・停止をメニューバーから一元管理
- 複数モデルをワンクリック切替（GGUF ファイル / HuggingFace Repo どちらも対応）
- llama.cpp バックエンドは `n_ctx`, `--n-gpu-layers`, サンプラーパラメータ（temp / top-p / 等）をフォームから編集
- MLX Proxy（Claude Code 連携用 Anthropic 互換）の同時起動オプション
- リポジトリ自動クローン・ビルド（llama.cpp / claude-code-mlx-proxy）
- ビルドエラー時の cmake / Xcode 再選択フローを自動検出
- 任意の MCP サーバー（Streamable HTTP / 標準 HTTP）を repos.yaml に追加して同時起動可能

### 内蔵チャット
- アプリ内蔵のチャットタブで OpenAI 互換ストリーミング (`/v1/chat/completions`) に直接接続
- IME 対応エディタ（NSTextView ベース、Enter 送信 / Shift+Enter 改行）
- 探索対象リポジトリを複数選択して横断探索
- アシスタント応答を Markdown レンダリング（コードブロック・リスト・heading・inline 装飾、コピー可）
- ライブステータスバー: `Context: 1234/65536 (1.9%)  Output: 287  53.8 t/s`（85% 超で警告色）
- ターン全体のライブタイマーと完了時の合計表示
- ツール呼び出しは折りたたみカードで一覧化、クリックで展開

### セッションモード

各チャットセッションは 4 つの権限モードのいずれかで動作します。最初のメッセージ送信前に選び、**セッション中は固定**です（途中で露出ツールを変えるとプロンプト先頭が書き換わり、llama.cpp のプロンプトキャッシュが壊れるため）:

| モード | 権限 |
|---|---|
| `explore` | 読み取り専用。ファイル / セマンティック探索と読み取り系 `git` / `gh` のみ。 |
| `edit` | ローカル書き込みを追加: `Write` / `Edit` / `git_commit` / `git_create_branch`。 |
| `command` | リモート・シェルを追加: `git_push` / `gh_pr_create` / `run_command` / `web_fetch`。 |
| `auto_command` | `command` と同じだが `run_command` を自動実行。危険パターンとリモート push は承認を求めます。 |

破壊的 / リモート / シェル操作はインライン承認パネル（`WriteApprovalService`）を経由します。

### Builtin Tools（チャットから LLM が呼べる）
| ツール | 用途 | 最小モード |
|---|---|---|
| `list_directory` / `read_file` | ファイル探索（`read_file` は `offset` / `limit` 対応） | explore |
| `search_files` / `search_files_regex` | glob / 正規表現でファイル名検索 | explore |
| `grep` | 内容検索 | explore |
| `semantic_search` | 索引済み探索対象に対する埋め込みベースのセマンティックコード検索 | explore |
| `git` | `log` / `diff` / `show` / `blame` 等の読み取り系のみ。読み取り系以外のオプションと、ターゲット外のパスは拒否する | explore |
| `gh` | `pr view/list/diff`, `issue view/list`, `search`, `run view/list` 等の読み取り系のみ。`--web` と、jq 式の `env` は拒否する | explore |
| `web_search` | 外部 API 経由の Web 検索 | explore |
| `current_datetime` | 現在日時（常時利用可能） | explore |
| `Write` / `Edit` | ファイルの作成 / 編集 | edit |
| `git_commit` / `git_create_branch` | ローカルコミットとブランチ作成 | edit |
| `git_push` / `gh_pr_create` | push と pull request 作成 | command |
| `run_command` | 任意シェルコマンド実行（承認必須） | command |
| `web_fetch` | 任意 URL の取得（承認必須） | command |
| `read_command_log` | 直前の `run_command` の全ログを読む | command |

すべてアプリ内ネイティブ実装。HTTP ラウンドトリップなし、出力は 16KB ハードキャップ、再帰走査は `node_modules`/`Pods`/`build`/`dist`/`target`/`DerivedData`/`__pycache__`/`vendor` を自動スキップ、`grep` の長い行は 500 文字で切り詰め。

外部 MCP サーバーを追加登録すれば名前衝突しない範囲で併用可能（GitHub MCP・Notion MCP 等を後付け可能）。

### プロジェクトの指示ファイルと `semantic_search`

各ターゲットのルート直下にある `CLAUDE.md` と `AGENTS.md` は、システムプロンプトに入ります。索引がなくても読み込まれます。`@import` 行は展開しません。

- 上限はセッション全体で 8 KiB です。ターゲット内では `CLAUDE.md` を優先します。途中で切った場合は、続きの読み方を注記します。
- 最初のターンで読んだ内容をセッションの終わりまで使います。途中でファイルが変わっても反映しません。
- 信頼していないフォルダのファイルは読みません。
- `semantic_search` は、セッションのターゲットにコード索引がある場合だけ使えます。セッションの途中で作った索引は、次のセッションから使います。

### メニューバー
- 表示モード切替（アイコンのみ / アイコン + 状態ドット / アイコン + モデル名）— ノッチ右側で他アプリに押し出される問題対策
- 状態色付き SF Symbol（`brain.head.profile`）で running / starting / stopped / error を表示
- 「チャット」項目から直接チャットタブを開ける

## コマンドラインクライアント（`lmw`)

ビルドではアプリ用のシンクライアント `lmw` も生成されます（Docker Desktop 型: Mac アプリが LLM サーバー・エージェントループ・ツール・承認を持ち、`lmw` は `~/.local-model-wrangler/cli.sock` の Unix ドメインソケット越しに駆動するだけ）。アプリが起動していなければ `lmw` が開き、LLM サーバーの起動も `lmw` から行えます（[アプリとサーバーの起動](#アプリとサーバーの起動)）。カレントディレクトリが探索対象に登録されていれば、そのリポジトリがセッションのターゲットになります。登録されていない場合は[未登録のフォルダ](#未登録のフォルダ)を参照してください。

```bash
lmw                                  # ターミナルで対話チャット（Claude Code 風 UI）
lmw --mode explore|edit|command|auto_command
lmw --trust                          # 確認せずに現在のフォルダを信頼する
lmw --start-server                   # 確認せずに LLM サーバーを起動する
lmw -p "..."                         # ワンショット: プロンプトを1回送りターン完了を待って出力し終了（ベンチ / スクリプト用）
lmw -p "..." --timeout 120           # ターンが N 秒を超えたらキャンセルして失敗終了
lmw --prompt-file prompt.txt         # ワンショットのプロンプトを UTF-8 ファイルから読む
lmw review [base] [--uncommitted]    # 現在のブランチ（または未コミットの変更）をレビューする
git diff main...HEAD | lmw -m explore --stdin --format plain
git diff main...HEAD | lmw -m explore -p "Review this diff" --stdin --format json --max-continuations 3
lmw run [--start-server] claude [-- claude-args...]   # Claude Code をアプリ管理のローカルサーバーに向けて起動（ollama run 風）
lmw run [--start-server] codex  [-- codex-args...]    # Codex も同様
```

ワンショット用オプション（`-p`/`--prompt`、`--prompt-file`、`--stdin` のいずれかで有効）:
- `--stdin`: 標準入力からプロンプトを読む。`--prompt` / `--prompt-file` と併用すると空行を挟んで末尾に連結する。
- `--prompt-file PATH`: UTF-8 ファイルからプロンプトを読む。
- `--format pretty|plain|json`: 出力形式（既定: `pretty`）。`plain` は最終回答だけを stdout に出し（バナー・フッター・折り返しなし）、診断情報は stderr に出す。`json` は構造化された JSON オブジェクト（`text`, `reason`, `pending_continuation`, `elapsed_ms`, `context_used`, `context_max`, `tokens_per_second`, `continuations`, `mode`, `targets`, `error`）を stdout に出し、診断情報は stderr に出す。
- `--max-continuations N`: ツールラウンド上限で止まったときに `continue_turn` を最大 `N` 回まで自動送信する（既定: `0`。ベンチで途中停止を exit 1 にする既存規約を維持）。
- `--wait-timeout SECS`: アプリ側で別ターンが実行中（`busy`）のとき、即座に失敗せず最大 `SECS` 秒までバックオフ待機してリトライする（既定: `0`）。
- `--timeout SECS`: ターンが `SECS` 秒を超えたらキャンセルして失敗終了する。アプリとサーバーの起動待ちの時間は含まない。

`lmw run` は外部エージェントの接続先をアプリ管理のローカルサーバーに向けます。Claude Code 用の Anthropic 互換プロキシは必要に応じて自動起動します（モデル再ロード不要）。ワンショットモードは承認要求を自動で拒否します。セッション内コマンドは `/help` を参照してください。

### 変更のレビュー

`lmw review [base]` は、現在のブランチのコミット済みの変更（`base...HEAD`）を `explore` モードでローカルモデルにレビューさせます。`base` を省略すると、デフォルトブランチ（`origin/HEAD`、なければ `origin/main`、`origin/master`、`main`、`master` の順）と比較します。`--uncommitted` を付けると、代わりにステージ済み、未ステージ、未追跡の変更をレビューします。

大きな差分は複数に分けて送り、最後にファイルをまたぐ問題を確認するターンを追加します。バイナリファイル、ロックファイル、1 MB を超える未追跡ファイル、テキストではない未追跡ファイルはレビューせず、一覧に表示します。削除されたファイルはファイル名だけを送り、500 文字を超える行は途中で切ります。ターミナルで `pretty` 形式のときは、レビュー後もチャットを続けられます。`--format plain` は指摘を1行に1件ずつ、`--format json` は1つのオブジェクト（`findings`、`reason`、`skipped`、`incomplete_parts` など）を出力します。出力して終了する実行の終了ステータスは、レビューが完了した（指摘の有無は問いません）か対象がなければ 0、完了しなければ 1、使い方の誤りは 2 です。チャットを続ける場合は、チャットの終了ステータスになります。`--wait-timeout`（デフォルト 300）、`--timeout`、`--trust`、`--start-server` も指定できます。

### アプリとサーバーの起動

アプリが起動していなければ `lmw` が開きます。LLM サーバーが停止していて、stdin と stderr がターミナルの場合は、起動するかを確認します。起動すると答えると、アプリが選択中のモデルでサーバーを起動し、`lmw` は読み込みが終わるまで待ちます。すでに読み込み中なら確認せずに待ちます。サーバーを起動するのは常にアプリで、`lmw` が直接起動することはありません。

ワンショット実行と、標準入力をパイプで渡す実行では、`--start-server` を付けない限りサーバーを起動しません。ターミナルで `--start-server` を付けると、確認を省略します。`lmw run` ではエージェント名より前に指定してください。このオプションに対応した版のアプリが必要です。

アプリは `~/Applications`、`/Applications` の順に探します。起動に失敗した場合は、理由を表示して終了コード 1 で終了します。`--format json` では `reason` が `app_start_failed`、`server_start_failed`、`server_start_unsupported` のいずれかになります。待ち時間の上限は、アプリが接続を受け付けるまでが 30 秒、モデルの読み込みが 300 秒です。Ctrl+C や時間切れで止まるのは待機だけで、アプリは読み込みを続けます。サーバーの停止はメニューバーから行います。

### 未登録のフォルダ

登録済みの探索対象の外でも、`lmw` はそのフォルダをセッションのターゲットにできます。登録済みの一覧には追加しません。ターゲットになるのは git のルートで、git リポジトリの外ではカレントディレクトリです。git worktree はそれぞれ別のフォルダとして扱います。登録済みリポジトリに作ったばかりの worktree は、登録済みのターゲットとして認識します。

初回はフォルダを信頼するかを確認し、回答を `config/trusted_folders.yaml` に保存します。信頼はサブフォルダにも及びます。断った場合はツールを使わない通常のチャットになります。回答を変えるには、そのフォルダで `lmw --trust` を実行します。ホームディレクトリとその上位、`/` はターゲットにしません。

ワンショット実行とパイプ実行では確認できません。信頼していないフォルダでは `explore` モードに限られ、`git` は使えず、`gh` は `cwd` なしでのみ実行できます。`--mode edit` 以上を指定するとエラーになります。`--trust` を付けると、その実行に限って制限がなくなります（回答は保存しません）。

ターゲットはセッション開始時に決まり、途中で変わりません。アプリの画面では、フォルダを信頼している間だけ、そのセッションでターゲットとして使います。未登録のフォルダでは `semantic_search` とプロジェクトのスラッシュコマンドは使えません。

ファイル系ツール（`read_file`、`list_directory`、`search_files`、`search_files_regex`、`grep`）、`git` と `gh` の `cwd`、書き込み系とコマンド実行系のツールは、セッションのターゲットの中に限られます。シンボリックリンクを経由するパスも同様です。

## 要件

- macOS 15.0+ (Sequoia)
- Apple Silicon Mac
- Xcode コマンドラインツール（llama.cpp ビルド用）
- `uv`（MCP / MLX Proxy 用、`~/.local/bin/uv` または Homebrew）
- MLX を使う場合: `mlx_lm` を `~/venvs/mlx/bin/mlx_lm.server` 等にインストール
- GitHub ツールを使う場合: `gh` CLI（Homebrew で `brew install gh`、`gh auth login` 済）

## ビルド

```bash
./build.sh             # .app バンドル生成
./build.sh --install   # ~/Applications にコピー
```

生成物:
- `.build/release/local-model-wrangler` — 実行バイナリ
- `.build/release/Local Model Wrangler.app` — アプリバンドル
- `~/Applications/Local Model Wrangler.app` — `--install` 時

## 起動と初期セットアップ

1. `./build.sh --install` 後、Spotlight から「Local Model Wrangler」を起動
2. 初回起動で `~/.local-model-wrangler/` 配下に設定ディレクトリと `repos.yaml`（llama.cpp / claude-code-mlx-proxy のデフォルトエントリ）が作られる
3. メニューバーアイコンから「設定」→「サーバー管理」を開く
4. llama.cpp の「クローン」→「ビルド」を実行
5. 「モデル設定」タブで使う GGUF / MLX モデルを登録
6. メニューバーから対象モデルを選んで「起動」
7. 「チャット」タブを開いて、対象リポジトリを選んで質問

## 設定ファイル

すべて `~/.local-model-wrangler/` 配下:

| ファイル | 内容 |
|---|---|
| `config/settings.yaml` | ベースディレクトリ・uv パス・mlx_lm.server パス・メニューバー表示モード |
| `config/models.yaml` | モデル定義（GGUF パス・hfRepo・サンプラー等） |
| `config/repos.yaml` | リポジトリ + MCP サーバー定義 |
| `config/exploration_targets.yaml` | チャットの探索対象リポジトリ |
| `config/trusted_folders.yaml` | 未登録フォルダを信頼するかの回答（手で編集できます） |
| `repos/<id>/` | クローン済みリポジトリ |
| `models/` | ローカル GGUF モデル置き場（推奨） |

## アーキテクチャとディレクトリ構成

本プロジェクトは Swift 6 の Strict Concurrency に準拠した階層型マルチターゲット構成（Swift Package Manager）を採用しています。

```mermaid
flowchart TD
    subgraph Executable["実行可能バイナリ"]
        App["local-model-wrangler (macOS アプリ)"]
        CLI["lmw (CLI 端末)"]
    end

    subgraph Presentation["Presentation 層"]
        DesignSystem["DesignSystem"]
        AppState["AppState"]
    end

    subgraph Domain["Domain 層"]
        ChatCore["ChatCore"]
        ToolDomain["ToolDomain"]
        IndexDomain["IndexDomain"]
    end

    subgraph Infrastructure["Infrastructure 層"]
        Storage["Storage"]
        ServerManagement["ServerManagement"]
        MCPClient["MCPClient"]
    end

    subgraph Core["Core 層"]
        Model["Model"]
        CommandSecurity["CommandSecurity"]
        Utility["Utility"]
        Protocol["LMWProtocol (Wire)"]
    end

    App --> Presentation
    App --> Domain
    App --> Infrastructure
    App --> Core
    CLI --> Protocol

    Presentation --> Domain
    Presentation --> Core

    Domain --> Infrastructure
    Domain --> Core

    Infrastructure --> Core
```

### ターゲットと責務一覧

| レイヤー | ターゲット | 主な構成要素 / 責務 |
|---|---|---|
| **Core** | `Utility` | プロジェクト横断の共通基盤: `Locked<T>`, `PathResolver`, `ShellHelper`, `OutputCaps`, `ProcessRunner`, `ConfigFile<T>`, `LogBuffer` |
| | `CommandSecurity` | コマンド実行のセキュリティ検証: `CommandSecurityPolicy`（サブコマンド・引数 allowlist、危険文字・パイプライン検知）、`SSRFGuard`（プライベート IP・ループバック遮断） |
| | `Model` | 純粋な不変ドメイン値型: `AppSettings`, `ModelsConfig`, `RepoConfig`, `ServerStatus`, `ChatMessage`, `ChatSession`, `ToolInvocation`, `ToolOutcome`, `SessionMode`, `SlashCommand` |
| | `LMWProtocol` | アプリ本体デーモンと `lmw` CLI 間の Wire DTO および改行区切り JSON（NDJSON）フレーミング |
| **Infrastructure** | `Storage` | 設定永続化とディスク I/O: `ConfigService` (`models.yaml`), `RepoService` (`repos.yaml`), `KeychainService`, `EmbeddingCacheService` |
| | `ServerManagement` | ローカル LLM プロセス管理と死活監視: `CommandLineBuilder` (llama.cpp/MLX 引数組み立て), `ProcessManager`, `ServerHealthMonitor`, `BackendStatsService`, `MCPServerManager`, `EmbeddingServerService`, `ServerPort` |
| | `MCPClient` | Model Context Protocol クライアント: `MCPClient` (Streamable HTTP / stdio 経由の JSON-RPC), `MCPStdioTransport`, `MCPOAuthService`, `LoopbackCallbackServer`, `ExternalMCPService`, `MCPRegistry` |
| **Domain** | `ToolDomain` | ツール実行基盤: `BuiltinTool` プロトコル, `ToolEnvironment`, 各種ツール（`BuiltinFileTools`, `BuiltinGitTools`, `BuiltinGitHubTools`, `BuiltinCommandTools`, `BuiltinShellTools`, `BuiltinDatetimeTool`）, `MCPTool` |
| | `IndexDomain` | コード索引・コンテキスト収集: `SemanticIndexService`（チャンキングと埋め込みベクトル検索）, `GlobalContextIndexService`（リポジトリ構造とルール収集）, `FSEventsWatcher`, `IndexJanitorService` |
| | `ChatCore` | チャットターンロジック: `ToolCallPlanner`（未提示ツール排除・重複排除・並行/直列レーン分割）, `ToolRoundTracker`（キャンセル時に未完了のツール呼び出しを確定）, `ToolCallAccumulator`（ストリーミングで届くツール呼び出しの断片を結合）, `ToolCallIDs`（ツール呼び出し ID をセッション内で一意化）, `RoundReadBudget`（同一ラウンド内の並行ファイル読み込みバイト数公平配分）, `ToolCallParser`, `SystemPromptBuilder`, `SessionTitleGenerator`, `SlashCommandParser` |
| **Presentation** | `DesignSystem` | 再利用可能な SwiftUI/AppKit UI コンポーネント: `MarkdownText`, `MonospacedTextView`, `ChatZoom` |
| | `AppState` | `@MainActor` 隔離された状態ストア: `ChatSessionStore`, `ChatSession`, `SettingsWindowState`, `ChatFontScaleService`, `ExplorationTargetService`, `AppSettingsService` |
| **Executable** | `local-model-wrangler` | macOS メニューバーアプリ（`LocalModelWranglerApp.swift`）、チャット画面（`ChatView`）、承認パネル（`WriteApprovalService`）、ストリーミング推論（`ChatService.swift`） |
| | `lmw` | Unix ドメインソケット (`~/.local-model-wrangler/cli.sock`) 経由でアプリを操作するターミナル CLI |

### リポジトリ構成

```
local-model-wrangler/
├── Package.swift                       # SPM マニフェスト（macOS 15, Yams, 11ライブラリ + 2実行ターゲット）
├── build.sh                            # ビルド自動化スクリプト（静的解析・リリースビルド・.app パッケージング）
├── scripts/
│   └── build-app.sh                    # .app バンドルの組み立てと多言語リソース・アイコンの配置
├── Sources/
│   ├── AppState/                       # UI 状態管理・Observable ストア
│   ├── ChatCore/                       # 会話プランニング、バジェッティング、プロンプト構築、構文解析
│   ├── CommandSecurity/                # シェルコマンド実行ポリシー・SSRF 防御
│   ├── DesignSystem/                   # 再利用可能 UI 部品（Markdown、等幅テキスト、ズーム管理）
│   ├── IndexDomain/                    # セマンティック検索、グローバルコンテキスト、ファイル監視
│   ├── MCPClient/                      # 外部 MCP サーバー接続・OAuth 認証
│   ├── Model/                          # 純粋ドメイン値型・エンティティ定義
│   ├── ServerManagement/               # llama.cpp / MLX サーバープロセス制御・ヘルス監視
│   ├── Storage/                        # YAML 設定管理・Keychain・埋め込みキャッシュ
│   ├── ToolDomain/                     # Builtin ツール群（File, Git, GitHub, Command, Datetime）& MCP
│   └── Utility/                        # スレッドセーフ基盤、パス解決、シェル実行、プロセス起動
├── Tests/                              # 各ターゲットの単体テストスイート
├── lmw-protocol/                       # CLI <-> アプリ間 Wire プロトコル・NDJSON フレーミング
├── lmw-cli/                            # ターミナル用シンクライアント（REPL、ワンショット、外部エージェント中継）
└── local-model-wrangler/               # macOS メニューバーアプリ本体
    ├── LocalModelWranglerApp.swift     # @main エントリポイント & AppDelegate
    ├── Services/                       # ChatService, WriteApprovalService, CLI ブリッジ, ベンチマーク
    ├── UI/                             # アプリ固有画面（ChatView, SettingsWindow, StatusBarManager）
    └── Utilities/                      # アプリ固有拡張（Imports.swift, L10n.swift, バックエンド解決）
```

## ライセンス

[Apache License 2.0](LICENSE)
