import Foundation

/// Native, in-process implementations of the file exploration tools that were
/// previously provided by Local Code Explorer MCP. Tool names, arguments, and
/// output formats match the MCP version so the LLM-side prompt and recorded
/// transcripts stay compatible.
///
/// All methods are non-isolated so callers can run them on a background queue
/// (e.g. inside `withTaskGroup`) without hopping to the MainActor.
enum BuiltinToolProvider {
    private static let maxFileSize = 1024 * 1024
    private static let maxFilesResult = 100
    /// Result cap per tool call. Lowered 32KB → 16KB.
    /// Observation (16+ rounds in turn 1): individual tool results are 1–11KB but
    /// accumulate to nearly 80KB, pushing later rounds' TTFT to 50–70s. Cutting per
    /// call doesn't fully eliminate the accumulation problem, but halving the cap on
    /// large calls (including `read_file`) steers toward narrowed reads via
    /// `offset`/`limit`.
    private static let maxResultChars = 16 * 1024
    private static let maxLineChars = 500

    /// Heavy build/dependency directories that we skip by default during
    /// recursive walks to avoid blowing up tool results with vendored noise.
    /// Hidden dirs (.git, .build, .venv, etc.) are already excluded via
    /// `.skipsHiddenFiles` on the enumerator.
    private static let ignoredDirectoryNames: Set<String> = [
        "node_modules",
        "Pods",
        "build",
        "dist",
        "target",
        "DerivedData",
        "__pycache__",
        "vendor"
    ]

    /// Static tool list. `semanticSearchTool` is toggled in/out conditionally via
    /// `dynamicTools(...)`.
    static var tools: [MCPTool] {
        fileTools + BuiltinShellTools.tools + BuiltinWriteTools.tools + [BuiltinWebFetchTool.tool]
    }

    /// Whether to include `semantic_search` is toggled based on the enabled state
    /// seen from ChatService. `web_fetch` is only usable in `.command` /
    /// `.autoCommand`, but toggling it in/out of tools[] is left to ChatService's
    /// mode filter (`allowedBuiltinNames`).
    static func dynamicTools(includingSemanticSearch: Bool) -> [MCPTool] {
        var result = fileTools + BuiltinShellTools.tools + BuiltinWriteTools.tools
        result.append(BuiltinWebFetchTool.tool)
        if includingSemanticSearch {
            result.append(semanticSearchTool)
        }
        return result
    }

    /// Tools always provided even without an exploration target. Place here tools
    /// that must be callable even in a chat with no target selected, to compensate
    /// for the local LLM's knowledge cutoff — i.e. "external information sources not
    /// dependent on a local path".
    /// - `current_datetime`: current date/time (training-data-lag correction)
    /// - `web_search`: live web search (via Gemini grounding / no target needed)
    static var alwaysOnTools: [MCPTool] {
        [currentDatetimeTool, BuiltinWebSearchTool.tool]
    }

    static func alwaysOnToolDefinitions() -> [[String: Any]] {
        alwaysOnTools.map { tool in
            var function: [String: Any] = ["name": tool.name]
            if let description = tool.description {
                function["description"] = description
            }
            function["parameters"] = tool.inputSchema
            return ["type": "function", "function": function]
        }
    }

    static let currentDatetimeTool = MCPTool(
        name: "current_datetime",
        description: """
        Return the current local date, time, day-of-week, and timezone. \
        Local LLM training data lags by months or years, so DO NOT guess \
        the date — always call this tool when the user asks about today, \
        the current week, "this year", or anything time-relative. No \
        arguments required.
        """,
        inputSchema: [
            "type": "object",
            "properties": [:]
        ]
    )

    static let semanticSearchTool = MCPTool(
        name: "semantic_search",
        description: """
        PREFERRED FIRST STEP for code exploration. Search indexed code by \
        meaning rather than exact text. Use this BEFORE grep / read_file for \
        any conceptual / "where is X" / "how does Y work" / "find the place \
        that does Z" question — including queries in Japanese. Returns ranked \
        code chunks with file paths, line ranges, and content, so you usually \
        learn the relevant location AND its content in one call (no follow-up \
        read_file needed for short snippets). Only fall back to grep when you \
        already know the exact identifier or string to find. When you know the \
        working directory you're operating in (e.g. a specific worktree), pass \
        it as `target_hint` to limit the search to that target only — useful \
        when multiple worktrees of the same repo are indexed and you only care \
        about your own.
        """,
        inputSchema: [
            "type": "object",
            "properties": [
                "query": [
                    "type": "string",
                    "description": "Natural language query (English or Japanese)"
                ],
                "k": [
                    "type": "integer",
                    "default": 5,
                    "description": "Number of results (1-20). Default 5 keeps the per-call output around 5-6KB; raise it only when you need broader coverage and accept the larger prompt cost."
                ],
                "target_hint": [
                    "type": "string",
                    "description": "Optional: absolute path of the target / worktree to limit search to. The matching target (whose path is the longest prefix of this hint) is used."
                ]
            ],
            "required": ["query"]
        ]
    )

