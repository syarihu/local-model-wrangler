@testable import ChatCore
import Foundation
import Model
import Testing

@Suite("ChatCore Tests")
struct ChatCoreTests {
    // MARK: - ToolCallParser

    @Test("Parse tool calls from markdown code fences")
    func parseMarkdownToolCalls() {
        let text = """
        I will read the file for you.

        ```json
        {
          "name": "read_file",
          "arguments": {
            "path": "/Users/me/project/main.swift",
            "limit": 100,
            "offset": 1
          }
        }
        ```
        """
        let calls = ToolCallParser.extractToolCallsFromText(text)
        #expect(calls.count == 1)
        #expect(calls[0].name == "read_file")
        // Sorted keys ensure stable key order across runs
        #expect(calls[0].arguments.contains("\"limit\":100"))
        #expect(calls[0].arguments.contains("\"offset\":1"))
        #expect(calls[0].arguments.contains("main.swift"))
        let parsedArgs = try? JSONSerialization.jsonObject(with: Data(calls[0].arguments.utf8)) as? [String: Any]
        #expect(parsedArgs?["path"] as? String == "/Users/me/project/main.swift")
        #expect(parsedArgs?["limit"] as? Int == 100)
        #expect(parsedArgs?["offset"] as? Int == 1)
    }

    @Test("Parse tool calls from XML tags")
    func parseXmlToolCalls() {
        let text = """
        <tool_call>
        {"name": "git", "arguments": {"subcommand": "status"}}
        </tool_call>
        """
        let calls = ToolCallParser.extractToolCallsFromText(text)
        #expect(calls.count == 1)
        #expect(calls[0].name == "git")
        let parsedArgs = try? JSONSerialization.jsonObject(with: Data(calls[0].arguments.utf8)) as? [String: Any]
        #expect(parsedArgs?["subcommand"] as? String == "status")
    }

    @Test("Parse multiple tool calls and tool_calls array")
    func parseMultipleToolCalls() {
        let text = """
        ```tool_call
        {
          "tool_calls": [
            {"function": {"name": "list_directory", "arguments": {"path": "/tmp"}}},
            {"tool": "current_datetime", "arguments": {}}
          ]
        }
        ```
        """
        let calls = ToolCallParser.extractToolCallsFromText(text)
        #expect(calls.count == 2)
        #expect(calls[0].name == "list_directory")
        let dirArgs = try? JSONSerialization.jsonObject(with: Data(calls[0].arguments.utf8)) as? [String: Any]
        #expect(dirArgs?["path"] as? String == "/tmp")
        #expect(calls[1].name == "current_datetime")
        #expect(calls[1].arguments == "{}")
    }

    @Test("Handle malformed or empty tool call input gracefully")
    func parseMalformedToolCalls() {
        #expect(ToolCallParser.extractToolCallsFromText("").isEmpty)
        #expect(ToolCallParser.extractToolCallsFromText("Just a regular response without tools.").isEmpty)
        #expect(ToolCallParser.extractToolCallsFromText("```json\n{ invalid json }\n```").isEmpty)
        #expect(ToolCallParser.extractToolCallsFromText("<tool_call>not a json</tool_call>").isEmpty)
    }

    // MARK: - SystemPromptBuilder

    @Test("Deterministic system prompt building with fixed date")
    func systemPromptDeterminism() {
        let targets = [
            ExplorationTarget(id: UUID(), name: "MyRepo", path: "/Users/me/repo")
        ]
        let fixedDate = Date(timeIntervalSince1970: 1_773_187_200) // 2026-03-11

        let prompt1 = SystemPromptBuilder.systemPrompt(for: targets, mode: .explore, date: fixedDate)
        let prompt2 = SystemPromptBuilder.systemPrompt(for: targets, mode: .explore, date: fixedDate)
        #expect(prompt1 == prompt2)
        #expect(prompt1.hasPrefix("Session mode: EXPLORE — Read-only"))
        #expect(prompt1.contains("MyRepo: /Users/me/repo"))
        #expect(prompt1.contains("PATH RULES:"))
        #expect(prompt1.contains("TOOL SELECTION RULES"))
        #expect(prompt1.hasSuffix("Today's date: 2026-03-11 Wednesday"))
    }

