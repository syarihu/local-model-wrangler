import Foundation
import Testing
@testable import Utility

@Suite("PathScope Tests")
struct PathScopeTests {
    /// `root/inside` is the scope under test, `root/outside` is not part of it.
    private struct Fixture {
        let root: String
        var inside: String { root + "/inside" }
        var outside: String { root + "/outside" }

        init() throws {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("path_scope_\(UUID().uuidString)")
            let manager = FileManager.default
            try manager.createDirectory(at: dir.appendingPathComponent("inside"), withIntermediateDirectories: true)
            try manager.createDirectory(at: dir.appendingPathComponent("outside"), withIntermediateDirectories: true)
            root = try #require(PathScope.canonicalPath(dir.path))
            try "secret".write(toFile: root + "/outside/secret.txt", atomically: true, encoding: .utf8)
        }

        func link(_ name: String, to destination: String) throws {
            try FileManager.default.createSymbolicLink(atPath: name, withDestinationPath: destination)
        }

        func isInside(_ path: String) -> Bool {
            guard let canonical = PathScope.canonicalPath(path) else { return false }
            return PathScope.contains(root: inside, path: canonical)
        }

        func cleanup() {
            try? FileManager.default.removeItem(atPath: root)
        }
    }

    @Test("Symlinks that leave the scope are outside, whether they point at a file or a directory")
    func symlinksLeavingScope() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        try fixture.link(fixture.inside + "/file", to: fixture.outside + "/secret.txt")
        try fixture.link(fixture.inside + "/dir", to: "../outside")

        #expect(!fixture.isInside(fixture.inside + "/file"))
        #expect(!fixture.isInside(fixture.inside + "/dir/secret.txt"))
        #expect(!fixture.isInside(fixture.inside + "/dir/new.txt"))
        #expect(!fixture.isInside(fixture.inside + "/../outside/secret.txt"))
        #expect(fixture.isInside(fixture.inside + "/new/deeper.txt"))
    }

    @Test("A dangling symlink is judged by where it points")
    func danglingSymlink() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        try fixture.link(fixture.inside + "/out", to: fixture.outside + "/missing.txt")
        try fixture.link(fixture.inside + "/in", to: "missing.txt")

        #expect(!fixture.isInside(fixture.inside + "/out"))
        #expect(fixture.isInside(fixture.inside + "/in"))
    }

    @Test("A symlink loop resolves to nothing")
    func symlinkLoop() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        try fixture.link(fixture.inside + "/a", to: "b")
        try fixture.link(fixture.inside + "/b", to: "a")

        #expect(PathScope.canonicalPath(fixture.inside + "/a") == nil)
        #expect(PathScope.canonicalPath(fixture.inside + "/a/file") == nil)
    }

    @Test("A folder swapped for a symlink is no longer canonical")
    func swappedFolder() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        #expect(PathScope.isStillCanonical(fixture.inside))

        try FileManager.default.removeItem(atPath: fixture.inside)
        try fixture.link(fixture.inside, to: fixture.outside)
        #expect(!PathScope.isStillCanonical(fixture.inside))
    }

    @Test("Aliases of one directory canonicalise to the same path")
    func aliases() throws {
        #expect(PathScope.canonicalPath("/var/tmp") == PathScope.canonicalPath("/private/var/tmp"))

        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let upper = fixture.root + "/INSIDE"
        // Only a case-insensitive volume treats the two spellings as one folder.
        if FileManager.default.fileExists(atPath: upper) {
            #expect(PathScope.canonicalPath(upper) == fixture.inside)
        }
    }

    @Test("Containment compares whole components")
    func siblingPrefix() {
        #expect(PathScope.contains(root: "/a/b", path: "/a/b"))
        #expect(PathScope.contains(root: "/a/b", path: "/a/b/c"))
        #expect(!PathScope.contains(root: "/a/b", path: "/a/bc"))
        #expect(PathScope.contains(root: "/", path: "/a"))
    }

    @Test("NFC and NFD forms of a name are different paths")
    func unicodeForms() {
        let composed = "/a/\u{30AC}"
        let decomposed = "/a/\u{30AB}\u{3099}"
        // `String` calls these equal, which is why paths are compared by byte.
        #expect(composed == decomposed)
        #expect(!PathScope.isSame(composed, decomposed))
        #expect(!PathScope.contains(root: composed, path: decomposed))
        #expect(!PathScope.contains(root: composed, path: decomposed + "/file"))
        #expect(PathScope.contains(root: composed, path: composed + "/file"))
    }

    @Test("A name starting with a combining mark does not hide the separator before it")
    func combiningMarkAfterSeparator() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        try fixture.link(fixture.inside + "/out", to: fixture.outside)

        #expect(!fixture.isInside(fixture.inside + "/out/\u{301}new"))
    }

    @Test("Relative paths are rejected")
    func relativePath() {
        #expect(PathScope.canonicalPath("a/b") == nil)
        #expect(PathScope.canonicalPath("") == nil)
    }
}