    private static let fileTools: [MCPTool] = [
        MCPTool(
            name: "list_directory",
            description: """
            List contents of a directory. `path` MUST be an absolute path \
            inside one of the listed exploration targets. Relative paths \
            (including \".\") are rejected — the app's working directory is \
            not the project root and resolving relative paths there can hit \
            user-private folders (Desktop / Documents) that trigger macOS \
            permission dialogs.
            """,
            inputSchema: [
                "type": "object",
                "properties": [
                    "path": ["type": "string", "description": "Absolute path of the directory to list."]
                ],
                "required": ["path"]
            ]
        ),
        MCPTool(
            name: "read_file",
            description: """
            Read the contents of a file. `path` MUST be an absolute path \
            inside one of the listed exploration targets. \
            COST WARNING: results are capped at 16KB and burn context fast. \
            Before reading a large file, narrow your target with \
            `semantic_search` (for conceptual lookups) or `grep` (for exact \
            identifiers) so you read only what you actually need. \
            For files you only need part of, pass `offset` (1-indexed line \
            to start at) and `limit` (number of lines) — re-reading the same \
            file in full from different rounds is the single biggest source \
            of prompt bloat in long sessions.
            """,
            inputSchema: [
                "type": "object",
                "properties": [
                    "path": ["type": "string", "description": "Absolute path of the file to read."],
                    "offset": [
                        "type": "integer",
                        "description": "Optional 1-indexed line to start reading from (inclusive). Defaults to 1 (start of file)."
                    ],
                    "limit": [
                        "type": "integer",
                        "description": "Optional max number of lines to return from `offset`. Defaults to reading to end of file."
                    ]
                ],
                "required": ["path"]
            ]
        ),
        MCPTool(
            name: "search_files",
            description: """
            Search for files matching a glob pattern. `root_path` MUST be an \
            absolute path inside one of the listed exploration targets. \
            DO NOT REPEAT a failing pattern: if a previous call returned \
            "No matches found.", the same `pattern` + `root_path` combination \
            will not match this turn either. Either broaden the pattern \
            (`**/*.<ext>` or `*<keyword>*`), pick a different `root_path`, or \
            switch to `semantic_search` for conceptual lookups.
            """,
            inputSchema: [
                "type": "object",
                "properties": [
                    "pattern": ["type": "string"],
                    "root_path": ["type": "string", "description": "Absolute path of the directory to search under."],
                    "recursive": ["type": "boolean", "default": true]
                ],
                "required": ["pattern", "root_path"]
            ]
        ),
        MCPTool(
            name: "search_files_regex",
            description: """
            Search for files whose names match a regex pattern. `root_path` \
            MUST be an absolute path inside one of the listed exploration \
            targets. \
            DO NOT REPEAT a failing regex: if a previous call returned \
            "No matches found.", the same regex will not match this turn \
            either. Loosen the regex or switch to `semantic_search` for \
            conceptual lookups.
            """,
            inputSchema: [
                "type": "object",
                "properties": [
                    "pattern": ["type": "string"],
                    "root_path": ["type": "string", "description": "Absolute path of the directory to search under."],
                    "file_pattern": ["type": "string", "default": "**/*"]
                ],
                "required": ["pattern", "root_path"]
            ]
        ),
        MCPTool(
            name: "grep",
            description: """
            Search for a regex pattern inside file contents (like grep -rn). \
            `root_path` MUST be an absolute path inside one of the listed \
            exploration targets. \
            USE FOR EXACT MATCHES ONLY: known identifiers, error strings, \
            specific tokens. For conceptual / meaning-based queries ("auth \
            flow", "where caching happens", "ログ出してる場所") use \
            `semantic_search` instead — it returns ranked snippets in one \
            call, while grep often gives many spurious hits that need \
            follow-up read_file calls.
            """,
            inputSchema: [
                "type": "object",
                "properties": [
                    "pattern": ["type": "string"],
                    "root_path": ["type": "string", "description": "Absolute path of the directory to search under."],
                    "file_pattern": ["type": "string", "default": "**/*"],
                    "max_matches": [
                        "type": "integer",
                        "default": 25,
                        "description": "Max number of matches to return (default 25, max 200). Lower values keep prompt cost down; raise it when you genuinely need broader coverage."
                    ]
                ],
                "required": ["pattern", "root_path"]
            ]
        )
    ]

