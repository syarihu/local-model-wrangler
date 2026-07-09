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

### Session modes

Each chat session runs in one of four permission modes, chosen before the first message and **fixed for the rest of the session** (changing the exposed tool set mid-session would rewrite the start of the prompt and blow away llama.cpp's prompt cache):

| Mode | Permissions |
|---|---|
| `explore` | Read-only. File / semantic exploration and read-only `git` / `gh` only. |
| `edit` | Adds local writes: `Write` / `Edit` / `git_commit` / `git_create_branch`. |
| `command` | Adds remote & shell: `git_push` / `gh_pr_create` / `run_command` / `web_fetch`. |
| `auto_command` | Same as `command`, but `run_command` runs automatically; dangerous patterns and remote pushes still prompt for approval. |

Destructive / remote / shell operations go through an inline approval panel (`WriteApprovalService`).

### Builtin tools (callable by the LLM from chat)
| Tool | Purpose | Min. mode |
|---|---|---|
| `list_directory` / `read_file` | File exploration (`read_file` supports `offset` / `limit`) | explore |
| `search_files` / `search_files_regex` | File name search by glob / regex | explore |
| `grep` | Content search | explore |
| `semantic_search` | Embedding-based semantic code search over the indexed targets | explore |
| `git` | Read-only subcommands such as `log` / `diff` / `show` / `blame` | explore |
| `gh` | Read-only subcommands such as `pr view/list/diff`, `issue view/list`, `search`, `run view/list` | explore |
| `web_search` | Web search via an external API | explore |
| `current_datetime` | Current date / time (always available) | explore |
| `Write` / `Edit` | Create / edit files | edit |
| `git_commit` / `git_create_branch` | Local commits and branch creation | edit |
| `git_push` / `gh_pr_create` | Push and open a pull request | command |
| `run_command` | Run an arbitrary shell command (approval required) | command |
| `web_fetch` | Fetch an arbitrary URL (approval required) | command |
| `read_command_log` | Read the full log of a previous `run_command` | command |

All implemented natively in the app. No HTTP round trips, output hard-capped at 16KB, recursive traversal automatically skips `node_modules`/`Pods`/`build`/`dist`/`target`/`DerivedData`/`__pycache__`/`vendor`, and `grep` truncates long lines at 500 characters.

External MCP servers can be registered alongside the builtin tools as long as names don't collide (GitHub MCP, Notion MCP, etc. can be added later).

### Menu bar
- Switchable display modes (icon only / icon + status dot / icon + model name) — a workaround for getting pushed out by other apps to the right of the notch
- Status-colored SF Symbol (`brain.head.profile`) showing running / starting / stopped / error
- Open the chat tab directly from the "Chat" menu item

## Command-line client (`lmw`)

The build also produces `lmw`, a thin terminal client for the app (Docker Desktop model: the Mac app owns the LLM server, agent loop, tools, and approval; `lmw` just drives it over a Unix domain socket at `~/.local-model-wrangler/cli.sock`). The app must be running. If the current directory is registered as an exploration target, that repo becomes the session's target.

```bash
lmw                                  # interactive chat in the terminal (Claude Code-style UI)
lmw --mode explore|edit|command|auto_command
lmw -p "..."                         # one-shot: send one prompt, wait for the turn, print, exit (for benches / scripts)
lmw -p "..." --timeout 120           # cancel and fail if the turn exceeds N seconds
lmw run claude [-- claude-args...]   # launch Claude Code against the app-managed local server (ollama run-style)
lmw run codex  [-- codex-args...]    # same for Codex
```

`lmw run` points the external agent's endpoint at the app-managed local server; for Claude Code the Anthropic-compatible proxy auto-starts as needed (no model reload). One-shot mode (`-p`) auto-denies approval requests. In-session commands are listed by `/help`.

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
├── Package.swift                       # SPM manifest (macOS 15, Yams); products: local-model-wrangler (app) + lmw (CLI)
├── build.sh                            # build + .app packaging + optional install
├── lint.sh / gen-xcode.sh
├── Info.plist
├── lmw-protocol/                       # LMWProtocol: shared Codable message types + NDJSON framing (app <-> CLI)
├── lmw-cli/                            # lmw: thin terminal client over the Unix socket (REPL / one-shot / run claude|codex)
└── local-model-wrangler/               # the menu bar app + daemon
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
