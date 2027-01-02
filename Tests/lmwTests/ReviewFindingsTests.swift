@testable import lmw
import Testing

@Suite("Review findings")
struct ReviewFindingsTests {
    private func only(_ line: String) -> ReviewFinding? {
        let reply = ReviewReply(line)
        return reply.unparsed.isEmpty && reply.findings.count == 1 ? reply.findings.first : nil
    }

    @Test("Variations of the format", arguments: [
        "- [high] a/b.swift:12 — broken", "* [High] `a/b.swift:12` – broken", "• **[HIGH]** a/b.swift:12 - broken",
        "1. [critical] **a/b.swift:12**: broken", "- [high] a/b.swift:12-20 — broken",
        "- [high] a/b.swift:12:5 — broken", "[high] a/b.swift:12 — broken", "- **High** a/b.swift:12 — broken",
        "- **[high] a/b.swift:12** — broken"
    ])
    func variations(line: String) {
        #expect(only(line) == .init(file: "a/b.swift", line: 12, severity: .high, reason: "broken"))
    }

    @Test("No line number, odd paths and severity words")
    func locations() {
        #expect(only("- [warning] a.swift — x") == .init(file: "a.swift", line: nil, severity: .medium, reason: "x"))
        #expect(only("- [nit] my dir/a b.swift:3 — x")?.file == "my dir/a b.swift")
        #expect(only("- [info] __init__.py:3 — x")?.file == "__init__.py")
        #expect(only("- [low] a.swift: x")?.line == nil)
    }

    @Test("A dash in a path is not a separator")
    func dashedPath() {
        #expect(only("- [high] api—legacy.swift:12 — broken")
            == .init(file: "api—legacy.swift", line: 12, severity: .high, reason: "broken"))
        #expect(only("- [high] a–b-c.swift:3: x")?.file == "a–b-c.swift")
        #expect(only("- [high] a.swift — see b.swift:12 - it breaks")
            == .init(file: "a.swift", line: nil, severity: .high, reason: "see b.swift:12 - it breaks"))
    }

    @Test("REVIEW DONE has to be the last line")
    func doneLast() {
        #expect(ReviewReply("NO FINDINGS\n**REVIEW DONE.**\n\n").isComplete)
        #expect(!ReviewReply("NO FINDINGS\nREVIEW DONE\nWait, one more check.").isComplete)
        #expect(!ReviewReply("NO FINDINGS\nREVIEW DONE\n```\ncode\n```").isComplete)
        #expect(ReviewReply("REVIEW DONE\n- [low] a:1 — x\nREVIEW DONE").isComplete)
        #expect(ReviewReply("NO FINDINGS\nThat is all.\nREVIEW DONE").isComplete)
    }

    @Test("Indented lines continue the reason")
    func continuation() {
        let reply = ReviewReply("- [low] a:1 — first\n  second\n\n  unrelated\nREVIEW DONE")
        #expect(reply.findings.map(\.reason) == ["first second"])
        #expect(ReviewReply("- [low] a:1\n  below\nREVIEW DONE").findings.map(\.reason) == ["below"])
    }

    @Test("A finding-like line that cannot be read is kept")
    func unparsed() {
        let reply = ReviewReply("- [urgent] a:1 — x\n- [high] a.swift:1 forgot the separator: x\nREVIEW DONE")
        #expect(reply.findings.isEmpty)
        #expect(reply.unparsed.count == 2)
    }

    @Test("Code fences are ignored")
    func fences() {
        let reply = ReviewReply("```\n- [high] a:1 — x\nREVIEW DONE\n```\nNO FINDINGS")
        #expect(reply.findings.isEmpty)
        #expect(!reply.saidDone)
    }

    @Test("What counts as a complete reply")
    func completeness() {
        #expect(ReviewReply("NO FINDINGS\nREVIEW DONE").isComplete)
        #expect(ReviewReply("**No findings.**\n\n`review done`").isComplete)
        #expect(ReviewReply("- [low] a:1 — x\r\nREVIEW DONE\r\n").isComplete)
        #expect(!ReviewReply("REVIEW DONE").isComplete)
        #expect(!ReviewReply("NO FINDINGS").isComplete)
        #expect(!ReviewReply("- [low] a:1 — x").isComplete)
        #expect(!ReviewReply("- [low] a:1 — x\n- [huh] b — y\nREVIEW DONE").isComplete)
        #expect(!ReviewReply("").isComplete)
    }

    @Test("Findings come from every message, the markers only from the last")
    func messages() {
        let reply = ReviewReply(messages: ["- [low] a:1 — x\n- [huh] b — y", "NO FINDINGS\nREVIEW DONE", " \n"])
        #expect(reply.findings.map(\.file) == ["a"])
        #expect(reply.unparsed.count == 1)
        #expect(reply.saidDone && reply.saidNoFindings)
        #expect(ReviewReply(messages: ["- [low] a:1 — x", "REVIEW DONE"]).isComplete)
        #expect(!ReviewReply(messages: ["NO FINDINGS", "REVIEW DONE"]).isComplete)
        #expect(!ReviewReply(messages: ["- [low] a:1 — x\nREVIEW DONE", "One more check."]).isComplete)
    }

    @Test("Duplicates go, and the most severe come first")
    func sorting() {
        let low = ReviewFinding(file: "a", line: 1, severity: .low, reason: "l")
        let high = ReviewFinding(file: "b", line: nil, severity: .high, reason: "h")
        let other = ReviewFinding(file: "c", line: 2, severity: .high, reason: "o")
        #expect(ReviewFinding.sorted([low, high, low, other]) == [high, other, low])
    }

    @Test("JSON keys")
    func json() {
        var report = ReviewReport(reason: "incomplete")
        report.base = "main"
        report.findings = [.init(file: "a/b", line: nil, severity: .high, reason: "r")]
        report.incompleteParts = [2]
        report.acrossFilesIncomplete = true
        report.elapsedMs = 5
        #expect(report.encodedJSON() == #"{"across_files_incomplete":true,"base":"main","elapsed_ms":5,"#
            + #""files":0,"findings":[{"file":"a/b","reason":"r","severity":"high"}],"incomplete_parts":[2],"#
            + #""mode":"explore","parts":0,"reason":"incomplete","skipped":[],"targets":[],"unparsed":[]}"#)
        #expect(!report.succeeded)
    }

    @Test("Plain output only says there is nothing when the review completed")
    func plain() {
        #expect(ReviewReport(reason: "completed").plainOutput == "No findings.\n")
        #expect(ReviewReport(reason: "incomplete").plainOutput.isEmpty)
        #expect(ReviewReport(reason: "no_changes").plainOutput.isEmpty)
        var report = ReviewReport(reason: "incomplete")
        report.findings = [.init(file: "a", line: 3, severity: .low, reason: "x\u{1B}[2J")]
        #expect(report.plainOutput == "- [low] a:3 — x?[2J\n")
        report.parts = 2
        report.incompleteParts = [2]
        report.skipped = [.init(file: "i.png", reason: "binary")]
        #expect(report.notes.count == 2)
    }
}
