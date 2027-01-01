@testable import AppState
import Foundation
import Model
import Testing
import Utility

/// Points the config directory into a temporary folder.
@MainActor
private final class StubSettings: AppSettingsProviding {
    var settings: AppSettings = .default
    let baseDirectoryURL: URL

    init(base: URL) {
        baseDirectoryURL = base
    }

    var configDirectoryURL: URL { baseDirectoryURL.appendingPathComponent("config") }
    var reposDirectoryURL: URL { baseDirectoryURL.appendingPathComponent("repos") }
    var modelsDirectoryURL: URL { baseDirectoryURL.appendingPathComponent("models") }
    var modelsConfigURL: URL { configDirectoryURL.appendingPathComponent("models.yaml") }
    var reposConfigURL: URL { configDirectoryURL.appendingPathComponent("repos.yaml") }
    var explorationTargetsConfigURL: URL { configDirectoryURL.appendingPathComponent("exploration_targets.yaml") }
    var externalMCPConfigURL: URL { configDirectoryURL.appendingPathComponent("external_mcp.yaml") }
    func ensureDirectoryStructure() {}
    func save() -> Bool { true }
}

/// A temporary home directory; nothing here touches the real one.
private struct TempHome {
    let root: String
    var home: String { root + "/home" }

    init() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("trust_\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: dir.appendingPathComponent("home"),
            withIntermediateDirectories: true
        )
        root = try #require(PathScope.canonicalPath(dir.path))
    }

    @discardableResult
    func directory(_ relative: String) throws -> String {
        let path = home + "/" + relative
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    /// A `.git` directory that passes for a repository.
    func repository(at relative: String) throws {
        try directory(relative + "/.git")
        try write("ref: refs/heads/main\n", to: home + "/" + relative + "/.git/HEAD")
    }

    func write(_ content: String, to path: String) throws {
        try content.write(toFile: path, atomically: true, encoding: .utf8)
    }

    func link(_ name: String, to destination: String) throws {
        try FileManager.default.createSymbolicLink(atPath: name, withDestinationPath: destination)
    }

    func cleanup() {
        try? FileManager.default.removeItem(atPath: root)
    }
}

@Suite("Folder trust store")
@MainActor
struct FolderTrustServiceTests {
    private func makeService(_ temp: TempHome) -> FolderTrustService {
        FolderTrustService(settingsProvider: StubSettings(base: URL(fileURLWithPath: temp.root + "/base")))
    }

    private func configFile(_ temp: TempHome) throws -> String {
        try FileManager.default.createDirectory(atPath: temp.root + "/base/config", withIntermediateDirectories: true)
        return temp.root + "/base/config/trusted_folders.yaml"
    }

    @Test("The nearest recorded ancestor decides")
    func nearestDecision() throws {
        let temp = try TempHome()
        defer { temp.cleanup() }
        let parent = try temp.directory("work")
        let child = try temp.directory("work/app")
        let deep = try temp.directory("work/app/src")
        let sibling = try temp.directory("work-old")
        let service = makeService(temp)

        #expect(service.decision(for: parent) == .undecided)
        #expect(service.record(path: parent, trusted: true))
        #expect(service.decision(for: deep) == .trusted)
        #expect(service.decision(for: sibling) == .undecided)

        #expect(service.record(path: child, trusted: false))
        #expect(service.decision(for: child) == .declined)
        #expect(service.decision(for: deep) == .undecided)
        #expect(service.decision(for: parent) == .trusted)

        #expect(service.record(path: child, trusted: true))
        #expect(makeService(temp).decision(for: deep) == .trusted)
    }

    @Test("Hand edits apply without a restart")
    func handEdit() throws {
        let temp = try TempHome()
        defer { temp.cleanup() }
        let folder = try temp.directory("app")
        let service = makeService(temp)
        #expect(service.record(path: folder, trusted: true))

        try temp.write("folders: []\n", to: configFile(temp))
        #expect(service.decision(for: folder) == .undecided)
        try temp.write("", to: configFile(temp))
        #expect(service.decision(for: folder) == .undecided)
    }

    @Test("A corrupt file or an unknown value trusts nothing and is left alone", arguments: [
        "folders: [",
        "folders:\n- path: FOLDER\n  trusted: true\n- path: /other\n  trusted: sometimes\n"
    ])
    func corruptFile(template: String) throws {
        let temp = try TempHome()
        defer { temp.cleanup() }
        let folder = try temp.directory("app")
        let content = template.replacingOccurrences(of: "FOLDER", with: folder)
        let file = try configFile(temp)
        try temp.write(content, to: file)
        let service = makeService(temp)

        #expect(service.decision(for: folder) == .undecided)
        #expect(!service.record(path: folder, trusted: true))
        #expect(try String(contentsOfFile: file, encoding: .utf8) == content)
    }

