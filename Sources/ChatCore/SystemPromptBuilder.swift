import Foundation
import Model

/// Builds the system prompt for local LLM chat sessions.
/// Output is guaranteed to be byte-for-byte identical across runs with the same inputs
/// to preserve llama-server / mlx_lm.server prompt-cache prefixes.
public enum SystemPromptBuilder: Sendable {
    public static func systemPrompt(
        for targets: [ExplorationTarget],
        mode: SessionMode,
        date: Date = Date(),
        gitAvailable: Bool = true,
        projectInstructions: String? = nil,
        indexedTargetIDs: Set<UUID>? = nil
    ) -> String {
        var lines: [String] = []

        // Pin the mode line at the top. The mode is locked after the session
        // starts, so this string is stable across turns and doesn't break the
        // prompt cache prefix. If tools[] and the description don't match, the
        // local LLM tends to hallucinate unadvertised tools via text fallback,
        // so the capability description is generated from here.
        lines.append("Session mode: \(mode.rawValue.uppercased()) — \(mode.shortDescription)")
        lines.append("")

        if !targets.isEmpty {
            // nil means every target is indexed.
            let indexed = targets.filter { indexedTargetIDs?.contains($0.id) ?? true }
            let searchable = !indexed.isEmpty
            lines.append("You are a code exploration assistant. The user selected the following repositories to explore:")
            for target in targets {
                lines.append("- \(target.name): \(target.path)")
            }
            lines.append("")
            lines.append(capabilitySummary(for: mode, gitAvailable: gitAvailable, semanticSearch: searchable))
            lines.append("")
            lines.append("IMPORTANT: Use ONLY the function tools provided to you via the function-calling API for this turn.")
            lines.append("Do NOT print tool names, JSON, or any tool_calls block as plain text — the runtime executes function calls automatically.")
            lines.append("Do NOT invent tool names that are not in the provided tools list — the runtime rejects unknown names.")
            lines.append("")
            lines.append("CRITICAL — DO NOT STOP EARLY:")
            lines.append("- The user's request often requires MULTIPLE tool calls in sequence (read several files, edit several files, then verify).")
            lines.append("- After each tool result, ask yourself: \"Have I fully completed everything the user asked for?\" If the answer is no or unclear, CALL ANOTHER TOOL — do not write a final reply yet.")
            lines.append("- A final reply (no tool call) means \"I am done.\" Only do this once every part of the request is actually finished.")
            lines.append("- If the user said \"edit these 4 files\", you must edit all 4 before replying. If they said \"investigate X and fix Y\", you must finish both before replying.")
            lines.append("- Default behaviour when in doubt: call one more tool to make progress, instead of writing a wrap-up message.")
            lines.append("")
            lines.append("PATH RULES:")
            lines.append("- ALWAYS pass an ABSOLUTE path that is one of the listed paths above or a subpath under them.")
            lines.append("- NEVER pass relative paths like \".\", \"./src\", \"src/foo.swift\", or just a filename. Tools will reject them.")
            lines.append("- Do not guess at paths outside the listed targets. The user only granted access to the listed paths; reaching outside (e.g. ~/Desktop, ~/Documents) will fail with a macOS permission prompt and waste tool rounds.")
            lines.append("")
            lines.append("TOOL SELECTION RULES (follow strictly to save tool rounds and tokens):")
            lines.append(
                "1. CONCEPTUAL queries (\"auth flow\", \"where errors are logged\", "
                    + "\"ログ出してる場所\", \"how does X work\") → "
                    + (searchable
                        ? "call `semantic_search` FIRST. "
                            + "It returns ranked snippets in one shot, often eliminating follow-up reads."
                        : "start with `grep` or `search_files` using likely keywords or identifiers, "
                            + "then read only the matching parts.")
            )
            lines.append(
                "2. EXACT-IDENTIFIER queries (known function name, error message, type name) "
                    + "→ use `grep` for the literal string."
            )
            lines.append(
                "3. `read_file` is a LAST RESORT — first narrow the target with "
                    + (searchable ? "`semantic_search` or `grep`" : "`grep` or `search_files`")
                    + ". Reading large files blindly burns context."
            )
            lines.append(
                "3a. When you do call `read_file`, prefer `offset` (1-indexed start line) and "
                    + "`limit` (line count) to fetch ONLY the lines you need. Re-reading the same "
                    + "file in full from multiple rounds is the single biggest source of prompt "
                    + "bloat in long sessions."
            )
            if searchable {
                lines.append(
                    "4. If `semantic_search` is not in your available tools (embedding server off "
                        + "or index empty), fall back to `grep` for both case 1 and case 2."
                )
                if indexed.count < targets.count {
                    let names = indexed.map(\.name).joined(separator: ", ")
                    lines.append("`semantic_search` covers only these targets: \(names). Use `grep` for the others.")
                }
            } else {
                lines.append("`semantic_search` is not available in this session, even if a tool description mentions it.")
            }
        }

        if let projectInstructions {
            lines.append("")
            lines.append(projectInstructions)
            lines.append("")
        }

        // Reply in whatever language the user writes in, instead of a fixed
        // language. This is a static instruction (it doesn't depend on the actual
        // message), so it stays identical across turns/sessions and never perturbs
        // the prompt-cache prefix.
        lines.append("Reply to the user concisely, in the same language the user writes in.")

        // The local LLM doesn't know the current date due to its training
        // cutoff, so put a date that updates every turn at the end. It's at the
        // end rather than the start to match how llama-server / mlx_lm.server's
        // prompt cache only reuses "the range where the prefix matches" — placing
        // the date at the start would full-prefill the entire system prompt +
        // conversation history every time the day changes. With day-level
        // granularity the prompt cache stays valid all day. When second-level
        // exact time is needed the `current_datetime` tool returns it, so this is
        // deliberately rounded to day granularity here.
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd EEEE"
        lines.append("Today's date: \(formatter.string(from: date))")
        return lines.joined(separator: "\n")
    }