    @Test("Capability summary covers all session modes")
    func capabilitySummaryCoverage() {
        for mode in SessionMode.allCases {
            let summary = SystemPromptBuilder.capabilitySummary(for: mode)
            #expect(!summary.isEmpty)
            #expect(summary.hasPrefix("Available capabilities:"))
            switch mode {
            case .explore:
                #expect(summary.contains("NOT available in this session"))
            case .edit:
                #expect(summary.contains("Write"))
                #expect(summary.contains("Edit"))
            case .command:
                #expect(summary.contains("run_command"))
                #expect(summary.contains("web_fetch"))
            case .autoCommand:
                #expect(summary.contains("same as command mode"))
            }
        }
    }

    // MARK: - SessionTitleGenerator

    @Test("Sanitize generated title cleans thinking block and symbols")
    func sanitizeTitleBasics() {
        let raw = "<think>Let me summarize this.</think>「バグ修正の調査」"
        let sanitized = SessionTitleGenerator.sanitizeGeneratedTitle(raw, originalUserMessage: "アプリが起動時にクラッシュする原因を調べて修正してください。")
        #expect(sanitized == "バグ修正の調査")
    }

    @Test("Sanitize generated title strips prefix")
    func sanitizeTitlePrefix() {
        let raw = "Title: Fix Authentication Flow"
        let sanitized = SessionTitleGenerator.sanitizeGeneratedTitle(raw, originalUserMessage: "Please check the OAuth authentication flow and fix any token refresh issues.")
        #expect(sanitized == "Fix Authentication Flow")

        let rawJa = "タイトル：ログイン画面の改修"
        let sanitizedJa = SessionTitleGenerator.sanitizeGeneratedTitle(rawJa, originalUserMessage: "ログイン画面のUIを改修してボタンの配置を調整してほしい。")
        #expect(sanitizedJa == "ログイン画面の改修")
    }

    @Test("Sanitize generated title rejects format collapse and prompt leakage")
    func sanitizeTitleRejections() {
        // Multi-line markdown heading
        let markdownCollapse = "## タイトル\n\nここに説明が入ります。"
        #expect(SessionTitleGenerator.sanitizeGeneratedTitle(markdownCollapse, originalUserMessage: "テスト") == nil)

        // System prompt leakage
        let leakage = "タイトル生成器"
        #expect(SessionTitleGenerator.sanitizeGeneratedTitle(leakage, originalUserMessage: "テスト") == nil)

        // Verbatim copy of user input
        let userInput = "これはユーザーが入力した長文のメッセージですそのままコピーしないでください"
        #expect(SessionTitleGenerator.sanitizeGeneratedTitle(userInput, originalUserMessage: userInput) == nil)

        // Unclosed <think> tag caused by token cutoff
        let unclosedThink = "<think>ユーザーの意図を考察中... 適切なタイトルを検討..."
        #expect(SessionTitleGenerator.sanitizeGeneratedTitle(unclosedThink, originalUserMessage: "テスト") == nil)
    }

    @Test("Sanitize generated title truncates to 30 characters")
    func sanitizeTitleLengthLimit() {
        let longTitle = "あいうえおかきくけこさしすせそたちつてとなにぬねのはひふへほまみむめもやゆよ"
        let sanitized = SessionTitleGenerator.sanitizeGeneratedTitle(longTitle, originalUserMessage: "適当な短いプロンプト")
        #expect(sanitized?.count == 30)
    }

    // MARK: - SlashCommandParser

    @Test("SlashCommand frontmatter parsing and argument expansion")
    func slashCommandParsing() {
        let content = """
        ---
        description: Run tests with filter
        argument-hint: [test-pattern]
        allowed-tools: run_command
        ---
        swift test --filter $ARGUMENTS
        """
        let (fm, body) = SlashCommandParser.splitFrontmatter(content)
        #expect(!fm.isEmpty)
        #expect(body == "swift test --filter $ARGUMENTS")

        let meta = SlashCommandParser.parseFrontmatter(fm)
        #expect(meta["description"] == "Run tests with filter")
        #expect(meta["argument-hint"] == "[test-pattern]")
        #expect(meta["allowed-tools"] == "run_command")

        let cmd = SlashCommand(
            name: "test",
            scope: .global,
            description: meta["description"],
            argumentHint: meta["argument-hint"],
            allowedTools: ["run_command"],
            body: body,
            sourcePath: "/path/to/test.md"
        )
        let expanded = SlashCommandParser.expand(cmd, arguments: "ModelTests")
        #expect(expanded == "swift test --filter ModelTests")
    }

