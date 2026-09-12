import Foundation
import Testing
@testable import ToolDomain

@Suite("BuiltinGitHubTools Tests", .serialized)
struct BuiltinGitHubToolsTests {
    private func makeTempDir() -> URL {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gh_tests_\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        return tempDir
    }

    private func cleanup(url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    @Test("Metadata and properties")
    func metadata() {
        let toolNames = BuiltinGitHubTools.tools.map(\.name)
        #expect(toolNames.contains("gh_pr_create"))

        #expect(BuiltinGitHubTools.handles("gh_pr_create"))
        #expect(!BuiltinGitHubTools.handles("unknown"))

        #expect(BuiltinGitHubTools.minimumSessionMode(for: "gh_pr_create") == .command)
        #expect(BuiltinGitHubTools.isMutating(name: "gh_pr_create"))
        #expect(BuiltinGitHubTools.isSerial(name: "gh_pr_create"))
        #expect(BuiltinGitHubTools.needsApproval(name: "gh_pr_create"))
    }

    @Test("Session mode enforcement")
    func sessionModeEnforcement() async {
        let resultExplore = await BuiltinGitHubTools.callTool(
            name: "gh_pr_create",
            arguments: [
                "cwd": "/tmp",
                "title": "My PR",
                "body": "PR description",
                "_session_mode": SessionMode.explore.rawValue
            ]
        )
        #expect(resultExplore.contains("requires session mode 'command' or higher"))

        let resultEdit = await BuiltinGitHubTools.callTool(
            name: "gh_pr_create",
            arguments: [
                "cwd": "/tmp",
                "title": "My PR",
                "body": "PR description",
                "_session_mode": SessionMode.edit.rawValue
            ]
        )
        #expect(resultEdit.contains("requires session mode 'command' or higher"))
    }

    @Test("Argument validation")
    func argumentValidation() async {
        // ToolDomain fails closed without an environment, so install a permissive one:
        // this test is about argument handling, not scope/approval.
        await TestContextLock.shared.withContext(.permissiveForTests) {
            let sessionID = UUID()
            let turnID = UUID()

            // Missing cwd
            let missingCwd = await BuiltinGitHubTools.callTool(
                name: "gh_pr_create",
                arguments: [
                    "title": "Test PR",
                    "body": "Test body",
                    "_session_mode": SessionMode.command.rawValue,
                    "_session_id": sessionID.uuidString,
                    "_turn_id": turnID.uuidString
                ]
            )
            #expect(missingCwd.contains("missing required argument 'cwd'"))

            // Missing title
            let missingTitle = await BuiltinGitHubTools.callTool(
                name: "gh_pr_create",
                arguments: [
                    "cwd": "/tmp",
                    "body": "Test body",
                    "_session_mode": SessionMode.command.rawValue,
                    "_session_id": sessionID.uuidString,
                    "_turn_id": turnID.uuidString
                ]
            )
            #expect(missingTitle.contains("missing required argument 'title'"))

            // Missing body
            let missingBody = await BuiltinGitHubTools.callTool(
                name: "gh_pr_create",
                arguments: [
                    "cwd": "/tmp",
                    "title": "Test PR",
                    "_session_mode": SessionMode.command.rawValue,
                    "_session_id": sessionID.uuidString,
                    "_turn_id": turnID.uuidString
                ]
            )
            #expect(missingBody.contains("missing required argument 'body'"))

            // Missing approval context
            let missingCtx = await BuiltinGitHubTools.callTool(
                name: "gh_pr_create",
                arguments: [
                    "cwd": "/tmp",
                    "title": "Test PR",
                    "body": "Test body",
                    "_session_mode": SessionMode.command.rawValue
                ]
            )
            #expect(missingCtx.contains("missing approval context"))
        }
    }

    @Test("Approval denial handling")
    func approvalDenial() async {
        let tempDir = makeTempDir()
        defer { cleanup(url: tempDir) }

        let sessionID = UUID()
        let turnID = UUID()

        await TestContextLock.shared.withContext(
            ToolEnvironment(
                // Intentionally permissive: this test exercises approval, not scoping.
                scopeChecker: { _, _ in nil },
                approvalHandler: { _, _, _, _, _, _, _ in
                    .denied(message: "PR creation denied by user")
                }
            )
        ) {
            let result = await BuiltinGitHubTools.callTool(
                name: "gh_pr_create",
                arguments: [
                    "cwd": tempDir.path,
                    "title": "Feature PR",
                    "body": "Closes #123",
                    "_session_mode": SessionMode.command.rawValue,
                    "_session_id": sessionID.uuidString,
                    "_turn_id": turnID.uuidString
                ]
            )
            #expect(result.contains("Error: [USER_DENIED]"))
            #expect(result.contains("tool=gh_pr_create"))
            #expect(result.contains("PR creation denied by user"))
        }
    }
}
