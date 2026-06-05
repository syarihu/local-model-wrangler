# Local Model Wrangler

**English** | [日本語](README.ja.md)

<img alt="local-model-wrangler-logo" src="docs/images/local-model-wrangler-logo.png" />

A macOS menu bar app that launches and manages local LLMs (llama.cpp / MLX) and lets you explore your own codebases through a built-in chat.

## Features

### Server management
- Start / stop llama.cpp and mlx_lm.server from the menu bar in one place
- One-click switching between multiple models (both GGUF files and HuggingFace repos supported)
- For the llama.cpp backend, edit `n_ctx`, `--n-gpu-layers`, and sampler parameters (temp / top-p / etc.) from a form
- Optional simultaneous launch of MLX Proxy (Anthropic-compatible, for Claude Code integration)
- Automatic repository clone & build (llama.cpp / claude-code-mlx-proxy)
- Auto-detects the cmake / Xcode re-selection flow on build errors
- Add arbitrary MCP servers (Streamable HTTP / plain HTTP) to repos.yaml and launch them together

### Built-in chat
- The in-app chat tab connects directly to OpenAI-compatible streaming (`/v1/chat/completions`)
- IME-friendly editor (NSTextView-based, Enter to send / Shift+Enter for newline)
- Select multiple target repositories and explore across them
- Assistant responses rendered as Markdown (code blocks, lists, headings, inline styles, copyable)
- Live status bar: `Context: 1234/65536 (1.9%)  Output: 287  53.8 t/s` (warning color above 85%)
- Live timer for the whole turn plus a total shown on completion
- Tool calls listed as collapsible cards, click to expand

### Builtin tools (callable by the LLM from chat)
| Tool | Purpose |
|---|---|
| `list_directory` / `read_file` | File exploration |
| `search_files` / `search_files_regex` | File name search by glob / regex |
| `grep` | Content search |
| `git` | Read-only subcommands such as `log` / `diff` / `show` / `blame` |
| `gh` | Read-only subcommands such as `pr view/list/diff`, `issue view/list`, `search`, `run view/list` |

All implemented natively in the app. No HTTP round trips, output hard-capped at 32KB, recursive traversal automatically skips `node_modules`/`Pods`/`build`/`dist`/`target`/`DerivedData`/`__pycache__`/`vendor`, and `grep` truncates long lines at 500 characters.

External MCP servers can be registered alongside the builtin tools as long as names don't collide (GitHub MCP, Notion MCP, etc. can be added later).

### Menu bar
- Switchable display modes (icon only / icon + status dot / icon + model name) — a workaround for getting pushed out by other apps to the right of the notch
- Status-colored SF Symbol (`brain.head.profile`) showing running / starting / stopped / error
- Open the chat tab directly from the "Chat" menu item

## Requirements

- macOS 15.0+ (Sequoia)
- Apple Silicon Mac
- Xcode command line tools (for building llama.cpp)
- `uv` (for MCP / MLX Proxy; `~/.local/bin/uv` or Homebrew)
- If using MLX: install `mlx_lm`, e.g. at `~/venvs/mlx/bin/mlx_lm.server`
- If using the GitHub tools: `gh` CLI (`brew install gh` via Homebrew, with `gh auth login` done)

## Build

```bash
./build.sh             # produce the .app bundle
./build.sh --install   # copy to ~/Applications
```

Artifacts:
- `.build/release/local-model-wrangler` — executable binary
- `.build/release/Local Model Wrangler.app` — app bundle
- `~/Applications/Local Model Wrangler.app` — with `--install`

## Launch and initial setup

1. After `./build.sh --install`, launch "Local Model Wrangler" from Spotlight
2. On first launch, the config directory and `repos.yaml` (with default entries for llama.cpp / claude-code-mlx-proxy) are created under `~/.local-model-wrangler/`
3. From the menu bar icon, open "Settings" → "Server Management"
4. Run "Clone" → "Build" for llama.cpp
5. Register the GGUF / MLX models you want to use in the "Model Settings" tab
6. Pick the target model from the menu bar and hit "Start"
7. Open the "Chat" tab, select target repositories, and ask away

## Config files

Everything lives under `~/.local-model-wrangler/`:

| File | Contents |
|---|---|
| `config/settings.yaml` | Base directory, uv path, mlx_lm.server path, menu bar display mode |
| `config/models.yaml` | Model definitions (GGUF path, hfRepo, samplers, etc.) |
| `config/repos.yaml` | Repository + MCP server definitions |
| `config/exploration_targets.yaml` | Target repositories for chat exploration |
| `repos/<id>/` | Cloned repositories |
| `models/` | Local GGUF model storage (recommended) |

## Layout

```
local-model-wrangler/
├── Package.swift                       # SPM manifest (macOS 15, depends on Yams)
├── build.sh                            # build + .app packaging + optional install
├── lint.sh / gen-xcode.sh
├── Info.plist
└── local-model-wrangler/
    ├── LocalModelWranglerApp.swift         # @main + AppDelegate
    ├── Models/
    │   ├── AppSettings.swift           # ~/.local-model-wrangler settings + display mode
    │   ├── ChatSession.swift           # chat history / messages / tool calls
    │   ├── ExplorationTarget.swift     # exploration target repositories
    │   ├── ModelsConfig.swift          # model definition schema
    │   ├── RepoConfig.swift            # repository + MCP server definitions
    │   └── ServerStatus.swift
    ├── Services/
    │   ├── AppSettingsService.swift    # settings.yaml I/O
    │   ├── ConfigService.swift         # models.yaml I/O
    │   ├── RepoService.swift           # repos.yaml + clone / pull / build
    │   ├── ProcessManager.swift        # LLM server process management
    │   ├── MCPServerManager.swift      # multi MCP server launch management
    │   ├── ServerHealthMonitor.swift   # health checks
    │   ├── ChatService.swift           # chat conversation loop + tool calls
    │   ├── MCPClient.swift             # JSON-RPC over Streamable HTTP
    │   ├── BuiltinToolProvider.swift   # file exploration tools (in-process)
    │   ├── BuiltinShellTools.swift     # gh / git CLI wrappers
    │   ├── BackendStatsService.swift   # live context / t/s stats
    │   └── ExplorationTargetService.swift
    ├── UI/
    │   ├── StatusBarManager.swift      # menu bar item
    │   ├── SettingsWindow.swift        # settings window + tab state
    │   ├── SettingsFormView.swift      # root TabView
    │   ├── ServerManagementView.swift  # server management dashboard
    │   ├── GeneralSettingsView.swift   # general settings sheet
    │   ├── ChatView.swift              # chat UI (HSplitView, ChatTextEditor)
    │   ├── MarkdownText.swift          # homegrown Markdown renderer
    │   ├── LogViewerWindow.swift / LogViewerView.swift
    └── Utilities/
        ├── PathResolver.swift          # ~/.local-model-wrangler path resolution
        ├── ShellHelper.swift           # runs via login shell (zsh -l -c)
        └── CommandLineBuilder.swift    # llama-server / mlx_lm.server argument builder
```

## License

[Apache License 2.0](LICENSE)