    private static let fileToolNames: Set<String> = Set(fileTools.map(\.name))

    /// Single source of each builtin tool's "minimum required SessionMode" (limited
    /// to advertising and permission control). Both `allowedBuiltinNames(in:)`
    /// (publish side) and `BuiltinWriteTools.enforceSessionMode(...)` (runtime
    /// enforcement) reference this map, preventing drift accidents when adding a new
    /// tool — "advertised but rejected by enforcement" or, conversely, "not rejected".
    /// A `nil` return means a tool not recognized as builtin (= rejected at runtime).
    ///
    /// Note: when adding a new mutating tool (e.g. `run_command`), you must not only
    /// add it here but also keep `ChatService.mutatingToolNames` (per-turn dedup
    /// invalidation decision) and, if needed, `ChatService.approvalToolNames`
    /// (`_session_id` injection path) in sync. Those belong to "execution semantics"
    /// rather than "advertising/permission", so they're kept managed separately.
    static func minimumSessionMode(for toolName: String) -> SessionMode? {
        // always-on / exploration tools are read-only and usable from `.explore`.
        if toolName == currentDatetimeTool.name { return .explore }
        if toolName == semanticSearchTool.name { return .explore }
        if fileToolNames.contains(toolName) { return .explore }
        // gh / git have a subcommand allowlist on the `BuiltinShellTools` side that rejects destructive ops.
        if toolName == "gh" || toolName == "git" { return .explore }
        // web_search calls an external API but has no local side effects, so allow
        // it from explore. Cost runaway prevention is split into the path that caps
        // per-session calls via `web_search_max_calls_per_session`.
        if toolName == BuiltinWebSearchTool.toolName { return .explore }
        // Local writes: allowed at `.edit` or higher.
        if ["Write", "Edit", "git_commit", "git_create_branch"].contains(toolName) {
            return .edit
        }
        // Operations involving external publishing / arbitrary shell execution /
        // arbitrary URL fetching: `.command` only. `web_fetch` has no side effects
        // but needs external network egress + an approval UI, so it sits one step
        // stronger than the explore tier.
        if ["git_push", "gh_pr_create", "run_command", BuiltinWebFetchTool.toolName].contains(toolName) {
            return .command
        }
        // `read_command_log` is a read-only tool that reads run_command's full log.
        // Keep it `.command`-only like run_command; no approval / mutating
        // registration needed (no side effects).
        if toolName == "read_command_log" {
            return .command
        }
        return nil
    }

    /// Set of builtin tool names allowed per `SessionMode`. `always-on` tools
    /// (`current_datetime`) are usable regardless of mode, so they're not included
    /// here (unioned at a higher level). MCP-origin tools are outside the builtin
    /// set, so ChatService separately decides to "pass only `.command`" (exposing an
    /// MCP of unknown origin at `.explore` / `.edit` can't guarantee the
    /// read-only / write-only boundary).
    static func allowedBuiltinNames(in mode: SessionMode, semanticSearchEnabled: Bool) -> Set<String> {
        // Enumerate all builtin tools that dynamicTools(...) might expose and pass
        // only those satisfying `minimumSessionMode(for:) <= mode`. `current_datetime`
        // is always-on via a separate path, but here too it's always allowed at
        // `.explore` or higher (= matches the consumer-side union), so including it
        // is harmless.
        var candidates: [String] = dynamicTools(includingSemanticSearch: semanticSearchEnabled)
            .map(\.name)
        candidates.append(currentDatetimeTool.name)
        var allowed: Set<String> = []
        for name in candidates {
            guard let minimum = minimumSessionMode(for: name) else { continue }
            if minimum <= mode {
                allowed.insert(name)
            }
        }
        return allowed
    }

    static func handles(_ name: String) -> Bool {
        fileToolNames.contains(name)
            || BuiltinShellTools.handles(name)
            || BuiltinWriteTools.handles(name)
            || BuiltinWebSearchTool.handles(name)
            || BuiltinWebFetchTool.handles(name)
            || name == semanticSearchTool.name
            || name == currentDatetimeTool.name
    }