    @Test("A looping or dangling config symlink is not overwritten", arguments: ["trusted_folders.yaml", "missing"])
    func brokenLink(destination: String) throws {
        let temp = try TempHome()
        defer { temp.cleanup() }
        let folder = try temp.directory("app")
        let file = try configFile(temp)
        try temp.link(file, to: destination)
        let service = makeService(temp)

        #expect(service.decision(for: folder) == .undecided)
        #expect(!service.record(path: folder, trusted: true))
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: file) == destination)
    }

    @Test("A folder that cannot be resolved is neither trusted nor recorded")
    func loopingFolder() throws {
        let temp = try TempHome()
        defer { temp.cleanup() }
        try temp.link(temp.home + "/loop", to: "loop")
        let service = makeService(temp)

        #expect(!service.record(path: temp.home + "/loop", trusted: true))
        #expect(service.decision(for: temp.home + "/loop") == .undecided)
    }

    @Test("Saving keeps entries that cannot be resolved right now")
    func unresolvableEntrySurvives() throws {
        let temp = try TempHome()
        defer { temp.cleanup() }
        let parent = try temp.directory("work")
        let other = try temp.directory("other")
        let loop = parent + "/loop"
        try temp.link(loop, to: "loop")
        try temp.write("folders:\n- path: \(loop)\n  trusted: false\n", to: configFile(temp))
        let service = makeService(temp)

        #expect(service.record(path: parent, trusted: true))
        #expect(service.record(path: other, trusted: true))
        #expect(try String(contentsOfFile: configFile(temp), encoding: .utf8).contains(loop))

        // Once the entry resolves again its refusal still applies.
        try FileManager.default.removeItem(atPath: loop)
        try temp.directory("work/loop")
        #expect(service.decision(for: loop) == .declined)
    }

    @Test("Symlinked spellings of a folder share one answer")
    func symlinkedSpelling() throws {
        let temp = try TempHome()
        defer { temp.cleanup() }
        let folder = try temp.directory("app")
        try temp.link(temp.root + "/alias", to: folder)
        let service = makeService(temp)

        #expect(service.record(path: temp.root + "/alias", trusted: true))
        #expect(service.decision(for: folder) == .trusted)
    }
}

@Suite("Session folder resolver")
struct SessionFolderResolverTests {
    private func resolve(_ cwd: String, _ temp: TempHome, _ registered: [ExplorationTarget] = []) -> SessionFolder? {
        SessionFolderResolver.resolve(cwd: cwd, home: temp.home, registered: registered)
    }

    private func target(_ path: String) -> ExplorationTarget {
        ExplorationTarget(id: UUID(), name: "target", path: path)
    }

    @Test("The git root is used, otherwise the folder itself")
    func gitRoot() throws {
        let temp = try TempHome()
        defer { temp.cleanup() }
        let repo = try temp.directory("repo")
        try temp.repository(at: "repo")
        let sources = try temp.directory("repo/src")
        let plain = try temp.directory("notes")

        #expect(resolve(sources, temp) == .folder(repo))
        #expect(resolve(plain, temp) == .folder(plain))
        #expect(resolve(temp.home + "/loop", temp) == .folder(temp.home + "/loop"))
        try temp.link(temp.home + "/loop", to: "loop")
        #expect(resolve(temp.home + "/loop", temp) == nil)
    }

    @Test("Home, its ancestors and / are too broad, even through a symlink or another case")
    func tooBroad() throws {
        let temp = try TempHome()
        defer { temp.cleanup() }
        try temp.link(temp.root + "/alias", to: temp.home)

        for path in [temp.home, temp.root, "/", temp.root + "/alias"] {
            #expect(resolve(path, temp) == .tooBroad, "\(path)")
        }
        if FileManager.default.fileExists(atPath: temp.root + "/HOME") {
            #expect(resolve(temp.root + "/HOME", temp) == .tooBroad)
        }
        // A symlinked home is still the same directory.
        #expect(SessionFolderResolver.resolve(cwd: temp.home, home: temp.root + "/alias", registered: []) == .tooBroad)
    }

