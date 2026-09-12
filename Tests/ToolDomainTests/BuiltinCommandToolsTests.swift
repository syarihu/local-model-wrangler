import Foundation
import Testing
@testable import ToolDomain
import Utility

@Suite("BuiltinCommandTools Tests", .serialized)
struct BuiltinCommandToolsTests {
    private func makeTempDir() -> URL {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmd_tests_\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        return tempDir
    }

    private func cleanup(url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    @Test("Metadata and properties")
    func metadata() {
        let toolNames = BuiltinCommandTools.tools.map(\.name)
        #expect(toolNames.contains("run_command"))
        #expect(toolNames.contains("read_command_log"))

        #expect(BuiltinCommandTools.handles("run_command"))
        #expect(BuiltinCommandTools.handles("read_command_log"))
        #expect(!BuiltinCommandTools.handles("unknown"))

        #expect(BuiltinCommandTools.minimumSessionMode(for: "run_command") == .command)
        #expect(BuiltinCommandTools.minimumSessionMode(for: "read_command_log") == .command)
        #expect(BuiltinCommandTools.isMutating(name: "run_command"))
        #expect(!BuiltinCommandTools.isMutating(name: "read_command_log"))
        #expect(BuiltinCommandTools.isSerial(name: "run_command"))
        #expect(!BuiltinCommandTools.isSerial(name: "read_command_log"))
        #expect(BuiltinCommandTools.needsApproval(name: "run_command"))
        #expect(!BuiltinCommandTools.needsApproval(name: "read_command_log"))
    }

    @Test("Session mode enforcement")
    func sessionModeEnforcement() async {
        let resultExplore = await BuiltinCommandTools.callTool(
            name: "run_command",
            arguments: [
                "command": "ls",
                "cwd": "/tmp",
                "_session_mode": SessionMode.explore.rawValue
            ]
        )
        #expect(resultExplore.contains("requires session mode 'command' or higher"))

        let resultEdit = await BuiltinCommandTools.callTool(
            name: "run_command",
            arguments: [
                "command": "ls",
                "cwd": "/tmp",
                "_session_mode": SessionMode.edit.rawValue
            ]
        )
        #expect(resultEdit.contains("requires session mode 'command' or higher"))
    }

    @Test("Argument validation and approval context")
    func argumentValidation() async {
        // ToolDomain fails closed without an environment, so install a permissive one:
        // this test is about argument handling, not scope/approval.
        await TestContextLock.shared.withContext(.permissiveForTests) {
            let sessionID = UUID()
            let turnID = UUID()

            // Missing command
            let missingCmd = await BuiltinCommandTools.callTool(
                name: "run_command",
                arguments: [
                    "cwd": "/tmp",
                    "_session_mode": SessionMode.command.rawValue,
                    "_session_id": sessionID.uuidString,
                    "_turn_id": turnID.uuidString
                ]
            )
            #expect(missingCmd.contains("missing required argument 'command'"))

            // Missing cwd
            let missingCwd = await BuiltinCommandTools.callTool(
                name: "run_command",
                arguments: [
                    "command": "echo test",
                    "_session_mode": SessionMode.command.rawValue,
                    "_session_id": sessionID.uuidString,
                    "_turn_id": turnID.uuidString
                ]
            )
            #expect(missingCwd.contains("missing required argument 'cwd'"))

            // Missing approval context
            let missingContext = await BuiltinCommandTools.callTool(
                name: "run_command",
                arguments: [
                    "command": "echo test",
                    "cwd": "/tmp",
                    "_session_mode": SessionMode.command.rawValue
                ]
            )
            #expect(missingContext.contains("missing approval context"))
        }
    }

    @Test("Approval handling and command execution")
    func approvalAndExecution() async {
        let tempDir = makeTempDir()
        defer { cleanup(url: tempDir) }

        let sessionID = UUID()
        let turnID = UUID()

        // 1. User denies command
        await TestContextLock.shared.withContext(
            ToolEnvironment(
                // Intentionally permissive: this test exercises approval, not scoping.
                scopeChecker: { _, _ in nil },
                approvalHandler: { _, _, _, _, _, _, _ in
                    .denied(message: "Not allowed right now")
                }
            )
        ) {
            let deniedResult = await BuiltinCommandTools.callTool(
                name: "run_command",
                arguments: [
                    "command": "echo 'should not run'",
                    "cwd": tempDir.path,
                    "_session_mode": SessionMode.command.rawValue,
                    "_session_id": sessionID.uuidString,
                    "_turn_id": turnID.uuidString
                ]
            )
            #expect(deniedResult.contains("Error: [USER_DENIED]"))
            #expect(deniedResult.contains("Not allowed right now"))
        }

        // 2. User approves command
        await TestContextLock.shared.withContext(
            ToolEnvironment(
                // Intentionally permissive: this test exercises approval, not scoping.
                scopeChecker: { _, _ in nil },
                approvalHandler: { _, _, _, _, _, _, _ in
                    .approved
                }
            )
        ) {
            let approvedResult = await BuiltinCommandTools.callTool(
                name: "run_command",
                arguments: [
                    "command": "echo 'hello world'",
                    "cwd": tempDir.path,
                    "_session_mode": SessionMode.command.rawValue,
                    "_session_id": sessionID.uuidString,
                    "_turn_id": turnID.uuidString
                ]
            )
            #expect(approvedResult.contains("exit_code: 0"))
            #expect(approvedResult.contains("hello world"))
        }
    }

    @Test("Dangerous command forces approval even in auto_command mode")
    func dangerousCommandForcesApproval() async {
        let tempDir = makeTempDir()
        defer { cleanup(url: tempDir) }

        let sessionID = UUID()
        let turnID = UUID()

        let approvalAsked = Locked(false)
        await TestContextLock.shared.withContext(
            ToolEnvironment(
                // Intentionally permissive: this test exercises approval, not scoping.
                scopeChecker: { _, _ in nil },
                approvalHandler: { _, _, _, _, _, _, _ in
                    approvalAsked.set(true)
                    return .denied(message: "Prevented dangerous command")
                }
            )
        ) {
            let result = await BuiltinCommandTools.callTool(
                name: "run_command",
                arguments: [
                    "command": "sudo rm -rf /tmp/something",
                    "cwd": tempDir.path,
                    "requires_approval": false,
                    "_session_mode": SessionMode.autoCommand.rawValue,
                    "_session_id": sessionID.uuidString,
                    "_turn_id": turnID.uuidString
                ]
            )
            #expect(approvalAsked.value)
            #expect(result.contains("Error: [USER_DENIED]"))
        }
    }

    @Test("read_command_log validation")
    func readCommandLogValidation() async {
        // Missing log_id
        let missingLogId = await BuiltinCommandTools.callTool(
            name: "read_command_log",
            arguments: [
                "_session_mode": SessionMode.command.rawValue
            ]
        )
        #expect(missingLogId.contains("missing required argument 'log_id'"))

        // Non-existent log_id
        let fakeLogId = UUID().uuidString
        let notFound = await BuiltinCommandTools.callTool(
            name: "read_command_log",
            arguments: [
                "log_id": fakeLogId,
                "_session_mode": SessionMode.command.rawValue
            ]
        )
        #expect(notFound.contains("not found") || notFound.contains("Error:"))
    }

    @Test("run_command refuses to run when no approval handler is installed")
    func runCommandFailsClosedWithoutApprovalHandler() async {
        let tempDir = makeTempDir()
        defer { cleanup(url: tempDir) }

        let marker = tempDir.appendingPathComponent("ran.txt")
        // Scope check passes, but no approval handler is installed. The tool must
        // refuse rather than assume approval.
        await TestContextLock.shared.withContext(ToolEnvironment(scopeChecker: { _, _ in nil })) {
            let result = await BuiltinCommandTools.callTool(
                name: "run_command",
                arguments: [
                    "command": "touch " + marker.path,
                    "cwd": tempDir.path,
                    "_session_mode": SessionMode.command.rawValue,
                    "_session_id": UUID().uuidString,
                    "_turn_id": UUID().uuidString
                ]
            )
            #expect(result.contains("no approval handler installed"))
            // Fail closed, not "denied by the user" — the wording must not blame the user.
            #expect(!result.contains("USER_DENIED"))
            #expect(!FileManager.default.fileExists(atPath: marker.path))
        }
    }
}
