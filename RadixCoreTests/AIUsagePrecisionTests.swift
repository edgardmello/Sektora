import Foundation
import Testing

@testable import RadixCore

@Suite("AI Usage precision")
struct AIUsagePrecisionTests {
    private func makeTempDir() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ai-precision-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func lmStudioEnumeratesGGUFFilesWithRelativeNames() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let nested = root.appendingPathComponent("publisher/repo", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let big = nested.appendingPathComponent("big.gguf")
        let small = root.appendingPathComponent("small.gguf")
        let ignored = root.appendingPathComponent("notes.txt")
        try Data(repeating: 0x41, count: 4096).write(to: big)
        try Data(repeating: 0x42, count: 1024).write(to: small)
        try Data("ignore".utf8).write(to: ignored)

        let entries = GGUFModelScanner.models(modelsDirectory: root)
        #expect(entries.count == 2)
        #expect(entries.first?.name == "publisher/repo/big.gguf")
        #expect(entries.first?.allocatedSize ?? 0 >= 4096)
        #expect(entries.contains { $0.name == "small.gguf" })
        #expect(!entries.contains { $0.name.hasSuffix(".txt") })
    }

    @Test func overridesResolveOllamaAndHuggingFace() throws {
        let home = URL(fileURLWithPath: "/Users/tester", isDirectory: true)
        let ollama = AIUsageOverrides.modelsDirectory(
            toolID: "ollama", home: home, environment: ["OLLAMA_MODELS": "/Volumes/ext/ollama"]
        )
        #expect(ollama?.path == "/Volumes/ext/ollama")

        let hf = AIUsageOverrides.modelsDirectory(
            toolID: "huggingface", home: home, environment: ["HF_HOME": "/Volumes/ext/hf"]
        )
        #expect(hf?.path == "/Volumes/ext/hf/hub")

        // Tilde is expanded; blank values and unknown tools yield no override.
        let tilde = AIUsageOverrides.modelsDirectory(
            toolID: "ollama", home: home, environment: ["OLLAMA_MODELS": "~/models"]
        )
        #expect(tilde?.path.hasSuffix("/models") == true)
        #expect(tilde?.path.hasPrefix("~") == false)
        #expect(AIUsageOverrides.modelsDirectory(toolID: "ollama", home: home, environment: ["OLLAMA_MODELS": "  "]) == nil)
        #expect(AIUsageOverrides.modelsDirectory(toolID: "ollama", home: home, environment: [:]) == nil)
        #expect(AIUsageOverrides.modelsDirectory(toolID: "cursor", home: home, environment: ["OLLAMA_MODELS": "/x"]) == nil)
    }