    @Test("A .git that git would not take is passed over", arguments: ["file", "empty directory"])
    func bogusGitEntry(kind: String) throws {
        let temp = try TempHome()
        defer { temp.cleanup() }
        let repo = try temp.directory("repo")
        let bogus = try temp.directory("repo/bogus")
        let child = try temp.directory("repo/bogus/child")
        if kind == "file" {
            try temp.write("not a pointer", to: bogus + "/.git")
        } else {
            try temp.directory("repo/bogus/.git")
        }

        #expect(resolve(child, temp) == .folder(child))
        try temp.repository(at: "repo")
        #expect(resolve(child, temp) == .folder(repo))
    }

    @Test("A repository in the home directory does not claim the folders below it")
    func dotfilesRepository() throws {
        let temp = try TempHome()
        defer { temp.cleanup() }
        try temp.directory(".git")
        try temp.write("ref: refs/heads/main\n", to: temp.home + "/.git/HEAD")
        let folder = try temp.directory("projects/app")

        #expect(resolve(folder, temp) == .folder(folder))
    }

    @Test("The deepest registered target wins, also when registered through a symlink")
    func registeredTargets() throws {
        let temp = try TempHome()
        defer { temp.cleanup() }
        let repo = try temp.directory("repo")
        let nested = try temp.directory("repo/tools")
        try temp.repository(at: "repo/tools")
        let sibling = try temp.directory("repo-old")
        try temp.link(temp.root + "/alias", to: repo)
        let parent = target(temp.root + "/alias")
        let child = target(nested)

        #expect(resolve(nested, temp, [parent, child]) == .registered(child))
        // A nested repository keeps resolving to the registered parent.
        #expect(resolve(nested, temp, [parent]) == .registered(parent))
        #expect(resolve(sibling, temp, [parent]) == .folder(sibling))
        // A registered home directory is used as before.
        #expect(resolve(temp.home, temp, [target(temp.home)]) != .tooBroad)
    }

    @Test("Only an unregistered git worktree asks for a registrar scan")
    func worktreeDetection() throws {
        let temp = try TempHome()
        defer { temp.cleanup() }
        let worktree = try temp.directory("repo-feature")
        try temp.write("gitdir: \(temp.home)/repo/.git/worktrees/feature\n", to: worktree + "/.git")
        let submodule = try temp.directory("repo/vendor")
        try temp.write("gitdir: ../.git/modules/vendor\n", to: submodule + "/.git")

        func needsScan(_ cwd: String, _ registered: [ExplorationTarget]) -> Bool {
            SessionFolderResolver.isInUnregisteredWorktree(cwd: cwd, home: temp.home, registered: registered)
        }
        #expect(needsScan(worktree, []))
        #expect(!needsScan(worktree, [target(worktree)]))
        #expect(!needsScan(submodule, []))
        #expect(resolve(worktree, temp) == .folder(worktree))
        #expect(resolve(submodule, temp) == .folder(submodule))
    }
}

@Suite("Untrusted .git entries")
struct GitEntryTests {
    @Test("A .git that is not a small regular file neither blocks nor counts as a worktree", arguments: [
        "fifo", "huge", "link"
    ])
    func hostileEntry(kind: String) throws {
        let temp = try TempHome()
        defer { temp.cleanup() }
        let folder = try temp.directory("app")
        let pointer = "gitdir: /repo/.git/worktrees/x"
        switch kind {
        case "fifo":
            try #require(mkfifo(folder + "/.git", 0o600) == 0)
        case "huge":
            try temp.write(pointer + String(repeating: "/x", count: 1_000_000), to: folder + "/.git")
        default:
            try temp.write(pointer, to: temp.home + "/pointer")
            try temp.link(folder + "/.git", to: temp.home + "/pointer")
        }

        #expect(!SessionFolderResolver.isInUnregisteredWorktree(cwd: folder, home: temp.home, registered: []))
        #expect(SessionFolderResolver.resolve(cwd: folder, home: temp.home, registered: []) == .folder(folder))
    }
}

@Suite("Folder trust policy")
struct FolderTrustPolicyTests {
    private func outcome(
        _ trust: TrustRequest?,
        _ decision: FolderTrustDecision,
        mode: SessionMode? = nil,
        default defaultMode: SessionMode = .edit
    ) -> FolderPolicyOutcome {
        FolderTrustPolicy.outcome(trust: trust, decision: decision, explicitMode: mode, defaultMode: defaultMode)
    }

