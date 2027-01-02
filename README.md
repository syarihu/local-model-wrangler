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
| `git` | Read-only subcommands such as `log` / `diff` / `show` / `blame`. Options outside the read-only set and paths outside the targets are refused | explore |
| `gh` | Read-only subcommands such as `pr view/list/diff`, `issue view/list`, `search`, `run view/list`. `--web` and `env` in jq expressions are refused | explore |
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

### Project instructions and `semantic_search`

`CLAUDE.md` and `AGENTS.md` directly under each target's root are put into the system prompt, so no index is needed for them. `@import` lines are not expanded.

- The files share 8 KiB per session, `CLAUDE.md` first within a target. Whatever is cut comes with a note saying how to read the rest.
- What is read on the first turn stays for the whole session, even if the files change.
- The files of a folder that is not trusted are not read.
- `semantic_search` is offered only when a target of the session has a code index. An index built during a session is used from the next session on.

### Menu bar
- Switchable display modes (icon only / icon + status dot / icon + model name) — a workaround for getting pushed out by other apps to the right of the notch
- Status-colored SF Symbol (`brain.head.profile`) showing running / starting / stopped / error
- Open the chat tab directly from the "Chat" menu item

## Command-line client (`lmw`)

The build also produces `lmw`, a thin terminal client for the app (Docker Desktop model: the Mac app owns the LLM server, agent loop, tools, and approval; `lmw` just drives it over a Unix domain socket at `~/.local-model-wrangler/cli.sock`). `lmw` opens the app if it is not running, and can have it start the LLM server (see [Starting the app and the server](#starting-the-app-and-the-server)). If the current directory is registered as an exploration target, that repo becomes the session's target. Otherwise see [Unregistered folders](#unregistered-folders).

```bash
lmw                                  # interactive chat in the terminal (Claude Code-style UI)
lmw --mode explore|edit|command|auto_command
lmw --trust                          # trust the current folder without being asked
lmw --start-server                   # start the LLM server without being asked
lmw -p "..."                         # one-shot: send one prompt, wait for the turn, print, exit (for benches / scripts)
lmw -p "..." --timeout 120           # cancel and fail if the turn exceeds N seconds
lmw --prompt-file prompt.txt         # read the one-shot prompt from a UTF-8 file
lmw review [base] [--uncommitted]    # review the current branch (or uncommitted changes)
git diff main...HEAD | lmw -m explore --stdin --format plain
git diff main...HEAD | lmw -m explore -p "Review this diff" --stdin --format json --max-continuations 3
lmw run [--start-server] claude [-- claude-args...]   # launch Claude Code against the app-managed local server (ollama run-style)
lmw run [--start-server] codex  [-- codex-args...]    # same for Codex
```

One-shot options (enabled by `-p`/`--prompt`, `--prompt-file`, or `--stdin`):
- `--stdin`: read prompt content from stdin. When combined with `--prompt` or `--prompt-file`, stdin is appended after a blank line.
- `--prompt-file PATH`: read the prompt from a UTF-8 file.
- `--format pretty|plain|json`: output format (default: `pretty`). `plain` prints only the final assistant reply on stdout (no banner, footer, or line wrapping) and sends diagnostics to stderr; `json` prints a single structured JSON object (`text`, `reason`, `pending_continuation`, `elapsed_ms`, `context_used`, `context_max`, `tokens_per_second`, `continuations`, `mode`, `targets`, `error`) on stdout and sends diagnostics to stderr.
- `--max-continuations N`: automatically send `continue_turn` up to `N` times when a turn stops at the tool-round limit (default: `0`, preserving the exit-1 failure for truncated benchmark runs).
- `--wait-timeout SECS`: wait and retry with backoff up to `SECS` seconds when another turn is running in the app instead of failing immediately with `reason=busy` (default: `0`).
- `--timeout SECS`: cancel and exit with failure if the turn exceeds `SECS`. The wait for the app and the server to start does not count.

`lmw run` points the external agent's endpoint at the app-managed local server; for Claude Code the Anthropic-compatible proxy auto-starts as needed (no model reload). One-shot mode auto-denies approval requests. In-session commands are listed by `/help`.

### Reviewing changes

`lmw review [base]` has the local model review the committed changes of the current branch (`base...HEAD`) in `explore` mode. Without `base` it compares with the default branch (`origin/HEAD`, else `origin/main`, `origin/master`, `main` or `master`). `--uncommitted` reviews staged, unstaged and untracked changes instead.

A large diff is sent in several parts, followed by one turn that looks for problems across files. Binary files, lock files, and untracked files that are over 1 MB or not text are skipped and listed. Deleted files are only named, and lines over 500 characters are cut. At a terminal with the `pretty` format the chat stays open afterwards. `--format plain` prints one finding per line and `--format json` a single object (`findings`, `reason`, `skipped`, `incomplete_parts` and more). A run that prints and exits returns 0 when the review completed (with or without findings) or there was nothing to review, 1 when it did not complete, and 2 for a usage error. When the chat stays open, the exit status is the chat's. It also takes `--wait-timeout` (default: 300), `--timeout`, `--trust` and `--start-server`.

### Starting the app and the server

`lmw` opens the app if it is not running. If the LLM server is stopped and stdin and stderr are a terminal, it asks before having the app start it with the selected model, then waits while the model loads. If the model is already loading, it just waits. The server is always launched by the app, never by `lmw`.

One-shot runs and runs with piped input never start the server unless you pass `--start-server`. At a terminal the option skips the question. With `lmw run`, put it before the agent name. It needs an app version that supports it.

The app is looked up in `~/Applications`, then `/Applications`. If the server fails to start, `lmw` prints the reason and exits with status 1; with `--format json` the `reason` is `app_start_failed`, `server_start_failed` or `server_start_unsupported`. It waits up to 30 seconds for the app to accept connections and 300 seconds for the model. Ctrl+C or a timeout stops only the waiting: the app keeps loading. Stop the server from the menu bar.

### Unregistered folders

In a directory that is not inside a registered exploration target, `lmw` can work in that folder for the session without adding it to the registered list. The folder is the git root, or the current directory outside a git repository. A git worktree counts as its own folder, and a new worktree of a registered repository is picked up as a registered target.

The first run asks whether to trust the folder and remembers the answer in `config/trusted_folders.yaml`. Trusting a folder also covers its subfolders. If you decline, the session is a plain chat; run `lmw --trust` there to change the answer. The home directory, its parents and `/` are never used as a folder.

One-shot and piped runs cannot ask. In a folder that is not trusted yet they are limited to `explore` mode, `git` is not available, `gh` only runs without `cwd`, and `--mode edit` or above fails. `--trust` lifts this for that run without saving anything.

The folder is decided when the session starts and does not change afterwards. The app window uses it for that session only while the folder is trusted. `semantic_search` and project slash commands are not available for a folder that is not registered.

The file tools (`read_file`, `list_directory`, `search_files`, `search_files_regex`, `grep`), the `cwd` of `git` and `gh`, and the write and command tools are limited to the session's targets, including paths that go through symlinks.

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
| `config/trusted_folders.yaml` | Your trust answers for unregistered folders (editable by hand) |
| `repos/<id>/` | Cloned repositories |
| `models/` | Local GGUF model storage (recommended) |

## Architecture & Layout

The project is organized into a modular, multi-target Swift Package Manager (SPM) architecture conforming to Swift 6 strict concurrency:

```mermaid
flowchart TD
    subgraph Executable["Executables"]
        App["local-model-wrangler (macOS App)"]
        CLI["lmw (Terminal CLI)"]
    end

    subgraph Presentation["Presentation Layer"]
        DesignSystem["DesignSystem"]
        AppState["AppState"]
    end

    subgraph Domain["Domain Layer"]
        ChatCore["ChatCore"]
        ToolDomain["ToolDomain"]
        IndexDomain["IndexDomain"]
    end

    subgraph Infrastructure["Infrastructure Layer"]
        Storage["Storage"]
        ServerManagement["ServerManagement"]
        MCPClient["MCPClient"]
    end

    subgraph Core["Core Layer"]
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

### Module Responsibilities

| Layer | Target | Responsibilities & Primary Components |
|---|---|---|
| **Core** | `Utility` | Cross-cutting primitives: `Locked<T>`, `PathResolver`, `ShellHelper`, `OutputCaps`, `ProcessRunner`, `ConfigFile<T>`, `LogBuffer`. |
| | `CommandSecurity` | Security policies: `CommandSecurityPolicy` (subcommand & argument allowlists, shell escape validation), `SSRFGuard` (private network & loopback address blocking). |
| | `Model` | Pure immutable domain value types: `AppSettings`, `ModelsConfig`, `RepoConfig`, `ServerStatus`, `ChatMessage`, `ChatSession`, `ToolInvocation`, `ToolOutcome`, `SessionMode`, `SlashCommand`. |
| | `LMWProtocol` | Wire DTOs and newline-delimited JSON (NDJSON) framing shared between the app daemon and the `lmw` CLI. |
| **Infrastructure** | `Storage` | Persistent configuration and disk I/O: `ConfigService` (`models.yaml`), `RepoService` (`repos.yaml`), `KeychainService`, `EmbeddingCacheService`. |
| | `ServerManagement` | Backend process lifecycles & monitoring: `CommandLineBuilder` (llama.cpp/MLX args), `ProcessManager`, `ServerHealthMonitor`, `BackendStatsService`, `MCPServerManager`, `EmbeddingServerService`, `ServerPort`. |
| | `MCPClient` | Model Context Protocol client: `MCPClient` (JSON-RPC over Streamable HTTP / stdio), `MCPStdioTransport`, `MCPOAuthService`, `LoopbackCallbackServer`, `ExternalMCPService`, `MCPRegistry`. |
| **Domain** | `ToolDomain` | Tool execution runtime: `BuiltinTool` protocol, `ToolEnvironment`, partitioned tools (`BuiltinFileTools`, `BuiltinGitTools`, `BuiltinGitHubTools`, `BuiltinCommandTools`, `BuiltinShellTools`, `BuiltinDatetimeTool`), `MCPTool`. |
| | `IndexDomain` | Code indexing & workspace discovery: `SemanticIndexService` (chunking & embeddings), `GlobalContextIndexService` (architecture rules & context files), `FSEventsWatcher`, `IndexJanitorService`. |
| | `ChatCore` | Conversation turn logic: `ToolCallPlanner` (allowlist gating, deduplication, lane partitioning), `ToolRoundTracker` (closing unfinished tool calls on cancel), `ToolCallAccumulator` (joining streamed tool call fragments), `ToolCallIDs` (session-unique tool call IDs), `RoundReadBudget` (max-min fair byte allocation for parallel reads), `ToolCallParser`, `SystemPromptBuilder`, `SessionTitleGenerator`, `SlashCommandParser`. |
| **Presentation** | `DesignSystem` | Reusable SwiftUI/AppKit UI components: `MarkdownText`, `MonospacedTextView`, `ChatZoom`. |
| | `AppState` | Observable `@MainActor` state stores: `ChatSessionStore`, `ChatSession`, `SettingsWindowState`, `ChatFontScaleService`, `ExplorationTargetService`, `AppSettingsService`. |
| **Executable** | `local-model-wrangler` | macOS menu bar application (`LocalModelWranglerApp.swift`), chat UI (`ChatView`), inline approval (`WriteApprovalService`), and streaming coordinator (`ChatService.swift`). |
| | `lmw` | Standalone terminal client connecting to the app via Unix domain socket (`~/.local-model-wrangler/cli.sock`). |

### Repository Structure

```
local-model-wrangler/
├── Package.swift                       # SPM manifest (macOS 15, Yams, 11 library modules + 2 executables)
├── build.sh                            # Build automation script (lint + release build + .app bundle packaging)
├── scripts/
│   └── build-app.sh                    # Release build and .app bundle assembly with localized resources
├── Sources/
│   ├── AppState/                       # UI state management & observable stores
│   ├── ChatCore/                       # Conversation planning, budgeting, prompt construction, parsing
│   ├── CommandSecurity/                # Shell command security policies & SSRF guards
│   ├── DesignSystem/                   # Reusable UI controls (Markdown, monospaced text, zoom)
│   ├── IndexDomain/                    # Semantic indexing, global context, and file system watchers
│   ├── MCPClient/                      # External MCP server transport & OAuth integration
│   ├── Model/                          # Pure immutable value types & domain contracts
│   ├── ServerManagement/               # llama.cpp / MLX server process lifecycle & health monitoring
│   ├── Storage/                        # YAML config persistence, keychain, and embedding cache
│   ├── ToolDomain/                     # Builtin tools (file, git, gh, command, datetime) & MCP tools
│   └── Utility/                        # Thread-safe primitives, path resolvers, shell helpers, process runner
├── Tests/                              # Unit test suites for each modular SPM target
├── lmw-protocol/                       # Shared Wire protocol & framing for CLI <-> App IPC
├── lmw-cli/                            # Terminal CLI client (REPL, one-shot, run claude/codex)
└── local-model-wrangler/               # macOS menu bar app target
    ├── LocalModelWranglerApp.swift     # @main entry point & AppDelegate
    ├── Services/                       # ChatService, WriteApprovalService, CLI bridge, Bench services
    ├── UI/                             # App-specific views (ChatView, SettingsWindow, StatusBarManager)
    └── Utilities/                      # App-specific helpers (Imports.swift, L10n.swift, endpoint helpers)
```

## License

[Apache License 2.0](LICENSE)