    /// Mode-linked capability description. Aligns the wording with the effective
    /// set passed in `tools[]` to suppress the local LLM hallucinating
    /// unadvertised tool names.
    public static func capabilitySummary(
        for mode: SessionMode,
        gitAvailable: Bool = true,
        semanticSearch: Bool = true
    ) -> String {
        switch mode {
        case .explore:
            return "Available capabilities: file exploration "
                + "(list_directory, read_file, search_files, search_files_regex, grep), "
                + (semanticSearch ? "semantic_search (when indexed), " : "")
                + (gitAvailable ? "local git inspection (git), " : "")
                + "GitHub via the gh CLI (gh), and live web lookups via web_search "
                + "(Gemini-grounded Google Search; rate-limited per session — use sparingly) "
                + "— all read-only. "
                + "File edits, git commits, pushes, and shell command execution "
                + "are NOT available in this session."
        case .edit:
            return "Available capabilities: file exploration tools (read-only) plus "
                + "write operations scoped to the listed paths — Write to create/overwrite "
                + "a file, Edit to replace exact text in a file, git_commit to stage and "
                + "commit, git_create_branch to start a branch. "
                + "git_commit / git_create_branch surface an inline approval panel before "
                + "running. Live web lookups via web_search (Gemini-grounded Google Search; "
                + "rate-limited per session) are also available. "
                + "Remote pushes (git_push, gh_pr_create) and shell command "
                + "execution are NOT available."
        case .command:
            return "Available capabilities: full read + write toolset, plus remote "
                + "operations (git_push, gh_pr_create), live web lookups via web_search "
                + "(Gemini-grounded Google Search; rate-limited per session), web_fetch "
                + "(approval-required URL fetch with sandbox + SSRF block + size cap), and "
                + "arbitrary shell command execution (run_command). Every shell command "
                + "and every web_fetch invocation surfaces an inline approval panel before "
                + "running — pick `timeout_seconds` to fit the command's nature "
                + "(default 300, builds typically 600-1800). "
                + "Use run_command only when no more specific tool fits — prefer "
                + "Write/Edit/git_* for file and git operations."
        case .autoCommand:
            return "Available capabilities: same as command mode (full read + write + "
                + "shell + web_search + web_fetch), but `run_command` invocations that you "
                + "mark as safe will execute without asking the user. "
                + "web_fetch STILL requires approval in this mode (every URL fetch the user "
                + "must confirm) because it fans out to arbitrary remote hosts. "
                + "Write / Edit are auto-approved as "
                + "in other modes. `git_commit` / `git_create_branch` STILL require "
                + "approval in this mode because git hooks (`pre-commit`, "
                + "`commit-msg`, `post-checkout`) can run arbitrary code. "
                + "`git_push` / `gh_pr_create` STILL require approval because they "
                + "publish to a remote. For `run_command`, you decide: pass "
                + "`requires_approval: true` for anything potentially dangerous "
                + "(rm -rf of meaningful directories, package installs that run "
                + "postinstall scripts, force pushes, modifying files outside the "
                + "listed targets, network side effects, etc.); pass `false` (or omit) "
                + "for safe diagnostic / build / test commands. The runtime "
                + "additionally forces approval for sudo / rm -rf of root-or-home / "
                + "remote code execution (curl|sh / bash <(curl)) / raw disk writes "
                + "(dd / mkfs / diskutil eraseDisk) / recursive permission changes on "
                + "system paths / fork bombs, regardless of your hint. Be "
                + "conservative — when in doubt, set requires_approval to true."
        }
    }
}
