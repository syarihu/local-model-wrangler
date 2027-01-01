import Foundation
import Testing
@testable import ToolDomain

@Suite("GitHubArgumentPolicy Tests")
struct GitHubArgumentPolicyTests {
    /// Refusals happen before gh is launched, so no network is needed.
    @Test("gh refuses a browser and environment access", arguments: [
        ["pr", "view", "1", "--web"],
        ["pr", "view", "1", "--web=true"],
        ["pr", "view", "-w"],
        ["pr", "view", "1", "-cw"],
        ["issue", "list", "-w"],
        ["search", "code", "query", "-w"],
        ["repo", "view", "-w"],
        ["run", "view", "-vw"],
        ["pr", "list", "-S", "--", "--web"],
        ["pr", "list", "--json", "title", "--jq", "env"],
        ["pr", "list", "--json", "title", "--jq=env.HOME"],
        ["pr", "list", "--json", "title", "-q", "$ENV.HOME"],
        ["pr", "list", "--json", "title", "-qenv"],
        ["pr", "list", "--json", "title", "-q=[env]"],
        ["pr", "list", "--json", "title", "-dqenv|keys"],
        ["run", "list", "--json", "name", "-aqenv"],
        ["pr", "view", "1\u{0}"]
    ])
    func refusals(args: [String]) async {
        let output = await BuiltinShellTools.callTool(name: "gh", arguments: ["args": args])
        #expect(output.hasPrefix("Error: gh") && !output.contains("exited with code"), "\(args): \(output)")
    }

    @Test("gh read forms pass", arguments: [
        ["pr", "view", "123"],
        ["pr", "diff", "123", "--patch"],
        ["issue", "list", "--state", "open", "--limit", "20"],
        ["search", "code", "--repo", "owner/repo", "query"],
        ["run", "list", "-w", "ci.yml"],
        ["run", "list", "-wci.yml"],
        ["pr", "list", "--json", "title", "--jq", ".[].title"],
        ["pr", "list", "-q", ".[] | .environment"],
        ["pr", "list", "-R", "owner/web", "-Bnew"],
        ["pr", "list", "-S", "env"],
        ["search", "issues", "--", "-label:bug"]
    ])
    func allowed(args: [String]) {
        #expect(GitHubArgumentPolicy.refusal(for: args) == nil, "\(args)")
    }

    @Test("shellEscape keeps a value one literal word")
    func shellEscape() async throws {
        let values = ["a'\u{301};false;'", "=ls", "a b", "", "$HOME", "it's"]
        for value in values {
            let command = "/usr/bin/printf %s " + ToolHelpers.shellEscape(value)
            let process = Process()
            let pipe = Pipe()
            process.executableURL = URL(fileURLWithPath: "/bin/zsh")
            process.arguments = ["-f", "-c", command]
            process.standardOutput = pipe
            try process.run()
            let data = try pipe.fileHandleForReading.readToEnd() ?? Data()
            process.waitUntilExit()
            #expect(process.terminationStatus == 0, "\(value)")
            #expect(Array(data) == Array(value.utf8), "\(value)")
        }
    }
}
