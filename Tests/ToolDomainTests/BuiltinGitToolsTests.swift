import Foundation
import Testing
@testable import ToolDomain

@Suite("BuiltinGitTools Tests", .serialized)
struct BuiltinGitToolsTests {
    private func makeTempDir() -> URL {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("git_tests_\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        return tempDir
    }

    private func cleanup(url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    @Test("Metadata and properties")
    func metadata() {
        let toolNames = BuiltinGitTools.tools.map(\.name)
        #expect(toolNames.contains("git_commit"))
        #expect(toolNames.contains("git_create_branch"))
        #expect(toolNames.contains("git_push"))

        #expect(BuiltinGitTools.handles("git_commit"))
        #expect(BuiltinGitTools.handles("git_create_branch"))
        #expect(BuiltinGitTools.handles("git_push"))
        #expect(!BuiltinGitTools.handles("unknown"))

        #expect(BuiltinGitTools.minimumSessionMode(for: "git_commit") == .edit)
        #expect(BuiltinGitTools.minimumSessionMode(for: "git_create_branch") == .edit)
        #expect(BuiltinGitTools.minimumSessionMode(for: "git_push") == .command)

        #expect(BuiltinGitTools.isMutating(name: "git_commit"))
        #expect(BuiltinGitTools.isMutating(name: "git_create_branch"))
        #expect(BuiltinGitTools.isMutating(name: "git_push"))

        #expect(BuiltinGitTools.isSerial(name: "git_commit"))
        #expect(BuiltinGitTools.isSerial(name: "git_create_branch"))
        #expect(BuiltinGitTools.isSerial(name: "git_push"))

        #expect(BuiltinGitTools.needsApproval(name: "git_commit"))
        #expect(BuiltinGitTools.needsApproval(name: "git_create_branch"))
        #expect(BuiltinGitTools.needsApproval(name: "git_push"))
    }

    @Test("Session mode enforcement")
    func sessionModeEnforcement() async {
        let commitExplore = await BuiltinGitTools.callTool(
            name: "git_commit",
            arguments: [
                "cwd": "/tmp",
                "message": "test",
                "_session_mode": SessionMode.explore.rawValue
            ]
        )
        #expect(commitExplore.contains("requires session mode 'edit' or higher"))

        let pushEdit = await BuiltinGitTools.callTool(
            name: "git_push",
            arguments: [
                "cwd": "/tmp",
                "_session_mode": SessionMode.edit.rawValue
            ]
        )
        #expect(pushEdit.contains("requires session mode 'command' or higher"))
    }

    @Test("Argument validation and approval rejection")
    func validationAndApproval() async {
        let tempDir = makeTempDir()
        defer { cleanup(url: tempDir) }

        // ToolDomain fails closed without an environment, so install a permissive one:
        // this stretch is about argument validation, not scope/approval. The denial
        // case below installs its own (denying) environment.
        await TestContextLock.shared.withContext(.permissiveForTests) {
            // Missing message
            let missingMsg = await BuiltinGitTools.callTool(
                name: "git_commit",
                arguments: [
                    "cwd": tempDir.path,
                    "_session_mode": SessionMode.edit.rawValue
                ]
            )
            #expect(missingMsg.contains("missing required argument 'message'"))

            // Missing approval context
            let missingCtx = await BuiltinGitTools.callTool(
                name: "git_commit",
                arguments: [
                    "cwd": tempDir.path,
                    "message": "init",
                    "_session_mode": SessionMode.edit.rawValue
                ]
            )
            #expect(missingCtx.contains("missing approval context"))

            // git init to test git operations in a real repository
            _ = await ToolHelpers.runGit(args: ["init"], cwd: tempDir.path)

            // Option injection attempt (branch name starting with -)
            let injectionBranch = await BuiltinGitTools.callTool(
                name: "git_create_branch",
                arguments: [
                    "cwd": tempDir.path,
                    "branch_name": "-D",
                    "_session_mode": SessionMode.edit.rawValue,
                    "_session_id": UUID().uuidString,
                    "_turn_id": UUID().uuidString
                ]
            )
            #expect(injectionBranch.contains("cannot start with '-'"))

            // Option injection attempt (base ref starting with -)
            let injectionBase = await BuiltinGitTools.callTool(
                name: "git_create_branch",
                arguments: [
                    "cwd": tempDir.path,
                    "branch_name": "safe-branch",
                    "base": "--orphan",
                    "_session_mode": SessionMode.edit.rawValue,
                    "_session_id": UUID().uuidString,
                    "_turn_id": UUID().uuidString
                ]
            )
            #expect(injectionBase.contains("cannot start with '-'"))

            // Invalid branch name in git repo
            let invalidBranch = await BuiltinGitTools.callTool(
                name: "git_create_branch",
                arguments: [
                    "cwd": tempDir.path,
                    "branch_name": "feature/branch with spaces",
                    "_session_mode": SessionMode.edit.rawValue,
                    "_session_id": UUID().uuidString,
                    "_turn_id": UUID().uuidString
                ]
            )
            #expect(invalidBranch.contains("not a valid branch name") || invalidBranch.contains("Error: git checkout -b failed"))
        }

        // Denial handling
        await TestContextLock.shared.withContext(
            ToolEnvironment(
                // Intentionally permissive: this test exercises approval, not scoping.
                scopeChecker: { _, _ in nil },
                approvalHandler: { _, _, _, _, _, _, _ in
                    .denied(message: "Branch creation forbidden")
                }
            )
        ) {
            let deniedBranch = await BuiltinGitTools.callTool(
                name: "git_create_branch",
                arguments: [
                    "cwd": tempDir.path,
                    "branch_name": "my-branch",
                    "_session_mode": SessionMode.edit.rawValue,
                    "_session_id": UUID().uuidString,
                    "_turn_id": UUID().uuidString
                ]
            )
            #expect(deniedBranch.contains("Error: [USER_DENIED]"))
            #expect(deniedBranch.contains("Branch creation forbidden"))
        }
    }
}
