import Foundation
import Testing
@testable import Utility

@Suite("ShellHelper Tests")
struct ShellHelperTests {
    @Test("shellEscape keeps a value one literal word")
    func shellEscape() throws {
        let values = ["a'\u{301};false;'", "=ls", "a b", "", "$HOME", "it's"]
        for value in values {
            // The last word shows that an empty value is still passed as a word.
            let command = "/usr/bin/printf '%s\\0' " + ShellHelper.shellEscape(value) + " end"
            let process = Process()
            let pipe = Pipe()
            process.executableURL = URL(fileURLWithPath: "/bin/zsh")
            process.arguments = ["-f", "-c", command]
            process.standardOutput = pipe
            try process.run()
            let data = try pipe.fileHandleForReading.readToEnd() ?? Data()
            process.waitUntilExit()
            #expect(process.terminationStatus == 0, "\(value)")
            #expect(Array(data) == Array("\(value)\0end\0".utf8), "\(value)")
        }
    }
}