    @Test("A trusted folder is used by every client that knows about trust")
    func trusted() {
        for trust in TrustRequest.allCases {
            #expect(outcome(trust, .trusted, mode: .command) == .useFolder(grant: .full, record: false, mode: .command))
        }
    }

    @Test("Older clients get a plain chat")
    func olderClient() {
        for decision in [FolderTrustDecision.trusted, .declined, .undecided] {
            #expect(outcome(nil, decision) == .noTarget(note: nil, grant: nil, mode: nil))
        }
    }

    @Test("Interactive and --trust requests")
    func interactive() {
        #expect(outcome(.ask, .undecided) == .ask)
        #expect(outcome(.ask, .declined) == .noTarget(note: .declined, grant: nil, mode: nil))
        for decision in [FolderTrustDecision.declined, .undecided] {
            #expect(outcome(.allow, decision) == .useFolder(grant: .full, record: true, mode: nil))
            #expect(outcome(.allowOnce, decision) == .useFolder(grant: .full, record: false, mode: nil))
        }
    }

    @Test("Non-interactive without --trust never goes beyond explore", arguments: [
        FolderTrustDecision.declined, .undecided
    ])
    func exploreOnly(decision: FolderTrustDecision) {
        for mode in [SessionMode.edit, .command, .autoCommand] {
            #expect(outcome(.exploreOnly, decision, mode: mode) == .reject)
        }
        func granted(_ mode: SessionMode?) -> FolderPolicyOutcome {
            decision == .declined
                ? .noTarget(note: .declined, grant: .exploreOnly, mode: mode)
                : .useFolder(grant: .exploreOnly, record: false, mode: mode)
        }
        #expect(outcome(.exploreOnly, decision, default: .command) == granted(.explore))
        #expect(outcome(.exploreOnly, decision, default: .explore) == granted(nil))
        #expect(outcome(.exploreOnly, decision, mode: .explore) == granted(.explore))
    }

    @Test("Only a run that cannot ask keeps a mode limit after a saved refusal")
    func declinedGrant() {
        #expect(outcome(.exploreOnly, .declined, default: .explore)
            == .noTarget(note: .declined, grant: .exploreOnly, mode: nil))
        #expect(outcome(.ask, .declined, mode: .command)
            == .noTarget(note: .declined, grant: nil, mode: .command))
    }

    @Test("An unresolvable folder keeps a run that cannot ask read-only")
    func unresolvedFolder() {
        func unresolved(_ trust: TrustRequest?, mode: SessionMode? = nil) -> FolderPolicyOutcome {
            FolderTrustPolicy.unresolvedFolder(trust: trust, explicitMode: mode, defaultMode: .command)
        }
        for mode in [SessionMode.edit, .command, .autoCommand] {
            #expect(unresolved(.exploreOnly, mode: mode) == .reject)
        }
        #expect(unresolved(.exploreOnly) == .noTarget(note: nil, grant: .exploreOnly, mode: .explore))
        #expect(unresolved(.exploreOnly, mode: .explore) == .noTarget(note: nil, grant: .exploreOnly, mode: .explore))
        for trust in [TrustRequest.ask, .allow, .allowOnce, nil] {
            #expect(unresolved(trust, mode: .command) == .noTarget(note: nil, grant: nil, mode: .command))
        }
    }

    @Test("Unknown trust values do not parse")
    func unknownValue() {
        for raw in ["", "yes", "always", "ALLOW", "allow-once"] {
            #expect(TrustRequest(rawValue: raw) == nil)
        }
    }
}

@Suite("Folder target on a session")
@MainActor
struct FolderTargetSessionTests {
    @Test("Round trips through the model")
    func roundTrip() throws {
        let folder = ExplorationTarget(id: UUID(), name: "app", path: "/tmp/app")
        let session = AppState.ChatSession(title: "t", folderTarget: folder)

        let data = try JSONEncoder().encode(session.toModel())
        let decoded = try JSONDecoder().decode(Model.ChatSession.self, from: data)
        #expect(AppState.ChatSession(model: decoded).folderTarget == folder)
    }

    @Test("A session encoded without one still decodes")
    func legacyDecode() throws {
        let data = try JSONEncoder().encode(Model.ChatSession(title: "t"))
        #expect(String(bytes: data, encoding: .utf8)?.contains("folderTarget") == false)
        #expect(try JSONDecoder().decode(Model.ChatSession.self, from: data).folderTarget == nil)
    }
}
