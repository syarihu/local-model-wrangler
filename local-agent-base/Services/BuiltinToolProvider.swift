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
    /// 1 ツール呼び出しあたりの結果上限。32KB → 16KB に引き下げ。
    /// 観測 (turn 1 で 16+ ラウンド): 個々の tool result は 1〜11KB だが累積で
    /// 80KB 近くまで膨張し、後半 round の TTFT が 50〜70s に達する。1 件あたりを
    /// 削っても累積問題は完全には消えないが、`read_file` を含む大物呼び出しの
    /// 上限を半減させて、`offset`/`limit` 経由の絞り込み読みへ誘導する。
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

    /// Static tool list. `semanticSearchTool` は条件付きで `dynamicTools(...)` 経由で
    /// 出し入れする。
    static var tools: [MCPTool] {
        fileTools + BuiltinShellTools.tools + BuiltinWriteTools.tools + [BuiltinWebFetchTool.tool]
    }

    /// `semantic_search` を含めるかどうかは ChatService から有効状態を見て切り替える。
    /// `web_fetch` は `.command` / `.autoCommand` でしか使えないが、tools[] への
    /// 出し入れは ChatService 側の mode フィルタ (`allowedBuiltinNames`) に任せる。
    static func dynamicTools(includingSemanticSearch: Bool) -> [MCPTool] {
        var result = fileTools + BuiltinShellTools.tools + BuiltinWriteTools.tools
        result.append(BuiltinWebFetchTool.tool)
        if includingSemanticSearch {
            result.append(semanticSearchTool)
        }
        return result
    }

    /// 探索対象が無くても常に提供されるツール群。ローカル LLM の知識カットオフを
    /// 補うために target 未選択チャットでも呼び出せる必要があるツール、つまり
    /// 「ローカルパスに依存しない外部情報源」をここに置く。
    /// - `current_datetime`: 現在日時 (training data lag 補正)
    /// - `web_search`: live web 検索 (Gemini grounding 経由 / target 不要)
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

    /// 各 builtin ツールの「最低必要な SessionMode」の単一ソース (広告と権限制御
    /// に限る)。`allowedBuiltinNames(in:)` (publish 側) と
    /// `BuiltinWriteTools.enforceSessionMode(...)` (実行時 enforcement) の両方が
    /// このマップを参照することで、新ツール追加時に「広告したのに enforcement で
    /// 拒否される」「逆に弾かれない」といったズレ事故を防ぐ。
    /// 戻り値が `nil` のものは builtin として認識されないツール (= 実行時に
    /// reject 対象)。
    ///
    /// 注: 新しい mutating ツール (例: `run_command`) を追加するときは、ここに
    /// 加えるだけでなく `ChatService.mutatingToolNames` (per-turn dedup の
    /// invalidation 判定) と必要なら `ChatService.approvalToolNames`
    /// (`_session_id` 注入経路) も追随させる必要がある。これらは「広告/権限」
    /// ではなく「実行セマンティクス」に属するので別管理のままにしている。
    static func minimumSessionMode(for toolName: String) -> SessionMode? {
        // always-on / 探索系は read-only で `.explore` から使える。
        if toolName == currentDatetimeTool.name { return .explore }
        if toolName == semanticSearchTool.name { return .explore }
        if fileToolNames.contains(toolName) { return .explore }
        // gh / git は `BuiltinShellTools` 側でサブコマンド allowlist が破壊操作を弾く。
        if toolName == "gh" || toolName == "git" { return .explore }
        // web_search は外部 API 呼び出しだがローカル副作用は無いので explore から
        // 許可する。コスト面の暴走防止は `web_search_max_calls_per_session` で
        // セッション内回数を制限する経路に分離してある。
        if toolName == BuiltinWebSearchTool.toolName { return .explore }
        // 局所書き込み: `.edit` 以上で許可。
        if ["Write", "Edit", "git_commit", "git_create_branch"].contains(toolName) {
            return .edit
        }
        // 外部公開を伴う操作 / 任意 shell 実行 / 任意 URL 取得: `.command` 限定。
        // `web_fetch` は副作用無いが、外部ネットワークへの egress + 承認 UI を
        // 必要とするため、explore 系よりもう一段強いモードに置く。
        if ["git_push", "gh_pr_create", "run_command", BuiltinWebFetchTool.toolName].contains(toolName) {
            return .command
        }
        // `read_command_log` は run_command のフルログを読む read-only ツール。
        // run_command と同じ `.command` 限定にし、approval / mutating 登録は不要
        // (副作用なし)。
        if toolName == "read_command_log" {
            return .command
        }
        return nil
    }

    /// `SessionMode` ごとに許可される builtin ツール名集合。`always-on` 系
    /// (`current_datetime`) は mode に関わらず使えるので含めない (上位で union
    /// する)。MCP 由来のツールは builtin 集合の外なので、ChatService 側で
    /// 「`.command` のみ通す」判断を別途行う (出自不明の MCP を `.explore` /
    /// `.edit` で公開すると read-only / write-only の境界が約束できないため)。
    static func allowedBuiltinNames(in mode: SessionMode, semanticSearchEnabled: Bool) -> Set<String> {
        // dynamicTools(...) で expose しうる builtin ツール群を全列挙し、
        // `minimumSessionMode(for:) <= mode` を満たすものだけ通す。`current_datetime`
        // は always-on で別経路だが、ここでも `.explore` 以上で必ず allowed に
        // 入る (= 利用側 union と一致する) ので含めても無害。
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
            // Default 8 → 5: 観測 (`tool_call` JSONL 集計) で semantic_search が
            // 累積 tool 出力の 29% を占めていて、1 call あたり 9-11KB に達して
            // いた。k=5 にすると 1 call あたり ~5-6KB に縮み、prompt 累積を抑制
            // できる。LLM 側は ranked top-k を見て十分判断できるケースが多い。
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
        // CLAUDE.md 規約: dict キー順を `.sortedKeys` で固定。観測値 (inputBytes)
        // を turn 跨ぎで再現可能にするため、計測経路でも同じ規約を守る。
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
        // セッション選択 target ID を基本スコープにしつつ、`target_hint` (絶対パス) が
        // 渡されてればそれにマッチする単一 target に絞り込む。マッチ判定は「target.path
        // の絶対化版が hint の prefix になっている」もの中で最長 prefix を採用 — repo
        // 内で worktree 含めて複数候補ある時に最も具体的な (= 自分が居る worktree)
        // を選ぶ。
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
            // Default 50 → 25: 観測上 grep は 1 call あたり 1-2KB と小さいが、
            // 大量ヒット時にスパイクするので予防的に半減。LLM が「足りない」と
            // 判断したら明示的に上げて呼べる。
            let maxMatches = (arguments["max_matches"] as? Int) ?? 25
            return grep(pattern: pattern, rootPath: root, filePattern: filePattern, maxMatches: maxMatches)
        default:
            return "Error: unknown tool '\(name)'"
        }
    }

    /// `~/...` または `/...` で始まる絶対パスのみ受け付ける。`.` や `foo/bar`
    /// 等の相対パスはアプリ CWD (Finder 経由起動だと `/` や `~`) に解決されて
    /// 意図せず Desktop/Documents 等に到達し macOS の TCC ダイアログを誘発する
    /// ので、明示的に絶対パスを要求する。
    private static func ensureAbsolute(_ path: String) -> String? {
        if path.hasPrefix("/") || path.hasPrefix("~") {
            return nil
        }
        return "Error: relative path '\(path)' is not allowed — pass an absolute path (e.g. /Users/.../repo) under one of the listed exploration targets"
    }

    /// `current_datetime` の出力。ISO 8601 + 曜日 + ローカルタイムゾーン名を
    /// 1 行に詰めて返す。LLM が parse しやすい形と人間が読みやすい形の両立。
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
            // offset/limit のどちらも指定がなければ従来動作 (= 全文返す、上限超は
            // BuiltinToolProvider.callTool 側で truncate される)。指定がある場合だけ
            // 行スライスして、ヘッダ行で「ファイル中の何行目〜何行目を返したか」を
            // 明示する (LLM が次に読む範囲を判断しやすいように)。
            guard offset != nil || limit != nil else {
                return content
            }
            // 行スライス時の末尾改行ルール: ファイル末尾に単一の `\n` がある場合
            // (= POSIX 慣例) はその空要素を行数に数えない。`...\n\n` のように
            // 連続改行で終わるファイルだと、最後の空行 1 つだけが潰れて行番号が
            // 1 ずれるが、ファイル全体の意味は保たれるので許容している。
            var lines = content.components(separatedBy: "\n")
            if lines.last == "" {
                lines.removeLast()
            }
            let totalLines = lines.count
            let startIndex = max(0, (offset ?? 1) - 1)
            guard startIndex < totalLines else {
                // EOF 越えは Error: にする。retry 経路に乗せて、続けて offset を
                // 巻き戻すなり別ファイルを読むなり LLM 側で軌道修正させる。
                // メトリクス上も「無意味な成功」を避ける。
                return "Error: read_file offset \(offset ?? 1) is past EOF "
                    + "(file has \(totalLines) lines). Use a smaller offset or omit it to read from the start."
            }
            let endIndex: Int = {
                guard let limit else { return totalLines }
                return min(totalLines, startIndex + limit)
            }()
            let slice = lines[startIndex ..< endIndex].joined(separator: "\n")
            // ヘッダはコード以外のファイル (md/html/yaml 等) で本文と混ざらない
            // ように `// ...` 形式 (コメントマーカー) を避け、bracket 形式にする。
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
