@testable import lmw
import Testing

@Suite("Review options")
struct ReviewOptionsTests {
    private func options(_ arguments: [String]) -> ReviewOptions? {
        guard case let .run(options) = ReviewOptions.parse(arguments) else { return nil }
        return options
    }

    private func isUsageError(_ arguments: [String]) -> Bool {
        if case .usageError = ReviewOptions.parse(arguments) { return true }
        return false
    }

    @Test("Defaults")
    func defaults() {
        #expect(options([]) == ReviewOptions())
        #expect(ReviewOptions().waitTimeoutSeconds == 300)
        #expect(ReviewOptions().format == .pretty)
    }

    @Test("Every option")
    func everyOption() {
        let parsed = options([
            "develop", "--format", "json", "--timeout", "60", "--wait-timeout", "0", "--trust", "--start-server"
        ])
        #expect(parsed == ReviewOptions(
            base: "develop", format: .json, timeoutSeconds: 60, waitTimeoutSeconds: 0, trust: true, startServer: true
        ))
        #expect(options(["--uncommitted"])?.uncommitted == true)
    }

    @Test("Usage errors", arguments: [
        ["a", "b"], ["--uncommitted", "main"], ["--mode", "edit"], ["-p", "x"], ["--stdin"], ["-x"],
        ["--format", "xml"], ["--format"], ["--timeout", "0"], ["--wait-timeout", "-1"], [""]
    ])
    func usageErrors(arguments: [String]) {
        #expect(isUsageError(arguments))
    }

    @Test("A huge timeout is capped")
    func hugeTimeout() {
        #expect(options(["--timeout", String(Int.max)])?.timeoutSeconds == ReviewOptions.maxTimeoutSeconds)
    }

    @Test("Help")
    func help() {
        #expect(ReviewOptions.parse(["--help"]) == .help)
        #expect(ReviewOptions.parse(["main", "-h"]) == .help)
    }
}
