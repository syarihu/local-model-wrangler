import Foundation
import Model
import Storage
import Testing
import Utility

@Suite("Storage Tests")
struct StorageTests {
    // MARK: - EmbeddingCacheService Tests

    @Test("EmbeddingCacheService put, get, and disk round-trip")
    @MainActor
    func embeddingCacheRoundTrip() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("EmbeddingCacheTests_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let cacheURL = tempDir.appendingPathComponent("vector_cache.json")
        let cache = EmbeddingCacheService(storeURL: cacheURL)

        #expect(cache.count == 0)
        let sampleVector: [Float] = [0.1, 0.2, 0.3, 0.4]
        cache.put("hash1", vector: sampleVector)
        #expect(cache.count == 1)
        #expect(cache.get("hash1") == sampleVector)
        #expect(cache.get("nonexistent") == nil)

        // Save synchronously and reload in a new instance
        cache.saveSync()
        #expect(FileManager.default.fileExists(atPath: cacheURL.path))

        let reloaded = EmbeddingCacheService(storeURL: cacheURL)
        #expect(reloaded.count == 1)
        #expect(reloaded.get("hash1") == sampleVector)

        // Clear
        reloaded.clear()
        #expect(reloaded.count == 0)
        #expect(reloaded.get("hash1") == nil)
    }

    // MARK: - ConfigService Tests

    @Test("ConfigService CRUD and ordering operations")
    @MainActor
    func configServiceCRUD() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ConfigServiceTests_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let configURL = tempDir.appendingPathComponent("models.yaml")
        let configService = ConfigService(configPath: configURL)

        #expect(configService.config.models.isEmpty)

        // Add model
        let model1 = ModelConfig(
            id: "model-a",
            name: "Model A",
            backend: "llama.cpp",
            ctxSize: 4096
        )
        let added = configService.addModel(id: "model-a", model: model1)
        #expect(added)
        #expect(configService.config.models.count == 1)
        #expect(configService.config.order == ["model-a"])

        // Add second model
        let model2 = ModelConfig(
            id: "model-b",
            name: "Model B",
            backend: "mlx"
        )
        #expect(configService.addModel(id: "model-b", model: model2))
        #expect(configService.config.order == ["model-a", "model-b"])

        // Duplicate model
        let dupID = configService.duplicateModel(id: "model-a") { "\($0) (Duplicated)" }
        #expect(dupID != nil)
        if let dupID {
            #expect(configService.config.models[dupID]?.name == "Model A (Duplicated)")
            // Duplicate should be inserted right after original
            #expect(configService.config.order.firstIndex(of: dupID) == 1)
        }

        // Update model
        var updated = model1
        updated.name = "Model A Renamed"
        #expect(configService.updateModel(oldID: "model-a", newID: "model-a", model: updated))
        #expect(configService.config.models["model-a"]?.name == "Model A Renamed")

        // Delete model
        #expect(configService.deleteModel(id: "model-a"))
        #expect(configService.config.models["model-a"] == nil)
        #expect(!configService.config.order.contains("model-a"))

        // Reload from disk
        let reloadedService = ConfigService(configPath: configURL)
        #expect(reloadedService.config.models.keys.contains("model-b"))
        #expect(!reloadedService.config.models.keys.contains("model-a"))
    }

    // MARK: - RepoService Tests

    @Test("RepoService CRUD and build log buffer")
    @MainActor
    func repoServiceOperations() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("RepoServiceTests_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let reposConfigURL = tempDir.appendingPathComponent("repos.yaml")
        let reposDirURL = tempDir.appendingPathComponent("repos")

        let repoService = RepoService(
            reposConfigURL: reposConfigURL,
            reposDirectoryURL: reposDirURL
        )

        // Initial default repos
        #expect(repoService.reposConfig.repos.keys.contains("llama-cpp"))
        #expect(repoService.reposConfig.repos.keys.contains("claude-code-mlx-proxy"))

        // Add custom repo
        let customRepo = RepoConfig(
            id: "my-repo",
            name: "My Repo",
            gitURL: "git@github.com:example/my-repo.git",
            repoType: .other
        )
        repoService.addRepo(customRepo)
        #expect(repoService.reposConfig.repos["my-repo"]?.name == "My Repo")

        // Local URL resolution
        let resolvedURL = repoService.repoLocalURL(for: customRepo)
        #expect(resolvedURL == reposDirURL.appendingPathComponent("my-repo"))

        // Append build logs
        repoService.appendBuildLog(repoID: "my-repo", text: "Building target...\nDone.")
        // Flush log buffer
        try? await Task.sleep(nanoseconds: 200_000_000)
        #expect(repoService.buildLogStorage.logs(for: "my-repo").contains("Building target..."))

        // Delete repo
        repoService.deleteRepo(id: "my-repo")
        #expect(repoService.reposConfig.repos["my-repo"] == nil)
    }
}