    @Test("SlashCommand tokenization and numbered argument substitution")
    func slashCommandNumberedArgs() {
        let tokens = SlashCommandParser.tokenize("arg1 \"second arg with space\" arg3")
        #expect(tokens == ["arg1", "second arg with space", "arg3"])

        let cmd = SlashCommand(
            name: "diff",
            scope: .global,
            body: "git diff $1 $2",
            sourcePath: ""
        )
        let expanded = SlashCommandParser.expand(cmd, arguments: "main feature")
        #expect(expanded == "git diff main feature")

        // Cascading argument protection ($1 contains "$2", ensure it does not get replaced by arg 2)
        let cascadeCmd = SlashCommand(
            name: "echo",
            scope: .global,
            body: "echo $1 and $2",
            sourcePath: ""
        )
        let cascadeExpanded = SlashCommandParser.expand(cascadeCmd, arguments: "\"$2\" real2")
        #expect(cascadeExpanded == "echo $2 and real2")
    }

    @Test("SlashCommand query matching")
    func slashCommandMatching() {
        let cmd1 = SlashCommand(name: "commit", scope: .global, description: "Commit changes", body: "", sourcePath: "")
        let cmd2 = SlashCommand(name: "checkout", scope: .global, description: "Switch branch", body: "", sourcePath: "")
        let cmd3 = SlashCommand(name: "test", scope: .global, description: "Run test suite", body: "", sourcePath: "")

        let matched = SlashCommandParser.match(commands: [cmd1, cmd2, cmd3], query: "c")
        #expect(matched.count == 2)
        #expect(matched.contains { $0.name == "commit" })
        #expect(matched.contains { $0.name == "checkout" })
    }

    // MARK: - RoundReadBudget Tests

    @Test("RoundReadBudget does not trim single reads even if large")
    func roundReadBudgetSingleRead() {
        let largeText = String(repeating: "Line of text\n", count: 2000)
        let outcome = ToolOutcome(callID: "call_1", text: largeText, isError: false)
        let budgeted = RoundReadBudget.apply(reads: [outcome], budget: 1024)
        #expect(budgeted.count == 1)
        #expect(budgeted[0].text == largeText)
    }

    @Test("RoundReadBudget trims multiple reads exceeding budget")
    func roundReadBudgetMultipleReads() {
        let smallText = "Short content\n"
        let largeText = String(repeating: "Line of text\n", count: 500)
        let outcome1 = ToolOutcome(callID: "call_1", text: smallText, isError: false)
        let outcome2 = ToolOutcome(callID: "call_2", text: largeText, isError: false)

        let budgeted = RoundReadBudget.apply(
            reads: [outcome1, outcome2],
            budget: 1000,
            minTrimmedBytes: 500
        )
        #expect(budgeted.count == 2)
        // Small read was kept whole
        #expect(budgeted[0].text == smallText)
        // Large read was trimmed with slice header and continuation hint
        #expect(budgeted[1].text.contains("[read_file slice:"))
        #expect(budgeted[1].text.contains("offset/limit"))
    }

    @Test("RoundReadBudget slice header parsing")
    func roundReadBudgetSliceHeader() {
        let header1 = "[read_file slice: lines 12–45 of 800 (trimmed)]"
        let parsed1 = RoundReadBudget.parseSliceHeader(header1)
        #expect(parsed1?.start == 12)
        #expect(parsed1?.total == 800)

        let header2 = "[read_file slice: lines 1–100 of ?]"
        let parsed2 = RoundReadBudget.parseSliceHeader(header2)
        #expect(parsed2?.start == 1)
        #expect(parsed2?.total == nil)
    }

    // MARK: - ToolCallPlanner Tests

