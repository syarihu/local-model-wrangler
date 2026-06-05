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

### Builtin Tools（チャットから LLM が呼べる）
| ツール | 用途 |
|---|---|
| `list_directory` / `read_file` | ファイル探索 |
| `search_files` / `search_files_regex` | glob / 正規表現でファイル名検索 |
| `grep` | 内容検索 |
| `git` | `log` / `diff` / `show` / `blame` 等の読み取り系のみ |
| `gh` | `pr view/list/diff`, `issue view/list`, `search`, `run view/list` 等の読み取り系のみ |

すべてアプリ内ネイティブ実装。HTTP ラウンドトリップなし、出力は 32KB ハードキャップ、再帰走査は `node_modules`/`Pods`/`build`/`dist`/`target`/`DerivedData`/`__pycache__`/`vendor` を自動スキップ、`grep` の長い行は 500 文字で切り詰め。

外部 MCP サーバーを追加登録すれば名前衝突しない範囲で併用可能（GitHub MCP・Notion MCP 等を後付け可能）。

### メニューバー
- 表示モード切替（アイコンのみ / アイコン + 状態ドット / アイコン + モデル名）— ノッチ右側で他アプリに押し出される問題対策
- 状態色付き SF Symbol（`brain.head.profile`）で running / starting / stopped / error を表示
- 「チャット」項目から直接チャットタブを開ける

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
├── Package.swift                       # SPM マニフェスト (macOS 15, Yams 依存)
├── build.sh                            # ビルド + .app パッケージ + 任意インストール
├── lint.sh / gen-xcode.sh
├── Info.plist
└── local-model-wrangler/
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
