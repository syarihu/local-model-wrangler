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
| `git` | `log` / `diff` / `show` / `blame` 等の読み取り系のみ | explore |
| `gh` | `pr view/list/diff`, `issue view/list`, `search`, `run view/list` 等の読み取り系のみ | explore |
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

### メニューバー
- 表示モード切替（アイコンのみ / アイコン + 状態ドット / アイコン + モデル名）— ノッチ右側で他アプリに押し出される問題対策
- 状態色付き SF Symbol（`brain.head.profile`）で running / starting / stopped / error を表示
- 「チャット」項目から直接チャットタブを開ける

## コマンドラインクライアント（`lmw`)

ビルドではアプリ用のシンクライアント `lmw` も生成されます（Docker Desktop 型: Mac アプリが LLM サーバー・エージェントループ・ツール・承認を持ち、`lmw` は `~/.local-model-wrangler/cli.sock` の Unix ドメインソケット越しに駆動するだけ）。アプリが起動している必要があります。カレントディレクトリが探索対象に登録されていれば、そのリポジトリがセッションのターゲットになります。

```bash
lmw                                  # ターミナルで対話チャット（Claude Code 風 UI）
lmw --mode explore|edit|command|auto_command
lmw -p "..."                         # ワンショット: プロンプトを1回送りターン完了を待って出力し終了（ベンチ / スクリプト用）
lmw -p "..." --timeout 120           # ターンが N 秒を超えたらキャンセルして失敗終了
lmw run claude [-- claude-args...]   # Claude Code をアプリ管理のローカルサーバーに向けて起動（ollama run 風）
lmw run codex  [-- codex-args...]    # Codex も同様
```

`lmw run` は外部エージェントの接続先をアプリ管理のローカルサーバーに向けます。Claude Code 用の Anthropic 互換プロキシは必要に応じて自動起動します（モデル再ロード不要）。ワンショット（`-p`）は承認要求を自動で拒否します。セッション内コマンドは `/help` を参照してください。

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
| `repos/<id>/` | クローン済みリポジトリ |
| `models/` | ローカル GGUF モデル置き場（推奨） |

## 構成

```
local-model-wrangler/
├── Package.swift                       # SPM マニフェスト (macOS 15, Yams); products: local-model-wrangler (アプリ) + lmw (CLI)
├── build.sh                            # ビルド + .app パッケージ + 任意インストール
├── lint.sh / gen-xcode.sh
├── Info.plist
├── lmw-protocol/                       # LMWProtocol: 共有 Codable メッセージ型 + NDJSON フレーミング (アプリ <-> CLI)
├── lmw-cli/                            # lmw: Unix ソケット越しのシンクライアント (REPL / ワンショット / run claude|codex)
└── local-model-wrangler/               # メニューバーアプリ + デーモン
    ├── LocalModelWranglerApp.swift         # @main + AppDelegate
    ├── Models/
    │   ├── AppSettings.swift           # ~/.local-model-wrangler 設定 + 表示モード
    │   ├── ChatSession.swift           # チャット履歴 / メッセージ / ツール呼び出し
    │   ├── ExplorationTarget.swift     # 探索対象リポジトリ
    │   ├── ModelsConfig.swift          # モデル定義スキーマ
    │   ├── RepoConfig.swift            # リポジトリ + MCP サーバー定義
    │   └── ServerStatus.swift
    ├── Services/
    │   ├── AppSettingsService.swift    # settings.yaml の I/O
    │   ├── ConfigService.swift         # models.yaml の I/O
    │   ├── RepoService.swift           # repos.yaml + clone / pull / build
    │   ├── ProcessManager.swift        # LLM サーバープロセス管理
    │   ├── MCPServerManager.swift      # 複数 MCP サーバーの起動管理
    │   ├── ServerHealthMonitor.swift   # ヘルスチェック
    │   ├── ChatService.swift           # チャット会話ループ + ツールコール
    │   ├── MCPClient.swift             # JSON-RPC over Streamable HTTP
    │   ├── BuiltinToolProvider.swift   # ファイル探索ツール (in-process)
    │   ├── BuiltinShellTools.swift     # gh / git CLI ラッパー
    │   ├── BackendStatsService.swift   # context / t/s ライブ統計
    │   └── ExplorationTargetService.swift
    ├── UI/
    │   ├── StatusBarManager.swift      # メニューバーアイテム
    │   ├── SettingsWindow.swift        # 設定ウィンドウ + タブ状態
    │   ├── SettingsFormView.swift      # ルート TabView
    │   ├── ServerManagementView.swift  # サーバー管理ダッシュボード
    │   ├── GeneralSettingsView.swift   # 一般設定 sheet
    │   ├── ChatView.swift              # チャット UI (HSplitView, ChatTextEditor)
    │   ├── MarkdownText.swift          # 自前 Markdown レンダラー
    │   ├── LogViewerWindow.swift / LogViewerView.swift
    └── Utilities/
        ├── PathResolver.swift          # ~/.local-model-wrangler パス解決
        ├── ShellHelper.swift           # zsh -l -c でログインシェル実行
        └── CommandLineBuilder.swift    # llama-server / mlx_lm.server 引数構築
```

## ライセンス

[Apache License 2.0](LICENSE)