    @Test("ToolCallPlanner canonical signature sorts dictionary keys and excludes internal metadata")
    func toolCallPlannerCanonicalSignature() {
        let sig1 = ToolCallPlanner.canonicalSignature(name: "read_file", argumentsJSON: "{\"b\":2,\"a\":1}")
        let sig2 = ToolCallPlanner.canonicalSignature(name: "read_file", argumentsJSON: "{\"a\":1,\"b\":2}")
        #expect(sig1 == sig2)
        #expect(sig1 == "read_file::{\"a\":1,\"b\":2}")

        let sigWithMetadata = ToolCallPlanner.canonicalSignature(
            name: "read_file",
            argumentsJSON: "{\"_turn_id\":\"t1\",\"_target_ids\":[\"id1\"],\"a\":1,\"b\":2}"
        )
        #expect(sigWithMetadata == "read_file::{\"a\":1,\"b\":2}")
    }

    @Test("ToolCallPlanner suppresses unadvertised tools")
    func toolCallPlannerUnadvertised() {
        let call = ToolInvocation(id: "c1", name: "unknown_tool", arguments: "{}")
        let plan = ToolCallPlanner.plan(
            calls: [call],
            advertisedToolNames: ["read_file"],
            sessionMode: .explore,
            historyForTurn: [:],
            isSerial: { _ in false },
            isMutating: { _ in false },
            dedupGuidance: { _, _ in "" }
        )
        #expect(plan.suppressedOutcomes.count == 1)
        #expect(plan.suppressedOutcomes[0].reason == "tool_not_advertised")
        #expect(plan.suppressedOutcomes[0].outcome.isError == true)
        #expect(plan.parallelCalls.isEmpty)
        #expect(plan.serialCalls.isEmpty)
    }

    @Test("ToolCallPlanner deduplicates intra-batch and across turn history")
    func toolCallPlannerDedup() {
        let call1 = ToolInvocation(id: "c1", name: "read_file", arguments: "{\"path\":\"foo.swift\"}")
        let call2 = ToolInvocation(id: "c2", name: "read_file", arguments: "{\"path\":\"foo.swift\"}")
        let plan = ToolCallPlanner.plan(
            calls: [call1, call2],
            advertisedToolNames: ["read_file"],
            sessionMode: .explore,
            historyForTurn: [:],
            isSerial: { _ in false },
            isMutating: { _ in false },
            dedupGuidance: { _, _ in "try other tool" }
        )
        #expect(plan.parallelCalls.count == 1)
        #expect(plan.parallelCalls[0].id == "c1")
        #expect(plan.suppressedOutcomes.count == 1)
        #expect(plan.suppressedOutcomes[0].call.id == "c2")
        #expect(plan.suppressedOutcomes[0].reason == "duplicate_tool_call")

        // Turn history dedup
        let sig = ToolCallPlanner.canonicalSignature(name: "read_file", argumentsJSON: "{\"path\":\"foo.swift\"}")
        let plan2 = ToolCallPlanner.plan(
            calls: [call1],
            advertisedToolNames: ["read_file"],
            sessionMode: .explore,
            historyForTurn: [sig: "content"],
            isSerial: { _ in false },
            isMutating: { _ in false },
            dedupGuidance: { _, _ in "" }
        )
        #expect(plan2.parallelCalls.isEmpty)
        #expect(plan2.suppressedOutcomes.count == 1)
        #expect(plan2.suppressedOutcomes[0].reason == "duplicate_tool_call")
    }

    @Test("ToolCallPlanner partitions into parallel and serial lanes with mutation detection")
    func toolCallPlannerLanes() {
        let readCall = ToolInvocation(id: "c1", name: "read_file", arguments: "{\"path\":\"a\"}")
        let editCall = ToolInvocation(id: "c2", name: "Edit", arguments: "{\"path\":\"a\"}")
        let plan = ToolCallPlanner.plan(
            calls: [readCall, editCall],
            advertisedToolNames: ["read_file", "Edit"],
            sessionMode: .command,
            historyForTurn: [:],
            isSerial: { $0 == "Edit" },
            isMutating: { $0 == "Edit" },
            dedupGuidance: { _, _ in "" }
        )
        #expect(plan.parallelCalls.map(\.id) == ["c1"])
        #expect(plan.serialCalls.map(\.id) == ["c2"])
        #expect(plan.batchHasMutation == true)
    }
}