    static func openAIToolDefinitions(includingSemanticSearch: Bool = false) -> [[String: Any]] {
        dynamicTools(includingSemanticSearch: includingSemanticSearch).map { tool in
            var function: [String: Any] = ["name": tool.name]
            if let description = tool.description {
                function["description"] = description
            }
            function["parameters"] = tool.inputSchema
            return [
                "type": "function",
                "function": function
            ]
        }
    }

    static func callTool(name: String, arguments: [String: Any]) async -> String {
        let start = Date()
        let turnID = (arguments["_turn_id"] as? String).flatMap(UUID.init(uuidString:))
        let inputBytes = sanitizedInputBytes(arguments)

        let raw: String
        if name == currentDatetimeTool.name {
            raw = currentDatetimeOutput()
        } else if BuiltinShellTools.handles(name) {
            raw = await BuiltinShellTools.callTool(name: name, arguments: arguments)
        } else if BuiltinWriteTools.handles(name) {
            raw = await BuiltinWriteTools.callTool(name: name, arguments: arguments)
        } else if BuiltinWebSearchTool.handles(name) {
            raw = await BuiltinWebSearchTool.callTool(arguments: arguments)
        } else if BuiltinWebFetchTool.handles(name) {
            raw = await BuiltinWebFetchTool.callTool(arguments: arguments)
        } else if name == semanticSearchTool.name {
            let query = (arguments["query"] as? String) ?? ""
            // Default 8 → 5: observation (`tool_call` JSONL aggregation) showed
            // semantic_search was 29% of cumulative tool output, reaching 9-11KB per
            // call. k=5 shrinks it to ~5-6KB per call, curbing prompt accumulation.
            // The LLM can usually decide well enough from the ranked top-k.
            let k = (arguments["k"] as? Int) ?? 5
            let targetIDStrings = (arguments["_target_ids"] as? [String]) ?? []
            let targetHint = arguments["target_hint"] as? String
            raw = await callSemanticSearch(
                query: query,
                k: k,
                targetIDStrings: targetIDStrings,
                targetHint: targetHint
            )
        } else {
            raw = dispatchTool(name: name, arguments: arguments)
        }

        let truncated = raw.count > maxResultChars
        let result = truncated ? truncateResult(raw) : raw
        let durationMs = Int(Date().timeIntervalSince(start) * 1000)
        let isError = result.hasPrefix("Error:")

        if let turnID {
            await AgentMetricsLogger.shared.logToolCall(
                turnID: turnID,
                toolName: name,
                inputBytes: inputBytes,
                outputBytes: result.count,
                durationMs: durationMs,
                truncated: truncated,
                isError: isError
            )
        }

        return result
    }

    /// Compute the size the LLM "spent" on this tool call's arguments, excluding
    /// runtime metadata that ChatService injects (`_turn_id`, `_target_ids`,
    /// `_session_id`, `_session_mode`). Without stripping, those keys inflate
    /// every measurement and make before/after comparisons noisy.
    private static func sanitizedInputBytes(_ arguments: [String: Any]) -> Int {
        var clean = arguments
        clean.removeValue(forKey: "_turn_id")
        clean.removeValue(forKey: "_target_ids")
        clean.removeValue(forKey: "_session_id")
        clean.removeValue(forKey: "_session_mode")
        // CLAUDE.md rule: fix dict key order with `.sortedKeys`. To keep the measured
        // value (inputBytes) reproducible across turns, follow the same rule on the
        // measurement path too.
        if let data = try? JSONSerialization.data(withJSONObject: clean, options: [.sortedKeys]) {
            return data.count
        }
        return 0
    }

