import Foundation
@testable import lmw
import Testing

@Suite("Review diff")
struct ReviewDiffTests {
    private func parse(_ lines: [String], ending: String = "\n") -> [ReviewFile] {
        ReviewDiff.parse(Data((lines.joined(separator: ending) + ending).utf8))
    }

    private func modified(_ path: String, _ hunk: [String]) -> [String] {
        ["diff --git a/\(path) b/\(path)", "index 1..2 100644", "--- a/\(path)", "+++ b/\(path)"] + hunk
    }

    @Test("Lines carry their number in the new file")
    func rendering() {
        let files = parse(modified("a.swift", ["@@ -41,3 +41,3 @@ func f()", " one", "-two", "+three", " four"]))
        #expect(files.count == 1)
        #expect(files[0].additions == 1)
        #expect(files[0].deletions == 1)
        #expect(files[0].hunks[0].lines == ["   41   one", "      - two", "   42 + three", "   43   four"])
    }

    @Test("CRLF content is split into lines")
    func crlf() {
        let lines = modified("a.txt", ["@@ -1,2 +1,2 @@", " a\r", "-b\r", "+c\r"])
        let files = parse(lines)
        #expect(files[0].hunks[0].lines == ["    1   a", "      - b", "    2 + c"])
    }

    @Test("Content that looks like a header stays content")
    func headerLikeContent() {
        let files = parse(modified("a.md", [
            "@@ -1,2 +1,3 @@", "--- x", "+++ x", "+diff --git a/b b/b", " @@ -1 +1 @@"
        ]) + modified("b.md", ["@@ -1 +1 @@", "-a", "+b"]))
        #expect(files.map(\.path) == ["a.md", "b.md"])
        #expect(files[0].additions == 2)
        #expect(files[0].deletions == 1)
        #expect(files[1].hunks[0].lines == ["      - a", "    1 + b"])
    }

    @Test("Missing newline at the end of the file")
    func noNewline() {
        let marker = "\\ No newline at end of file"
        let files = parse(modified("a", ["@@ -1 +1 @@", "-a", marker, "+b", marker]))
        #expect(files[0].hunks[0].lines == ["      - a", marker, "    1 + b", marker])
    }

    @Test("Quoted paths and paths with spaces")
    func paths() {
        #expect(ReviewDiff.unquote(#""a/we\"ird\t\303\251""#) == "a/we\"ird\té")
        let files = parse([
            #"diff --git "a/q\"uote" "b/q\"uote""#, "--- \"a/q\\\"uote\"", "+++ \"b/q\\\"uote\"",
            "@@ -1 +1 @@", "-a", "+b",
            "diff --git a/with space.txt b/with space.txt", "--- a/with space.txt\t", "+++ b/with space.txt\t",
            "@@ -1 +1 @@", "-a", "+b",
            "diff --git a/empty file b/empty file", "new file mode 100644", "index 0000000..e69de29"
        ])
        #expect(files.map(\.path) == ["q\"uote", "with space.txt", "empty file"])
        #expect(files[2].status == .added)
    }

    @Test("Renames, deletions, modes, binaries and type changes")
    func statuses() {
        let files = parse([
            "diff --git a/old name b/new name", "similarity index 100%", "rename from old name", "rename to new name",
            "diff --git a/gone b/gone", "deleted file mode 100644", "--- a/gone", "+++ /dev/null",
            "@@ -1,2 +0,0 @@", "-a", "-b",
            "diff --git a/run.sh b/run.sh", "old mode 100644", "new mode 100755",
            "diff --git a/i.png b/i.png", "new file mode 100644", "Binary files /dev/null and b/i.png differ",
            "diff --git a/link b/link", "deleted file mode 100644", "--- a/link", "+++ /dev/null",
            "@@ -1 +0,0 @@", "-text",
            "diff --git a/link b/link", "new file mode 120000", "--- /dev/null", "+++ b/link",
            "@@ -0,0 +1 @@", "+target", "\\ No newline at end of file",
            "diff --git a/src b/copy", "similarity index 100%", "copy from src", "copy to copy"
        ])
        #expect(files.map(\.path) == ["new name", "gone", "run.sh", "i.png", "link", "copy"])
        #expect(files.map(\.status) == [.renamed, .deleted, .modeChanged, .added, .typeChanged, .copied])
        #expect(files[0].oldPath == "old name")
        #expect(files[1].deletions == 2)
        #expect(files[3].isBinary)
    }