    @Test func modelScannerDispatchesByLayout() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data(repeating: 0x43, count: 2048).write(to: root.appendingPathComponent("m.gguf"))
        let lm = AIModelScanner.models(layout: .ggufTree, modelsDirectory: root)
        #expect(lm.count == 1)
        // Ollama layout on a directory without manifests yields nothing.
        #expect(AIModelScanner.models(layout: .ollamaManifests, modelsDirectory: root).isEmpty)
    }

    @Test func scanHonorsOllamaModelsOverride() async throws {
        let home = try makeTempDir()
        let models = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: home)
            try? FileManager.default.removeItem(at: models)
        }
        // Build a minimal Ollama manifest + referenced blobs.
        let manifestDir = models.appendingPathComponent("manifests/registry.ollama.ai/library/testmodel", isDirectory: true)
        try FileManager.default.createDirectory(at: manifestDir, withIntermediateDirectories: true)
        let manifest = #"{"config":{"digest":"sha256:aaa"},"layers":[{"digest":"sha256:bbb"}]}"#
        try Data(manifest.utf8).write(to: manifestDir.appendingPathComponent("latest"))
        let blobs = models.appendingPathComponent("blobs", isDirectory: true)
        try FileManager.default.createDirectory(at: blobs, withIntermediateDirectories: true)
        try Data(repeating: 0x44, count: 1000).write(to: blobs.appendingPathComponent("sha256-aaa"))
        try Data(repeating: 0x45, count: 2000).write(to: blobs.appendingPathComponent("sha256-bbb"))

        let snapshot = try await AIUsageScanner.scan(
            home: home,
            processes: [],
            environment: ["OLLAMA_MODELS": models.path]
        )
        let ollama = try #require(snapshot.tools.first { $0.id == "ollama" })
        #expect(ollama.models.contains { $0.name == "testmodel:latest" && $0.allocatedSize == 3000 })
        // The measured models location points at the override, not ~/.ollama/models.
        #expect(ollama.locations.contains { $0.category == .models && $0.url.path == models.standardizedFileURL.path })
    }

    @Test func ggufLayoutAssignedToGGUFTools() throws {
        for id in ["lmstudio", "jan", "gpt4all", "llamacpp", "anythingllm", "msty"] {
            let tool = try #require(AIToolCatalog.tool(id: id))
            #expect(tool.modelLayout == .ggufTree)
        }
        #expect(AIToolCatalog.tool(id: "ollama")?.modelLayout == .ollamaManifests)
        #expect(AIToolCatalog.tool(id: "cursor")?.modelLayout == nil)
    }

    @Test func anythingLLMNestedStorageCountsOnce() async throws {
        let home = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: home) }
        let storage = home.appendingPathComponent(
            "Library/Application Support/anythingllm-desktop/storage", isDirectory: true
        )
        let models = storage.appendingPathComponent("models", isDirectory: true)
        try FileManager.default.createDirectory(at: models, withIntermediateDirectories: true)
        try Data(repeating: 0x46, count: 8192).write(to: models.appendingPathComponent("m.gguf"))
        try Data(repeating: 0x47, count: 4096).write(to: storage.appendingPathComponent("anythingllm.db"))

        let snapshot = try await AIUsageScanner.scan(home: home, processes: [], environment: [:])
        let tool = try #require(snapshot.tools.first { $0.id == "anythingllm" })
        // storage (appData) nests models; the total must not double count.
        #expect(tool.totalAllocatedSize >= 8192 + 4096)
        #expect(tool.models.contains { $0.name == "m.gguf" })
        // Local models and their parent are both protected.
        let modelsLoc = try #require(tool.locations.first { $0.category == .models })
        #expect(!AIUsageCleanup.canTrash(modelsLoc, toolRunning: false))
        let rootLoc = try #require(tool.locations.first { $0.category == .appData })
        #expect(!AIUsageCleanup.canTrash(rootLoc, toolRunning: false))
    }

    @Test func customPathsNormalizedDeduplicates() throws {
        let a = URL(fileURLWithPath: "/tmp/Models", isDirectory: true)
        let b = URL(fileURLWithPath: "/tmp/models/", isDirectory: true)
        let c = URL(fileURLWithPath: "/tmp/Other", isDirectory: true)
        let root = URL(fileURLWithPath: "/", isDirectory: true)
        let result = AIUsageCustomPaths.normalized([a, b, c, root])
        #expect(result.count == 2)
        #expect(result.contains { $0.path == "/tmp/Models" })
        #expect(result.contains { $0.path == "/tmp/Other" })
    }

    @Test func customPathsStoreRoundTrips() throws {
        let suite = "AIUsageCustomPathsTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = UserDefaultsAIUsageCustomPathsStore(defaults: defaults)
        #expect(store.load().isEmpty)
        let urls = [
            URL(fileURLWithPath: "/tmp/A", isDirectory: true),
            URL(fileURLWithPath: "/tmp/B", isDirectory: true),
        ]
        store.save(urls)
        #expect(store.load().map(\.path) == ["/tmp/A", "/tmp/B"])
        store.save([])
        #expect(store.load().isEmpty)
    }

    @Test func scanIncludesCustomFolders() async throws {
        let home = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: home) }
        let custom = home.appendingPathComponent("PortableModels", isDirectory: true)
        try FileManager.default.createDirectory(at: custom, withIntermediateDirectories: true)
        try Data(repeating: 0x48, count: 8192).write(to: custom.appendingPathComponent("model.gguf"))

        let snapshot = try await AIUsageScanner.scan(home: home, processes: [], environment: [:], customPaths: [custom])
        let tool = try #require(snapshot.tools.first { $0.id == "custom" })
        #expect(tool.locations.count == 1)
        #expect(tool.locations[0].category == .models)
        #expect(tool.models.contains { $0.name == "model.gguf" })
        #expect(!AIUsageCleanup.canTrash(tool.locations[0], toolRunning: false))
    }

    @Test func lmStudioConfigParsesDownloadsFolder() throws {
        let json = Data(#"{"downloadsFolder":"/tmp/LMModels"}"#.utf8)
        #expect(AIUsageConfigOverrides.lmStudioModelsDirectory(settings: json)?.path == "/tmp/LMModels")
        #expect(AIUsageConfigOverrides.lmStudioModelsDirectory(settings: Data("{}".utf8)) == nil)
        #expect(AIUsageConfigOverrides.lmStudioModelsDirectory(settings: Data(#"{"downloadsFolder":""}"#.utf8)) == nil)
        #expect(AIUsageConfigOverrides.lmStudioModelsDirectory(settings: Data(#"{"downloadsFolder":42}"#.utf8)) == nil)
        #expect(AIUsageConfigOverrides.lmStudioModelsDirectory(settings: Data("not json".utf8)) == nil)
    }

    @Test func configModelsDirectoryReadsUnderHome() throws {
        let home = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: home) }
        let models = home.appendingPathComponent("LMModels", isDirectory: true)
        try FileManager.default.createDirectory(at: models, withIntermediateDirectories: true)
        let configDir = home.appendingPathComponent(".lmstudio", isDirectory: true)
        try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
        let json = Data("{\"downloadsFolder\":\"\(models.path)\"}".utf8)
        try json.write(to: configDir.appendingPathComponent("settings.json"))

        let resolved = AIUsageConfigOverrides.modelsDirectory(toolID: "lmstudio", home: home)
        #expect(resolved?.path == models.standardizedFileURL.path)
        #expect(AIUsageConfigOverrides.modelsDirectory(toolID: "ollama", home: home) == nil)
    }

    @Test func scanHonorsLMStudioConfigFolder() async throws {
        let home = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: home) }
        let models = home.appendingPathComponent("LMModels", isDirectory: true)
        try FileManager.default.createDirectory(at: models, withIntermediateDirectories: true)
        try Data(repeating: 0x49, count: 8192).write(to: models.appendingPathComponent("m.gguf"))
        let configDir = home.appendingPathComponent(".lmstudio", isDirectory: true)
        try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
        try Data("{\"downloadsFolder\":\"\(models.path)\"}".utf8)
            .write(to: configDir.appendingPathComponent("settings.json"))

        let snapshot = try await AIUsageScanner.scan(home: home, processes: [], environment: [:])
        let tool = try #require(snapshot.tools.first { $0.id == "lmstudio" })
        #expect(tool.locations.contains { $0.category == .models && $0.url.path == models.standardizedFileURL.path })
        #expect(tool.models.contains { $0.name == "m.gguf" })
    }
}

extension AIUsagePrecisionTests {
    @Test func missingExplicitModelRootIsReportedAsAnIncompleteScan() async throws {
        let home = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: home) }
        let environment = ["OLLAMA_MODELS": home.appending(path: "absent").path]
        let scan = try await AIUsageScanner.scan(home: home, processes: [], environment: environment)
        #expect(scan.isIncomplete)
        #expect(AIUsageCleanup.reclaimableLocations(of: scan).isEmpty)
    }

    @Test func nestedCustomCatalogsReportEachModelOnce() async throws {
        let home = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: home) }
        let catalog = home.appending(path: "custom")
        let author = catalog.appending(path: "author")
        try FileManager.default.createDirectory(at: author, withIntermediateDirectories: true)
        try Data([1]).write(to: author.appending(path: "model.GGUF"))
        let scan = try await AIUsageScanner.scan(home: home, processes: [], environment: [:], customPaths: [author, catalog])
        let tool = try #require(scan.tools.first { $0.id == "custom" })
        #expect(tool.models.map(\.name) == ["author/model.GGUF"])
        #expect(tool.locations.first { $0.url.path == catalog.path }?.fileCount == 1)
    }
}