    @MainActor
    private static func callSemanticSearch(
        query: String,
        k: Int,
        targetIDStrings: [String],
        targetHint: String?
    ) async -> String {
        if query.isEmpty {
            return "Error: missing required argument 'query'"
        }
        let clampedK = max(1, min(20, k))
        let service = SemanticIndexService.shared
        if EmbeddingServerService.shared.status != .running {
            return "Error: 意味検索サーバーが起動していません。サーバー管理タブから有効化してください"
        }
        if service.isIndexing {
            return "Error: インデックス作成中のため意味検索は一時的に利用できません。完了するまで grep 等で代用してください"
        }
        if service.totalChunks == 0 {
            return "Error: インデックスが空です。サーバー管理タブから対象リポジトリをインデックスしてください"
        }
        // Use the session-selected target IDs as the base scope, but if `target_hint`
        // (absolute path) is passed, narrow to the single matching target. Matching
        // uses the longest prefix among those where "the absolutized target.path is a
        // prefix of the hint" — when there are multiple candidates within a repo
        // (including worktrees), pick the most specific (= the worktree you're in).
        var scopedTargetIDs: Set<UUID>? = targetIDStrings.isEmpty
            ? nil
            : Set(targetIDStrings.compactMap(UUID.init(uuidString:)))
        if let hint = targetHint?.trimmingCharacters(in: .whitespacesAndNewlines), !hint.isEmpty {
            let hintPath = URL(fileURLWithPath: PathResolver.expandTilde(hint)).standardizedFileURL.path
            let candidates = ExplorationTargetService.shared.targets.compactMap { target -> (UUID, Int)? in
                let p = URL(fileURLWithPath: PathResolver.expandTilde(target.path)).standardizedFileURL.path
                let prefix = p.hasSuffix("/") ? p : p + "/"
                if hintPath == p || hintPath.hasPrefix(prefix) {
                    return (target.id, p.count)
                }
                return nil
            }
            if let best = candidates.max(by: { $0.1 < $1.1 }) {
                scopedTargetIDs = [best.0]
            } else {
                return "Error: target_hint '\(hint)' に一致する target が見つかりません。サーバー管理タブから探索対象を確認してください"
            }
        }
        do {
            let results = try await service.search(query: query, k: clampedK, targetIDs: scopedTargetIDs)
            if results.isEmpty {
                return "No matches found."
            }
            return results.enumerated().map { idx, r in
                let scoreStr = String(format: "%.2f", r.score)
                return "[\(idx + 1)] score=\(scoreStr)  \(r.relativePath):\(r.startLine)-\(r.endLine)\n\(r.content)"
            }.joined(separator: "\n\n---\n\n")
        } catch {
            return "Error: 検索に失敗: \(error.localizedDescription)"
        }
    }

    private static func dispatchTool(name: String, arguments: [String: Any]) -> String {
        switch name {
        case "list_directory":
            guard let path = arguments["path"] as? String, !path.isEmpty else {
                return "Error: missing required argument 'path' — pass an absolute path under one of the listed exploration targets"
            }
            if let scopeError = ensureAbsolute(path) { return scopeError }
            return listDirectory(path: path)
        case "read_file":
            guard let path = arguments["path"] as? String, !path.isEmpty else {
                return "Error: missing required argument 'path' — pass an absolute path under one of the listed exploration targets"
            }
            if let scopeError = ensureAbsolute(path) { return scopeError }
            let offset = (arguments["offset"] as? Int).flatMap { $0 > 0 ? $0 : nil }
            let limit = (arguments["limit"] as? Int).flatMap { $0 > 0 ? $0 : nil }
            return readFile(path: path, offset: offset, limit: limit)
        case "search_files":
            guard let pattern = arguments["pattern"] as? String else {
                return "Error: missing required argument 'pattern'"
            }
            guard let root = arguments["root_path"] as? String, !root.isEmpty else {
                return "Error: missing required argument 'root_path' — pass an absolute path under one of the listed exploration targets"
            }
            if let scopeError = ensureAbsolute(root) { return scopeError }
            let recursive = (arguments["recursive"] as? Bool) ?? true
            return searchFiles(pattern: pattern, rootPath: root, recursive: recursive)
        case "search_files_regex":
            guard let pattern = arguments["pattern"] as? String else {
                return "Error: missing required argument 'pattern'"
            }
            guard let root = arguments["root_path"] as? String, !root.isEmpty else {
                return "Error: missing required argument 'root_path' — pass an absolute path under one of the listed exploration targets"
            }
            if let scopeError = ensureAbsolute(root) { return scopeError }
            let filePattern = (arguments["file_pattern"] as? String) ?? "**/*"
            return searchFilesRegex(pattern: pattern, rootPath: root, filePattern: filePattern)
        case "grep":
            guard let pattern = arguments["pattern"] as? String else {
                return "Error: missing required argument 'pattern'"
            }
            guard let root = arguments["root_path"] as? String, !root.isEmpty else {
                return "Error: missing required argument 'root_path' — pass an absolute path under one of the listed exploration targets"
            }
            if let scopeError = ensureAbsolute(root) { return scopeError }
            let filePattern = (arguments["file_pattern"] as? String) ?? "**/*"
            // Default 50 → 25: grep is small at 1-2KB per call by observation, but
            // spikes on large hit counts, so halve it preventively. The LLM can
            // explicitly raise it if it decides that's "not enough".
            let maxMatches = (arguments["max_matches"] as? Int) ?? 25
            return grep(pattern: pattern, rootPath: root, filePattern: filePattern, maxMatches: maxMatches)
        default:
            return "Error: unknown tool '\(name)'"
        }
    }