    @Test("A mode change is named, with or without edits")
    func modes() {
        let files = parse([
            "diff --git a/run.sh b/run.sh", "old mode 100644", "new mode 100755",
            "diff --git a/x.sh b/x.sh", "old mode 100755", "new mode 100644", "index 1..2", "--- a/x.sh",
            "+++ b/x.sh", "@@ -1 +1 @@", "-a", "+b"
        ])
        #expect(files.map(ReviewSplitter.heading) == [
            "### run.sh (mode changed, mode 100644 -> 100755)", "### x.sh (modified, mode 100755 -> 100644)"
        ])
    }

    @Test("An octal escape is three digits")
    func octal() {
        #expect(ReviewDiff.unquote(#""\0012""#) == "\u{1}2")
        #expect(ReviewDiff.unquote(#""\1012""#) == "A2")
        #expect(ReviewDiff.unquote(#""\12""#) == "12")
    }

    @Test("Binary and lock files are skipped")
    func filtering() {
        let (files, skipped) = ReviewDiff.filter([
            ReviewFile(path: "a.swift"), ReviewFile(path: "Sub/Package.resolved"),
            ReviewFile(path: "i.png", isBinary: true)
        ])
        #expect(files.map(\.path) == ["a.swift"])
        #expect(skipped == [
            .init(file: "Sub/Package.resolved", reason: "lock file"), .init(file: "i.png", reason: "binary")
        ])
    }

    @Test("A long line is cut")
    func longLine() {
        let line = ReviewDiff.render(number: 1, sign: "+", code: String(repeating: "x", count: 600))
        #expect(line.hasSuffix(ReviewDiff.cutMarker))
        #expect(line.count == 8 + ReviewDiff.maxLineCharacters + ReviewDiff.cutMarker.count)
    }

    // MARK: - Splitting

    private func file(_ path: String, hunks: Int, lines: Int) -> ReviewFile {
        ReviewFile(path: path, hunks: (0 ..< hunks).map { hunk in
            .init(header: "@@ h\(hunk) @@", lines: (0 ..< lines).map { "\(path)-\(hunk)-\($0)-é" })
        })
    }

    @Test("Parts stay within the limit and lose no line", arguments: [120, 200, 333, 1000, 100_000])
    func split(limit: Int) {
        let files = [file("a", hunks: 1, lines: 2), file("b", hunks: 3, lines: 30), file("c", hunks: 2, lines: 1)]
        let parts = ReviewSplitter.split(files, limit: limit)
        #expect(parts.allSatisfy { $0.utf8.count <= limit })
        let content = parts.flatMap { $0.split(separator: "\n") }.filter { $0.hasSuffix("-é") }.map(String.init)
        #expect(content == files.flatMap { $0.hunks.flatMap(\.lines) })
        // A part that continues a file names it again.
        #expect(parts.allSatisfy { $0.hasPrefix("### ") })
    }

    @Test("Small files share a part, in order")
    func packing() {
        let parts = ReviewSplitter.split([file("a", hunks: 1, lines: 1), file("b", hunks: 1, lines: 1)], limit: 16384)
        #expect(parts.count == 1)
        #expect(parts[0].hasPrefix("### a (modified)\n@@ h0 @@\na-0-0-é\n### b"))
    }

    @Test("A line or header longer than the limit is cut to fit")
    func oversized() {
        let long = ReviewFile(
            path: String(repeating: "p", count: 400),
            hunks: [.init(header: String(repeating: "h", count: 400), lines: [String(repeating: "é", count: 400)])]
        )
        let parts = ReviewSplitter.split([long], limit: 200)
        #expect(parts.count == 1)
        #expect(parts[0].utf8.count <= 200)
    }

    @Test("Deleted files are only named")
    func deleted() {
        var gone = file("gone", hunks: 1, lines: 3)
        gone.status = .deleted
        gone.deletions = 3
        #expect(ReviewSplitter.split([gone], limit: 1000) == ["### gone (deleted, 3 lines removed)\n"])
    }
}
