@testable import ChatCore
import Darwin
import Foundation
import Model
import Testing
import Utility

/// Target folders below one temporary directory.
private struct TempTree {
    let root: String

    init() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("instructions_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        root = try #require(PathScope.canonicalPath(dir.path))
    }

    func target(_ name: String = "repo") throws -> ExplorationTarget {
        try FileManager.default.createDirectory(atPath: root + "/" + name, withIntermediateDirectories: true)
        return ExplorationTarget(id: UUID(), name: name, path: root + "/" + name)
    }

    func write(_ content: String, to relative: String) throws {
        try Data(content.utf8).write(to: URL(fileURLWithPath: root + "/" + relative))
    }

    func link(_ relative: String, to destination: String) throws {
        try FileManager.default.createSymbolicLink(atPath: root + "/" + relative, withDestinationPath: destination)
    }

    func remove() {
        try? FileManager.default.removeItem(atPath: root)
    }
}

private func load(
    _ targets: [ExplorationTarget],
    budget: Int = ProjectInstructionsLoader.budget
) -> ProjectInstructions {
    ProjectInstructionsLoader.load(targets: targets, budget: budget)
}

@Suite("Project instructions")
struct ProjectInstructionsTests {
    @Test("Both files are read, CLAUDE.md first")
    func bothFiles() throws {
        let tree = try TempTree()
        defer { tree.remove() }
        let target = try tree.target()
        try tree.write("second\n", to: "repo/AGENTS.md")
        try tree.write("first\n", to: "repo/CLAUDE.md")

        let section = try #require(load([target]).promptSection(for: [target]))
        #expect(section.hasPrefix("PROJECT INSTRUCTIONS:\n"))
        #expect(section.hasSuffix(
            "--- repo/CLAUDE.md ---\nfirst\n--- repo/AGENTS.md ---\nsecond\n--- end of project instructions ---"
        ))
    }

    @Test("A single file", arguments: ProjectInstructionsLoader.fileNames)
    func oneFile(name: String) throws {
        let tree = try TempTree()
        defer { tree.remove() }
        let target = try tree.target()
        try tree.write("rules", to: "repo/" + name)

        let files = load([target]).entries[0].files
        #expect(files.map(\.names) == [[name]])
        #expect(files[0].content == "rules")
        #expect(files[0].note == nil)
    }

    @Test("Nothing to show", arguments: ["", " \n\n\t\n"])
    func emptyFile(content: String) throws {
        let tree = try TempTree()
        defer { tree.remove() }
        let target = try tree.target()
        try tree.write(content, to: "repo/CLAUDE.md")

        #expect(load([target]).promptSection(for: [target]) == nil)
    }

    @Test("A symlinked or copied AGENTS.md is shown once and stays covered", arguments: [true, false])
    func alias(isSymlink: Bool) throws {
        let tree = try TempTree()
        defer { tree.remove() }
        let target = try tree.target()
        try tree.write("rules\n", to: "repo/CLAUDE.md")
        if isSymlink {
            try tree.link("repo/AGENTS.md", to: "CLAUDE.md")
        } else {
            try tree.write("rules\n", to: "repo/AGENTS.md")
        }

        let instructions = load([target])
        #expect(instructions.entries[0].files.map(\.names) == [["CLAUDE.md", "AGENTS.md"]])
        #expect(instructions.covers(targetID: target.id, fileName: "AGENTS.md", endLine: 30))
    }

    @Test("A link out of the target is not read")
    func linkOutside() throws {
        let tree = try TempTree()
        defer { tree.remove() }
        let target = try tree.target()
        try tree.write("secret", to: "outside.md")
        try tree.link("repo/CLAUDE.md", to: "../outside.md")

        let instructions = load([target])
        let section = try #require(instructions.promptSection(for: [target]))
        #expect(!section.contains("secret"))
        #expect(section.contains("it links outside the target"))
        #expect(!instructions.covers(targetID: target.id, fileName: "CLAUDE.md", endLine: 1))
    }

    @Test("A symlinked target root is followed")
    func symlinkedRoot() throws {
        let tree = try TempTree()
        defer { tree.remove() }
        _ = try tree.target("real")
        try tree.write("rules", to: "real/CLAUDE.md")
        try tree.link("alias", to: "real")
        let target = ExplorationTarget(id: UUID(), name: "alias", path: tree.root + "/alias")

        #expect(load([target]).entries[0].files[0].content == "rules")
    }

    @Test("A FIFO or a directory is not read")
    func notRegular() throws {
        let tree = try TempTree()
        defer { tree.remove() }
        let target = try tree.target()
        #expect(mkfifo(tree.root + "/repo/CLAUDE.md", 0o600) == 0)
        _ = try tree.target("repo/AGENTS.md")

        let files = load([target]).entries[0].files
        #expect(files.count == 2)
        #expect(files.allSatisfy { $0.content == nil && $0.note?.contains("not a regular file") == true })
    }

    @Test("A file that is not UTF-8 is not read")
    func notUTF8() throws {
        let tree = try TempTree()
        defer { tree.remove() }
        let target = try tree.target()
        try Data([0x61, 0xFF, 0xFE, 0x0A]).write(to: URL(fileURLWithPath: target.path + "/CLAUDE.md"))

        let file = load([target]).entries[0].files[0]
        #expect(file.content == nil)
        #expect(file.note?.contains("it is not UTF-8") == true)
    }

    @Test("Cut at a line boundary with the next offset")
    func lineCut() throws {
        let tree = try TempTree()
        defer { tree.remove() }
        let target = try tree.target()
        try tree.write("aaaa\nbbbb\ncccc\n", to: "repo/CLAUDE.md")

        let instructions = load([target], budget: 12)
        let file = instructions.entries[0].files[0]
        #expect(file.content == "aaaa\nbbbb")
        #expect(file.note == "[Only lines 1-2 are shown (file size: 15 bytes). "
            + "To read on, call read_file with path \(target.path)/CLAUDE.md and offset 3.]")
        #expect(instructions.covers(targetID: target.id, fileName: "CLAUDE.md", endLine: 2))
        #expect(!instructions.covers(targetID: target.id, fileName: "CLAUDE.md", endLine: 3))
        #expect(!instructions.covers(targetID: target.id, fileName: "AGENTS.md", endLine: 1))
    }

    @Test("A line ending right at the budget is kept, and so is a file that only loses its last newline")
    func boundary() throws {
        let tree = try TempTree()
        defer { tree.remove() }
        let target = try tree.target()
        try tree.write("aaaa\nbbbb\ncccc\n", to: "repo/CLAUDE.md")

        #expect(load([target], budget: 9).entries[0].files[0].content == "aaaa\nbbbb")
        let whole = load([target], budget: 14).entries[0].files[0]
        #expect(whole.content == "aaaa\nbbbb\ncccc")
        #expect(whole.note == nil)
        #expect(whole.lastShownLine == .max)
    }

    @Test("A long first line is cut between characters")
    func longFirstLine() throws {
        let tree = try TempTree()
        defer { tree.remove() }
        let target = try tree.target()
        // Three bytes each.
        try tree.write(String(repeating: "\u{3042}", count: 10), to: "repo/CLAUDE.md")

        for budget in [7, 8] {
            let instructions = load([target], budget: budget)
            let file = instructions.entries[0].files[0]
            #expect(file.content == "\u{3042}\u{3042}")
            #expect(file.note?.contains("not the rest of that line") == true)
            #expect(file.note?.contains("offset 1.") == true)
            #expect(!instructions.covers(targetID: target.id, fileName: "CLAUDE.md", endLine: 1))
        }
    }

    @Test("A character split by the bounded read does not make the file non-UTF-8")
    func splitByRead() throws {
        let tree = try TempTree()
        defer { tree.remove() }
        let target = try tree.target()
        try tree.write("a\n" + String(repeating: "\u{3042}", count: 100), to: "repo/CLAUDE.md")

        #expect(load([target], budget: 5).entries[0].files[0].content == "a")
    }

    @Test("A file too large for read_file points to grep")
    func hugeFile() throws {
        let tree = try TempTree()
        defer { tree.remove() }
        let target = try tree.target()
        try tree.write(String(repeating: "line\n", count: 250_000), to: "repo/CLAUDE.md")

        let file = load([target]).entries[0].files[0]
        #expect((file.content?.utf8.count ?? 0) <= ProjectInstructionsLoader.budget)
        #expect(file.note?.contains("with grep") == true)
    }

    @Test("CLAUDE.md is served first, AGENTS.md gets the rest")
    func priority() throws {
        let tree = try TempTree()
        defer { tree.remove() }
        let target = try tree.target()
        try tree.write(String(repeating: "c\n", count: 20), to: "repo/CLAUDE.md")
        try tree.write("agents", to: "repo/AGENTS.md")

        #expect(load([target], budget: 46).entries[0].files[1].content == "agents")
        // At 20 the line cut leaves a byte, which must not show a piece of AGENTS.md.
        for budget in [19, 20] {
            let files = load([target], budget: budget).entries[0].files
            #expect((files[0].content?.utf8.count ?? 0) == 19)
            #expect(files[1].content == nil)
            #expect(files[1].note?.contains("budget ran out") == true)
        }
    }

    @Test("The budget is shared fairly, smallest first")
    func sharedBudget() throws {
        let tree = try TempTree()
        defer { tree.remove() }
        let large = try tree.target("large")
        let small = try tree.target("small")
        let other = try tree.target("other")
        try tree.write(String(repeating: "l\n", count: 100), to: "large/CLAUDE.md")
        try tree.write("ss\n", to: "small/CLAUDE.md")
        try tree.write(String(repeating: "o\n", count: 100), to: "other/CLAUDE.md")

        let sizes = load([large, small, other], budget: 103).entries.map { $0.files[0].content?.utf8.count }
        // 3 for the small one, then 50 each for the rest, cut to whole lines.
        #expect(sizes == [49, 2, 49])
    }

    @Test("Same content in a later target is not repeated")
    func sameContent() throws {
        let tree = try TempTree()
        defer { tree.remove() }
        let first = try tree.target("first")
        let second = try tree.target("second")
        let content = "aaaa\nbbbb\ncccc\n"
        try tree.write(content, to: "first/CLAUDE.md")
        try tree.write(content, to: "second/CLAUDE.md")

        let instructions = load([first, second], budget: 12)
        let section = try #require(instructions.promptSection(for: [first, second]))
        #expect(section.contains("--- second/CLAUDE.md: same content as first/CLAUDE.md above ---"))
        #expect(section.components(separatedBy: "aaaa").count == 2)
        // The copy costs nothing and covers what the original covers.
        #expect(instructions.entries[0].files[0].content == "aaaa\nbbbb")
        #expect(instructions.covers(targetID: second.id, fileName: "CLAUDE.md", endLine: 2))
        #expect(!instructions.covers(targetID: second.id, fileName: "CLAUDE.md", endLine: 3))

        // Without the first target the copy shows the content itself.
        let alone = try #require(instructions.promptSection(for: [second]))
        #expect(alone.contains("aaaa\nbbbb"))
        #expect(alone.contains("path \(second.path)/CLAUDE.md"))
        #expect(!alone.contains(first.path))
    }

    @Test("The prompt does not change when the files do")
    func snapshot() throws {
        let tree = try TempTree()
        defer { tree.remove() }
        let target = try tree.target()
        let empty = try tree.target("empty")
        try tree.write("before", to: "repo/CLAUDE.md")

        let instructions = load([target, empty])
        let section = instructions.promptSection(for: [target, empty])
        try tree.write("after", to: "repo/CLAUDE.md")
        try tree.write("new", to: "empty/CLAUDE.md")
        #expect(instructions.promptSection(for: [target, empty]) == section)
        tree.remove()
        #expect(instructions.promptSection(for: [target, empty]) == section)
        #expect(instructions.promptSection(for: [empty]) == nil)
    }
}