    /// Accept only absolute paths starting with `~/...` or `/...`. Relative paths
    /// like `.` or `foo/bar` resolve against the app's CWD (`/` or `~` when launched
    /// via Finder) and can unintentionally reach Desktop/Documents etc., triggering
    /// macOS TCC dialogs, so require an explicit absolute path.
    private static func ensureAbsolute(_ path: String) -> String? {
        if path.hasPrefix("/") || path.hasPrefix("~") {
            return nil
        }
        return "Error: relative path '\(path)' is not allowed — pass an absolute path (e.g. /Users/.../repo) under one of the listed exploration targets"
    }

    /// Output for `current_datetime`. Returns ISO 8601 + day-of-week + local
    /// timezone name packed on one line. Balances a form easy for the LLM to parse
    /// and one easy for a human to read.
    private static func currentDatetimeOutput() -> String {
        let now = Date()
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        iso.timeZone = TimeZone.current
        let isoString = iso.string(from: now)

        let dayFormatter = DateFormatter()
        dayFormatter.locale = Locale(identifier: "en_US_POSIX")
        dayFormatter.dateFormat = "EEEE"
        let dayOfWeek = dayFormatter.string(from: now)

        let tz = TimeZone.current
        let tzLabel = tz.localizedName(for: .shortStandard, locale: Locale(identifier: "en_US_POSIX")) ?? tz.identifier
        return "\(isoString)  \(dayOfWeek)  \(tz.identifier) (\(tzLabel))"
    }

    /// Cap any tool's serialized output so a single call can never blow the
    /// model's context window. Truncation count is character-based; for ASCII-
    /// heavy code that maps almost 1:1 to bytes/tokens.
    private static func truncateResult(_ text: String) -> String {
        guard text.count > maxResultChars else { return text }
        let head = String(text.prefix(maxResultChars))
        return head + "\n... (output truncated at \(maxResultChars) chars; "
            + "for read_file, retry with `offset` and `limit` to slice; "
            + "for grep/search_files, narrow `pattern` or lower `max_matches`; "
            + "for semantic_search, lower `k` or use a more specific `query`)"
    }

    // MARK: - Tool implementations

