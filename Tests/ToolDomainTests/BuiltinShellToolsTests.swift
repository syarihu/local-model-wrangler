import Foundation
import Testing
@testable import ToolDomain

@Suite("BuiltinShellTools Tests")
struct BuiltinShellToolsTests {
    @Test("Metadata and properties")
    func metadata() {
        let toolNames = BuiltinShellTools.tools.map(\.name)
        #expect(toolNames.contains("gh"))
        #expect(toolNames.contains("git"))

        #expect(BuiltinShellTools.handles("gh"))
        #expect(BuiltinShellTools.handles("git"))
        #expect(!BuiltinShellTools.handles("other"))

        #expect(BuiltinShellTools.minimumSessionMode(for: "gh") == .explore)
        #expect(BuiltinShellTools.minimumSessionMode(for: "git") == .explore)
        #expect(!BuiltinShellTools.isMutating(name: "gh"))
        #expect(!BuiltinShellTools.isMutating(name: "git"))
        #expect(!BuiltinShellTools.isSerial(name: "gh"))
        #expect(!BuiltinShellTools.isSerial(name: "git"))
        #expect(!BuiltinShellTools.needsApproval(name: "gh"))
        #expect(!BuiltinShellTools.needsApproval(name: "git"))
    }

    @Test("gh tool validation and subcommand allowlist")
    func ghValidation() async {
        // Missing args
        let missingArgs = await BuiltinShellTools.callTool(name: "gh", arguments: [:])
        #expect(missingArgs.contains("missing required argument 'args'"))

        // Empty args
        let emptyArgs = await BuiltinShellTools.callTool(name: "gh", arguments: ["args": [String]()])
        #expect(emptyArgs.contains("requires at least one argument"))

        // Disallowed subcommand (e.g. auth)
        let blockedFamily = await BuiltinShellTools.callTool(name: "gh", arguments: ["args": ["auth", "token"]])
        #expect(blockedFamily.contains("is not allowed. Allowed families:"))

        // Allowed family but missing action (e.g. pr)
        let missingAction = await BuiltinShellTools.callTool(name: "gh", arguments: ["args": ["pr"]])
        #expect(missingAction.contains("needs an action"))

        // Disallowed action in allowed family (e.g. pr close)
        let blockedAction = await BuiltinShellTools.callTool(name: "gh", arguments: ["args": ["pr", "close", "123"]])
        #expect(blockedAction.contains("action must be one of:"))
    }

    @Test("git tool validation and subcommand allowlist")
    func gitValidation() async {
        // Missing cwd
        let missingCwd = await BuiltinShellTools.callTool(name: "git", arguments: ["args": ["status"]])
        #expect(missingCwd.contains("missing required argument 'cwd'"))

        // Missing args
        let missingArgs = await BuiltinShellTools.callTool(name: "git", arguments: ["cwd": "/tmp"])
        #expect(missingArgs.contains("missing required argument 'args'"))

        // Disallowed subcommand (e.g. push)
        let blockedPush = await BuiltinShellTools.callTool(name: "git", arguments: ["cwd": "/tmp", "args": ["push"]])
        #expect(blockedPush.contains("is not allowed. Allowed:"))

        // Disallowed subcommand (e.g. commit)
        let blockedCommit = await BuiltinShellTools.callTool(name: "git", arguments: ["cwd": "/tmp", "args": ["commit"]])
        #expect(blockedCommit.contains("is not allowed. Allowed:"))

        // Disallowed config override (-c)
        let configOverride = await BuiltinShellTools.callTool(
            name: "git",
            arguments: ["cwd": "/tmp", "args": ["status", "-c", "core.hooksPath=/dev/null"]]
        )
        #expect(configOverride.contains("-c/--config overrides are not permitted"))
    }
}
