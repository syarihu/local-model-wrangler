import Foundation
@testable import IndexDomain
import Model
import ServerManagement
import Storage
import Testing
import Utility

@Suite("IndexDomain Tests")
struct IndexDomainTests {
    // MARK: - FSEventsWatcher Tests

    @Test("FSEventsWatcher initialization and lifecycle")
    func fSEventsWatcherLifecycle() {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: tempDir)
        }

        let eventsReceived = Locked(false)
        let watcher = FSEventsWatcher(path: tempDir.path, latency: 0.1) { urls in
            if !urls.isEmpty {
                eventsReceived.set(true)
            }
        }

        watcher.start()
        // Calling start again should be a no-op
        watcher.start()
        watcher.stop()
        // Calling stop again should be a no-op
        watcher.stop()

        #expect(!eventsReceived.value)
    }

    // MARK: - GlobalContextIndexService Tests

    @Test("Excluded chunks make room for others and global chunks stay")
    func globalContextExclusion() {
        func chunk(_ scope: ContextScope, _ label: String, score: Float) -> ContextChunk {
            ContextChunk(
                id: UUID(),
                scope: scope,
                sourceLabel: label,
                sourcePath: "/" + label,
                startLine: 1,
                endLine: 30,
                content: label,
                vector: [score, (1 - score * score).squareRoot()]
            )
        }
        let target = UUID()
        let chunks = [
            chunk(.project(target), "shown", score: 0.99),
            chunk(.project(target), "rest", score: 0.8),
            chunk(.global, "global", score: 0.9),
            chunk(.project(UUID()), "elsewhere", score: 1)
        ]

        let candidates = GlobalContextIndexService.candidates(chunks, allowedTargetIDs: [target]) {
            $0.sourceLabel == "shown"
        }
        let results = GlobalContextIndexService.rank(candidates, queryVector: [1, 0], topK: 2, threshold: 0.5)
        #expect(results.map(\.sourceLabel) == ["global", "rest"])
    }

    // MARK: - SemanticIndexService Tests

    @Test("SemanticIndexService extension and directory filters")
    func semanticIndexFilters() {
        #expect(SemanticIndexService.allowedExtensions.contains("swift"))
        #expect(SemanticIndexService.allowedExtensions.contains("py"))
        #expect(SemanticIndexService.allowedExtensions.contains("rs"))
        #expect(SemanticIndexService.allowedExtensions.contains("json"))
        #expect(!SemanticIndexService.allowedExtensions.contains("png"))
        #expect(!SemanticIndexService.allowedExtensions.contains("exe"))

        #expect(SemanticIndexService.ignoredDirectoryNames.contains("node_modules"))
        #expect(SemanticIndexService.ignoredDirectoryNames.contains("DerivedData"))
        #expect(SemanticIndexService.ignoredDirectoryNames.contains(".gradle"))
    }

    @Test("SemanticIndexService SHA256 hashing")
    func semanticIndexSHA256() {
        let hash1 = SemanticIndexService.sha256("hello world")
        let hash2 = SemanticIndexService.sha256("hello world")
        let hash3 = SemanticIndexService.sha256("different text")

        #expect(hash1 == hash2)
        #expect(hash1 != hash3)
        #expect(hash1 == "b94d27b9934d3e08a52e52d7da7dabfac484efe37a5380ee9088f7ace2efcde9")
    }

    @Test("IndexedChunk serialization and decoding compatibility")
    func indexedChunkCoding() throws {
        let chunkID = UUID()
        let targetID = UUID()
        let chunk = IndexedChunk(
            id: chunkID,
            targetID: targetID,
            relativePath: "Sources/Main.swift",
            absolutePath: "/path/to/Sources/Main.swift",
            startLine: 1,
            endLine: 50,
            content: "func main() {}",
            vector: [0.1, 0.2, 0.3],
            contentHash: "hash123",
            fileMtime: 123_456_789.0
        )

        let data = try JSONEncoder().encode(chunk)
        let decoded = try JSONDecoder().decode(IndexedChunk.self, from: data)

        #expect(decoded.id == chunkID)
        #expect(decoded.targetID == targetID)
        #expect(decoded.relativePath == "Sources/Main.swift")
        #expect(decoded.startLine == 1)
        #expect(decoded.endLine == 50)
        #expect(decoded.content == "func main() {}")
        #expect(decoded.vector == [0.1, 0.2, 0.3])
        #expect(decoded.contentHash == "hash123")
        #expect(decoded.fileMtime == 123_456_789.0)
    }

    @Test("SearchResult initialization")
    func searchResult() {
        let result = SearchResult(
            score: 0.95,
            relativePath: "foo/bar.swift",
            absolutePath: "/repo/foo/bar.swift",
            startLine: 10,
            endLine: 20,
            content: "struct Bar {}"
        )
        #expect(result.score == 0.95)
        #expect(result.relativePath == "foo/bar.swift")
        #expect(result.startLine == 10)
        #expect(result.endLine == 20)
        #expect(result.content == "struct Bar {}")
    }

    @Test("Fallback file walk skips ignored directories")
    func fallbackFileWalk() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: tempDir)
        }

        let validFile = tempDir.appendingPathComponent("Test.swift")
        try "print(1)".write(to: validFile, atomically: true, encoding: .utf8)

        let ignoredDir = tempDir.appendingPathComponent("node_modules")
        try FileManager.default.createDirectory(at: ignoredDir, withIntermediateDirectories: true)
        let ignoredFile = ignoredDir.appendingPathComponent("index.js")
        try "console.log(1)".write(to: ignoredFile, atomically: true, encoding: .utf8)

        let nonAllowedFile = tempDir.appendingPathComponent("image.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: nonAllowedFile)

        let collected = SemanticIndexService.fallbackFileWalkNonIsolated(under: tempDir)
        let collectedPaths = Set(collected.map(\.lastPathComponent))

        #expect(collectedPaths.contains("Test.swift"))
        #expect(!collectedPaths.contains("index.js"))
        #expect(!collectedPaths.contains("image.png"))
    }

    @Test("SemanticIndexError descriptions")
    func semanticIndexErrors() {
        let loadErr = SemanticIndexError.loadFailed("permission denied")
        #expect(loadErr.errorDescription == "Failed to load index: permission denied")

        let saveErr = SemanticIndexError.saveFailed("disk full")
        #expect(saveErr.errorDescription == "Failed to save index: disk full")

        let benchErr = SemanticIndexError.benchRunning
        #expect(benchErr.errorDescription == "Cannot start indexing while benchmark is running")

        let serverErr = SemanticIndexError.serverNotRunning
        #expect(serverErr.errorDescription == "Semantic search server is not running")

        let parseErr = SemanticIndexError.embeddingsParseFailed
        #expect(parseErr.errorDescription == "Failed to parse the embeddings response")

        let httpErr = SemanticIndexError.httpError(500)
        #expect(httpErr.errorDescription == "HTTP 500")

        let serverErrMsg = SemanticIndexError.serverError(statusCode: 500, message: " (chars=10): context size")
        #expect(serverErrMsg.errorDescription == "HTTP 500 (chars=10): context size")
    }

    // MARK: - GlobalContextIndexService Tests

    @Test("GlobalContextIndexService supported filenames and scope ID")
    func globalContextConstants() {
        #expect(GlobalContextIndexService.supportedFileNames.contains("CLAUDE.md"))
        #expect(GlobalContextIndexService.supportedFileNames.contains("AGENTS.md"))
        #expect(GlobalContextIndexService.globalScopeID == UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
    }

    @Test("ContextScope serialization and equality")
    func contextScopeCoding() throws {
        let globalScope = ContextScope.global
        let data1 = try JSONEncoder().encode(globalScope)
        let decoded1 = try JSONDecoder().decode(ContextScope.self, from: data1)
        #expect(decoded1 == .global)

        let projUUID = UUID()
        let projectScope = ContextScope.project(projUUID)
        let data2 = try JSONEncoder().encode(projectScope)
        let decoded2 = try JSONDecoder().decode(ContextScope.self, from: data2)
        #expect(decoded2 == .project(projUUID))
        #expect(decoded1 != decoded2)
    }

    @Test("GlobalContextResult initialization")
    func globalContextResult() {
        let result = GlobalContextResult(
            score: 0.88,
            scope: .global,
            sourceLabel: "CLAUDE.md",
            startLine: 1,
            endLine: 30,
            content: "# Instructions"
        )
        #expect(result.score == 0.88)
        #expect(result.scope == .global)
        #expect(result.sourceLabel == "CLAUDE.md")
        #expect(result.startLine == 1)
        #expect(result.endLine == 30)
        #expect(result.content == "# Instructions")
    }

    @Test("GlobalContextIndexError descriptions")
    func globalContextErrors() {
        let loadErr = GlobalContextIndexError.loadFailed("corrupt")
        #expect(loadErr.errorDescription == "Failed to load global context index: corrupt")

        let saveErr = GlobalContextIndexError.saveFailed("readonly")
        #expect(saveErr.errorDescription == "Failed to save global context index: readonly")

        let serverErr = GlobalContextIndexError.serverNotRunning
        #expect(serverErr.errorDescription == "Semantic search server is not running")

        let parseErr = GlobalContextIndexError.embeddingsParseFailed
        #expect(parseErr.errorDescription == "Failed to parse the embeddings response")

        let httpErr = GlobalContextIndexError.httpError(404)
        #expect(httpErr.errorDescription == "HTTP 404")
    }

    // MARK: - IndexJanitorService Tests

    @Test("IndexJanitorService dependency injection and initial state")
    @MainActor
    func indexJanitorServiceDI() {
        let dummyTarget = ExplorationTarget(
            id: UUID(),
            name: "TestProject",
            path: "/tmp/test"
        )

        var streamingCheckCalled = false
        var benchCheckCalled = false

        let janitor = IndexJanitorService(
            targetsProvider: { [dummyTarget] },
            isStreamingProvider: {
                streamingCheckCalled = true
                return false
            },
            isBenchRunningProvider: {
                benchCheckCalled = true
                return false
            }
        )

        #expect(janitor.targetsProvider().count == 1)
        #expect(janitor.targetsProvider().first?.name == "TestProject")
        #expect(janitor.isStreamingProvider() == false)
        #expect(streamingCheckCalled)
        #expect(janitor.isBenchRunningProvider() == false)
        #expect(benchCheckCalled)
        #expect(janitor.currentReindexingTarget == nil)
        #expect(janitor.currentReindexingFile == nil)
        #expect(janitor.currentReindexingDone == 0)
        #expect(janitor.currentReindexingTotal == 0)
    }
}