    private static func listDirectory(path: String) -> String {
        let resolved = resolveURL(path)
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: resolved.path, isDirectory: &isDir), isDir.boolValue else {
            return "Error: Path \(path) does not exist."
        }
        do {
            let contents = try fm.contentsOfDirectory(
                at: resolved,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: []
            )
            let items = contents.map { url -> String in
                let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                return "\(isDir ? "DIR " : "FILE") \(url.lastPathComponent)"
            }.sorted()
            return items.joined(separator: "\n")
        } catch {
            return "Error: \(error.localizedDescription)"
        }
    }

    private static func readFile(path: String, offset: Int?, limit: Int?) -> String {
        let resolved = resolveURL(path)
        let fm = FileManager.default
        guard fm.fileExists(atPath: resolved.path) else {
            return "Error: File \(path) does not exist."
        }
        do {
            let attrs = try fm.attributesOfItem(atPath: resolved.path)
            if let size = attrs[.size] as? Int, size > maxFileSize {
                return "Error: File too large (>1MB)"
            }
            let data = try Data(contentsOf: resolved)
            let content = String(decoding: data, as: UTF8.self)
            // If neither offset nor limit is given: small files return whole (legacy).
            // For a LARGE file, instead of letting callTool blind-truncate at the cap
            // (which gives the model no line numbers and no way forward), return the
            // first chunk sliced to fit the cap WITH a header + a concrete next-offset
            // example. Measurement showed weak local models say "I'll use offset" but
            // then re-issue the identical arg-less call, hitting the dedup wall and
            // looping (6–17x); handing them a copy-pasteable `offset` value breaks it.
            guard offset != nil || limit != nil else {
                if content.count <= maxResultChars {
                    return content
                }
                var lines = content.components(separatedBy: "\n")
                if lines.last == "" {
                    lines.removeLast()
                }
                let totalLines = lines.count
                let budget = maxResultChars - 320 // leave room for header + hint
                var used = 0
                var endIndex = 0
                while endIndex < totalLines {
                    let lineLen = lines[endIndex].count + 1 // +1 for the newline
                    if endIndex > 0 && used + lineLen > budget { break }
                    used += lineLen
                    endIndex += 1
                }
                let slice = lines[0 ..< endIndex].joined(separator: "\n")
                let nextOffset = endIndex + 1
                let header = "[read_file slice: lines 1–\(endIndex) of \(totalLines) "
                    + "(file is large — returned the first chunk)]\n"
                let hint = "\n\n... (truncated. To read the NEXT chunk, call read_file again "
                    + "with offset/limit, e.g. {\"path\":\"\(path)\",\"offset\":\(nextOffset),\"limit\":200}. "
                    + "Repeating the same call WITHOUT offset returns this same chunk.)"
                return header + slice + hint
            }
            // Only slice by line when given, and make the header line state "which
            // lines of the file were returned" (so the LLM can decide what range to
            // read next).
            // Trailing-newline rule when slicing by line: if the file ends with a
            // single `\n` (= POSIX convention), don't count that empty element as a
            // line. For a file ending in consecutive newlines like `...\n\n`, only
            // the last empty line collapses and the line number shifts by 1, but the
            // overall meaning of the file is preserved, so we accept it.
            var lines = content.components(separatedBy: "\n")
            if lines.last == "" {
                lines.removeLast()
            }
            let totalLines = lines.count
            let startIndex = max(0, (offset ?? 1) - 1)
            guard startIndex < totalLines else {
                // Make going past EOF an Error:. Put it on the retry path so the LLM
                // can course-correct by rewinding offset or reading another file.
                // Also avoids a "meaningless success" in metrics.
                return "Error: read_file offset \(offset ?? 1) is past EOF "
                    + "(file has \(totalLines) lines). Use a smaller offset or omit it to read from the start."
            }
            let endIndex: Int = {
                guard let limit else { return totalLines }
                return min(totalLines, startIndex + limit)
            }()
            let slice = lines[startIndex ..< endIndex].joined(separator: "\n")
            // Use bracket form for the header rather than `// ...` (comment marker)
            // so it doesn't blend into the body of non-code files (md/html/yaml etc.).
            let header = "[read_file slice: lines \(startIndex + 1)–\(endIndex) of \(totalLines)]\n"
            return header + slice
        } catch {
            return "Error: \(error.localizedDescription)"
        }
    }

    private static func searchFiles(pattern: String, rootPath: String, recursive: Bool) -> String {
        let root = resolveURL(rootPath)
        // Match Python's glob semantics: when recursive is false, ** acts like *.
        let regexBody = globToRegex(pattern, recursiveDoubleStar: recursive)
        guard let regex = try? NSRegularExpression(pattern: "^" + regexBody + "$") else {
            return "Error: Invalid pattern"
        }
        let cwd = FileManager.default.currentDirectoryPath
        var results: [String] = []
        walkFiles(root: root, recursive: recursive) { url, relative in
            if matches(regex: regex, string: relative) {
                results.append(relativePath(from: cwd, to: url.path))
                if results.count >= maxFilesResult { return false }
            }
            return true
        }
        return results.isEmpty ? "No matches found." : results.joined(separator: "\n")
    }

    private static func searchFilesRegex(pattern: String, rootPath: String, filePattern: String) -> String {
        let root = resolveURL(rootPath)
        guard let nameRegex = try? NSRegularExpression(pattern: pattern) else {
            return "Error: Invalid regex"
        }
        let fileGlobBody = globToRegex(filePattern, recursiveDoubleStar: true)
        guard let fileRegex = try? NSRegularExpression(pattern: "^" + fileGlobBody + "$") else {
            return "Error: Invalid file_pattern"
        }
        let cwd = FileManager.default.currentDirectoryPath
        var results: [String] = []
        walkFiles(root: root, recursive: true) { url, relative in
            guard matches(regex: fileRegex, string: relative) else { return true }
            let name = url.lastPathComponent
            if matches(regex: nameRegex, string: name, anchored: false) {
                results.append(relativePath(from: cwd, to: url.path))
                if results.count >= maxFilesResult { return false }
            }
            return true
        }
        return results.isEmpty ? "No matches found." : results.joined(separator: "\n")
    }

    private static func grep(pattern: String, rootPath: String, filePattern: String, maxMatches: Int) -> String {
        let root = resolveURL(rootPath)
        guard let lineRegex = try? NSRegularExpression(pattern: pattern) else {
            return "Error: Invalid regex"
        }
        let fileGlobBody = globToRegex(filePattern, recursiveDoubleStar: true)
        guard let fileRegex = try? NSRegularExpression(pattern: "^" + fileGlobBody + "$") else {
            return "Error: Invalid file_pattern"
        }
        let cwd = FileManager.default.currentDirectoryPath
        var results: [String] = []
        var truncated = false

        walkFiles(root: root, recursive: true) { url, relative in
            guard matches(regex: fileRegex, string: relative) else { return true }
            let values = try? url.resourceValues(forKeys: [.fileSizeKey])
            if let size = values?.fileSize, size > maxFileSize { return true }
            guard let data = try? Data(contentsOf: url),
                  let text = String(data: data, encoding: .utf8)
            else { return true }

            let rel = relativePath(from: cwd, to: url.path)
            var lineNumber = 0
            for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
                lineNumber += 1
                let lineString = String(line)
                if matches(regex: lineRegex, string: lineString, anchored: false) {
                    let trimmed = lineString.trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
                    let lineOut = trimmed.count > maxLineChars
                        ? String(trimmed.prefix(maxLineChars)) + "... (line truncated)"
                        : trimmed
                    results.append("\(rel):\(lineNumber): \(lineOut)")
                    if results.count >= maxMatches {
                        truncated = true
                        return false
                    }
                }
            }
            return true
        }

        if truncated {
            return results.joined(separator: "\n") + "\n... (truncated at \(maxMatches) matches)"
        }
        return results.isEmpty ? "No matches found." : results.joined(separator: "\n")
    }

    // MARK: - Helpers

    private static func resolveURL(_ path: String) -> URL {
        let expanded = (path as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded).standardizedFileURL
        return url.resolvingSymlinksInPath()
    }

    private static func relativePath(from base: String, to target: String) -> String {
        let baseComponents = (base as NSString).standardizingPath.split(separator: "/").map(String.init)
        let targetComponents = (target as NSString).standardizingPath.split(separator: "/").map(String.init)
        var common = 0
        while common < baseComponents.count, common < targetComponents.count,
              baseComponents[common] == targetComponents[common] {
            common += 1
        }
        let upCount = baseComponents.count - common
        let ups = Array(repeating: "..", count: upCount)
        let downs = Array(targetComponents[common...])
        let combined = ups + downs
        return combined.isEmpty ? "." : combined.joined(separator: "/")
    }

    private static func walkFiles(
        root: URL,
        recursive: Bool,
        visit: (URL, String) -> Bool
    ) {
        let fm = FileManager.default
        let basePath = root.path
        if recursive {
            guard let enumerator = fm.enumerator(
                at: root,
                includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
            ) else { return }
            while let url = enumerator.nextObject() as? URL {
                let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey])
                if values?.isDirectory == true {
                    if ignoredDirectoryNames.contains(url.lastPathComponent) {
                        enumerator.skipDescendants()
                    }
                    continue
                }
                guard values?.isRegularFile == true else { continue }
                let relative = relativePathString(base: basePath, target: url.path)
                if !visit(url, relative) { return }
            }
        } else {
            let contents = (try? fm.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
            )) ?? []
            for url in contents {
                let isFile = (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) ?? false
                guard isFile else { continue }
                let relative = url.lastPathComponent
                if !visit(url, relative) { return }
            }
        }
    }

    private static func relativePathString(base: String, target: String) -> String {
        let basePrefix = base.hasSuffix("/") ? base : base + "/"
        if target.hasPrefix(basePrefix) {
            return String(target.dropFirst(basePrefix.count))
        }
        return target
    }

    private static func matches(regex: NSRegularExpression, string: String, anchored: Bool = true) -> Bool {
        let range = NSRange(location: 0, length: string.utf16.count)
        if anchored {
            if let match = regex.firstMatch(in: string, range: range) {
                return match.range == range
            }
            return false
        }
        return regex.firstMatch(in: string, range: range) != nil
    }

    /// Convert a glob (with ** support) to a regex body. When
    /// `recursiveDoubleStar` is false, ** behaves as a plain * (single segment),
    /// matching Python glob's `recursive=False` semantics.
    private static func globToRegex(_ glob: String, recursiveDoubleStar: Bool) -> String {
        var result = ""
        let chars = Array(glob)
        var idx = 0
        while idx < chars.count {
            let char = chars[idx]
            if char == "*" {
                if idx + 1 < chars.count, chars[idx + 1] == "*", recursiveDoubleStar {
                    if idx + 2 < chars.count, chars[idx + 2] == "/" {
                        // **/ → optional any-depth prefix
                        result += "(?:.+/)?"
                        idx += 3
                        continue
                    }
                    result += ".*"
                    idx += 2
                    continue
                }
                result += "[^/]*"
                idx += 1
            } else if char == "?" {
                result += "[^/]"
                idx += 1
            } else if "\\^$.|()[]{}+".contains(char) {
                result += "\\\(char)"
                idx += 1
            } else {
                result.append(char)
                idx += 1
            }
        }
        return result
    }
}
