import Foundation
import Testing
@testable import ToolDomain
import Utility

@Suite("BuiltinFileTools Tests", .serialized)
struct BuiltinFileToolsTests {
    private func makeTempDir() -> URL {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tool_tests_\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        return tempDir
    }

    private func cleanup(url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    @Test("Metadata and properties")
    func metadata() {
        let toolNames = BuiltinFileTools.tools.map(\.name)
        #expect(toolNames.contains("Write"))
        #expect(toolNames.contains("Edit"))

        #expect(BuiltinFileTools.handles("Write"))
        #expect(BuiltinFileTools.handles("Edit"))
        #expect(!BuiltinFileTools.handles("unknown"))

        #expect(BuiltinFileTools.minimumSessionMode(for: "Write") == .edit)
        #expect(BuiltinFileTools.minimumSessionMode(for: "Edit") == .edit)
        #expect(BuiltinFileTools.isMutating(name: "Write"))
        #expect(BuiltinFileTools.isMutating(name: "Edit"))
        #expect(BuiltinFileTools.isSerial(name: "Write"))
        #expect(BuiltinFileTools.isSerial(name: "Edit"))
        #expect(!BuiltinFileTools.needsApproval(name: "Write"))
        #expect(!BuiltinFileTools.needsApproval(name: "Edit"))
    }

    @Test("Session mode enforcement")
    func sessionModeEnforcement() async {
        let resultNoMode = await BuiltinFileTools.callTool(
            name: "Write",
            arguments: ["file_path": "/tmp/test.txt", "content": "hello"]
        )
        #expect(resultNoMode.contains("requires session context"))

        let resultExploreMode = await BuiltinFileTools.callTool(
            name: "Write",
            arguments: [
                "file_path": "/tmp/test.txt",
                "content": "hello",
                "_session_mode": SessionMode.explore.rawValue
            ]
        )
        #expect(resultExploreMode.contains("requires session mode 'edit' or higher"))
    }

    @Test("Write tool creates and overwrites files")
    func writeTool() async throws {
        let tempDir = makeTempDir()
        defer { cleanup(url: tempDir) }

        // ToolDomain fails closed without an environment, so install a permissive one:
        // this test is about the tool's own behavior, not scope/approval.
        try await TestContextLock.shared.withContext(.permissiveForTests) {
            let targetFile = tempDir.appendingPathComponent("nested/test.txt")

            // 1. Create new file
            let createResult = await BuiltinFileTools.callTool(
                name: "Write",
                arguments: [
                    "file_path": targetFile.path,
                    "content": "Line 1\nLine 2\n",
                    "_session_mode": SessionMode.edit.rawValue
                ]
            )
            #expect(createResult.contains("Created \(targetFile.path)"))
            #expect(FileManager.default.fileExists(atPath: targetFile.path))
            let writtenContent = try String(contentsOf: targetFile, encoding: .utf8)
            #expect(writtenContent == "Line 1\nLine 2\n")

            // 2. Overwrite file
            let overwriteResult = await BuiltinFileTools.callTool(
                name: "Write",
                arguments: [
                    "file_path": targetFile.path,
                    "content": "Line 1 modified\nLine 2\n",
                    "_session_mode": SessionMode.edit.rawValue
                ]
            )
            #expect(overwriteResult.contains("Overwrote \(targetFile.path)"))
            let overwrittenContent = try String(contentsOf: targetFile, encoding: .utf8)
            #expect(overwrittenContent == "Line 1 modified\nLine 2\n")
        }
    }

    @Test("Write tool validates arguments and scope")
    func writeToolValidation() async {
        let tempDir = makeTempDir()
        defer { cleanup(url: tempDir) }

        // Missing file_path
        let missingPathResult = await BuiltinFileTools.callTool(
            name: "Write",
            arguments: ["content": "abc", "_session_mode": SessionMode.edit.rawValue]
        )
        #expect(missingPathResult.contains("missing required argument 'file_path'"))

        // Missing content
        let missingContentResult = await BuiltinFileTools.callTool(
            name: "Write",
            arguments: ["file_path": "/tmp/a.txt", "_session_mode": SessionMode.edit.rawValue]
        )
        #expect(missingContentResult.contains("missing required argument 'content'"))

        // Scope checker rejecting
        await TestContextLock.shared.withContext(
            ToolEnvironment(
                scopeChecker: { url, _ in
                    if url.path.contains("forbidden") {
                        return "Error: path is outside exploration scope"
                    }
                    return nil
                },
                // Intentionally permissive: this test exercises scoping, not approval.
                approvalHandler: { _, _, _, _, _, _, _ in .approved }
            )
        ) {
            let forbiddenPath = tempDir.appendingPathComponent("forbidden.txt").path
            let outOfScopeResult = await BuiltinFileTools.callTool(
                name: "Write",
                arguments: [
                    "file_path": forbiddenPath,
                    "content": "bad",
                    "_session_mode": SessionMode.edit.rawValue
                ]
            )
            #expect(outOfScopeResult.contains("outside exploration scope"))
            #expect(!FileManager.default.fileExists(atPath: forbiddenPath))
        }
    }

    @Test("Edit tool validation and single/multi replacements")
    func editTool() async throws {
        let tempDir = makeTempDir()
        defer { cleanup(url: tempDir) }

        let targetFile = tempDir.appendingPathComponent("sample.txt")
        let initialText = "foo bar foo baz\n"
        try initialText.write(to: targetFile, atomically: true, encoding: .utf8)

        // ToolDomain fails closed without an environment, so install a permissive one:
        // this test is about the tool's own behavior, not scope/approval.
        try await TestContextLock.shared.withContext(.permissiveForTests) {
            // Missing old_string
            let missingOld = await BuiltinFileTools.callTool(
                name: "Edit",
                arguments: [
                    "file_path": targetFile.path,
                    "new_string": "x",
                    "_session_mode": SessionMode.edit.rawValue
                ]
            )
            #expect(missingOld.contains("missing required argument 'old_string'"))

            // Identical old and new string
            let identical = await BuiltinFileTools.callTool(
                name: "Edit",
                arguments: [
                    "file_path": targetFile.path,
                    "old_string": "foo",
                    "new_string": "foo",
                    "_session_mode": SessionMode.edit.rawValue
                ]
            )
            #expect(identical.contains("identical"))

            // Empty old_string
            let emptyOld = await BuiltinFileTools.callTool(
                name: "Edit",
                arguments: [
                    "file_path": targetFile.path,
                    "old_string": "",
                    "new_string": "foo",
                    "_session_mode": SessionMode.edit.rawValue
                ]
            )
            #expect(emptyOld.contains("must not be empty"))

            // String not found
            let notFound = await BuiltinFileTools.callTool(
                name: "Edit",
                arguments: [
                    "file_path": targetFile.path,
                    "old_string": "nonexistent",
                    "new_string": "replacement",
                    "_session_mode": SessionMode.edit.rawValue
                ]
            )
            #expect(notFound.contains("not found"))

            // Ambiguous match with replace_all: false
            let ambiguous = await BuiltinFileTools.callTool(
                name: "Edit",
                arguments: [
                    "file_path": targetFile.path,
                    "old_string": "foo",
                    "new_string": "qux",
                    "_session_mode": SessionMode.edit.rawValue
                ]
            )
            #expect(ambiguous.contains("not unique (2 matches)"))

            // Replace all matches
            let replaceAll = await BuiltinFileTools.callTool(
                name: "Edit",
                arguments: [
                    "file_path": targetFile.path,
                    "old_string": "foo",
                    "new_string": "qux",
                    "replace_all": true,
                    "_session_mode": SessionMode.edit.rawValue
                ]
            )
            #expect(replaceAll.contains("Edited \(targetFile.path) (2 replacements)"))
            let contentAfterAll = try String(contentsOf: targetFile, encoding: .utf8)
            #expect(contentAfterAll == "qux bar qux baz\n")

            // Single unique replacement
            let singleReplace = await BuiltinFileTools.callTool(
                name: "Edit",
                arguments: [
                    "file_path": targetFile.path,
                    "old_string": "bar",
                    "new_string": "BAR",
                    "_session_mode": SessionMode.edit.rawValue
                ]
            )
            #expect(singleReplace.contains("Edited \(targetFile.path) (1 replacement)"))
            let finalContent = try String(contentsOf: targetFile, encoding: .utf8)
            #expect(finalContent == "qux BAR qux baz\n")
        }
    }

    @Test("Write refuses to run when no scope checker is installed")
    func writeToolFailsClosedWithoutEnvironment() async {
        let tempDir = makeTempDir()
        defer { cleanup(url: tempDir) }

        let targetFile = tempDir.appendingPathComponent("unscoped.txt")
        await TestContextLock.shared.withContext(ToolEnvironment()) {
            let result = await BuiltinFileTools.callTool(
                name: "Write",
                arguments: [
                    "file_path": targetFile.path,
                    "content": "should not be written",
                    "_session_mode": SessionMode.edit.rawValue
                ]
            )
            #expect(result.contains("no scope checker installed"))
            // Fail closed, not "denied by the user" — the wording must not blame the user.
            #expect(!result.contains("USER_DENIED"))
            #expect(!FileManager.default.fileExists(atPath: targetFile.path))
        }
    }

    @Test("PathResolver expands bare and prefixed tilde")
    func pathResolverTilde() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        #expect(PathResolver.expandTilde("~") == home)
        #expect(PathResolver.expandTilde("~/foo/bar") == "\(home)/foo/bar")
        #expect(PathResolver.expandTilde("/var/log") == "/var/log")
    }
}
