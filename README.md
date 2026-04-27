# llm-serve-app

ローカルLLMサーバー (llama.cpp / MLX) を管理する macOS メニューバーアプリです。

## 機能

- メニューバーに常駐し、モデルの起動・停止を一元管理
- 複数のプリセットモデルをワンクリックで切り替え
- llama.cpp と MLX の2つのバックエンドをサポート
- MLX モデルでは直接モード（Copilot等向け）と MLX Proxy モード（Claude Code向け）を切り替え可能
- 設定ウィンドウで各モデルのパラメータをGUIから編集
- 変更は `~/dotfiles/config/models.yaml` に自動保存

## 要件

- macOS 15.0+ (Sequoia)
- Apple Silicon Mac (M1以降推奨)
- llama.cpp が `~/git/oss/llama.cpp/build/bin/llama-server` にビルドされていること

### MLX バックエンド追加要件

- `mlx_lm` が `~/venvs/mlx/bin/mlx_lm.server` にインストールされていること
- models.yaml でモデルの `backend: mlx` を指定

### MLX Proxy モード追加要件（Claude Code連携）

MLX Proxy モードを使うと、Claude Code からローカルMLXモデルを利用できます。

1. [claude-code-mlx-proxy](https://github.com/chand1012/claude-code-mlx-proxy) をクローン:
   ```bash
   git clone https://github.com/chand1012/claude-code-mlx-proxy.git ~/git/oss/claude-code-mlx-proxy
   ```

2. 依存関係をインストール:
   ```bash
   cd ~/git/oss/claude-code-mlx-proxy
   uv sync
   ```

3. `uv` が `~/.local/bin/uv` にインストールされていること（パスが異なる場合は `CommandLineBuilder.uvPath` を調整）

4. メニューバーの「MLX Proxy (Claude Code)」をオンにして起動

5. Claude Code 側で環境変数を設定:
   ```bash
   export ANTHROPIC_BASE_URL=http://localhost:8888
   claude
   ```

## ビルド

```bash
# .app バンドルを含むリリースビルド
./build.sh
```

ビルドスクリプトは以下を生成します:

- `.build/release/llm-serve-app` — 実行バイナリ
- `.build/release/LLM Serve.app` — macOS アプリバンドル

## 起動

```bash
# .app バンドルとして起動（ターミナルから切り離されて起動）
open ".build/release/LLM Serve.app"
```

## インストール

```bash
# ~/Applications にインストール
./build.sh --install
```

インストール後は Spotlight や Launchpad から「LLM Serve」で検索して起動できます。

## 設定ファイル

モデル設定は `~/dotfiles/config/models.yaml` に保存されます。

## 構成

```
llm-serve-app/
├── Package.swift                          # SPMマニフェスト
├── llm-serve-app/
│   ├── llm_serve_app.swift                # @main エントリポイント
│   ├── Models/
│   │   ├── ModelsConfig.swift             # YAMLスキーマ定義
│   │   └── ServerStatus.swift             # サーバー状態列挙型
│   ├── Services/
│   │   ├── ConfigService.swift            # YAML I/O
│   │   ├── ProcessManager.swift           # llama.cpp プロセス管理
│   │   └── ServerHealthMonitor.swift      # ヘルスチェック
│   ├── UI/
│   │   ├── StatusBarManager.swift         # メニューバーアイテム
│   │   ├── SettingsWindow.swift           # 設定ウィンドウ
│   │   └── SettingsFormView.swift         # パラメータフォーム
│   └── Utilities/
│       └── CommandLineBuilder.swift       # コマンドライン構築
├── build.sh                               # ビルドスクリプト
└── Info.plist                             # .app バンドル用メタデータ
```
