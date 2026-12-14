import Foundation
import Testing

@testable import RadixCore

@Suite
struct CleanScannerTests {
    private func makeHome() throws -> URL {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("radix-clean-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        return home
    }

    private func write(_ bytes: Int, to url: URL, modifiedAt: Date? = nil, repeating byte: UInt8 = 0) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(repeating: byte, count: bytes).write(to: url)
        if let modifiedAt {
            try FileManager.default.setAttributes([.modificationDate: modifiedAt], ofItemAtPath: url.path)
        }
    }

    private func result(_ results: [CleanCategoryResult], _ id: CleanCategoryID) -> CleanCategoryResult {
        results.first { $0.id == id }!
    }

    @Test
    func mapsEveryCategoryToItsRiskGroup() {
        let safe: [CleanCategoryID] = [.userCaches, .xdgCaches, .browserCaches, .systemLogs, .xcodeDerivedData, .packageCaches, .buildArtifacts]
        let review: [CleanCategoryID] = [.oldDownloads, .duplicateDownloads, .largeOldFiles, .duplicateFiles, .dependencies, .trackedBuildOutput]
        let care: [CleanCategoryID] = [.iosBackups, .xcodeArchives, .dockerData]
        for id in safe { #expect(id.risk == .safe) }
        for id in review { #expect(id.risk == .review) }
        for id in care { #expect(id.risk == .care) }
        #expect(CleanRisk.safe < CleanRisk.review)
        #expect(CleanRisk.review < CleanRisk.care)
        #expect(Set(CleanCategoryID.allCases.map(\.risk)) == Set(CleanRisk.allCases))
    }

    @Test
    func scanGroupsKnownLocationsAndExcludesBrowserCachesFromUserCaches() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        try write(4_096, to: home.appendingPathComponent("Library/Caches/com.example.app/data.bin"))
        try write(8_192, to: home.appendingPathComponent("Library/Caches/Google/Chrome/Cache/data.bin"))
        try write(2_048, to: home.appendingPathComponent("Library/Logs/app.log"))
        try write(16_384, to: home.appendingPathComponent("Library/Developer/Xcode/DerivedData/Proj-abc/Build/obj.o"))

        let results = try await CleanScanner.scan(home: home).categories
        #expect(results.count == CleanCategoryID.allCases.filter { !$0.isBuildCategory }.count)

        let userCaches = result(results, .userCaches)
        #expect(userCaches.items.map(\.name) == ["com.example.app"])
        #expect(userCaches.items[0].allocatedSize >= 4_096)

        let browser = result(results, .browserCaches)
        #expect(browser.items.map(\.name) == ["Chrome"])
        #expect(browser.items[0].url.path.contains("Google/Chrome"))

        #expect(result(results, .systemLogs).items.map(\.name) == ["app.log"])
        #expect(result(results, .xcodeDerivedData).items.map(\.name) == ["Proj-abc"])
        #expect(result(results, .xcodeDerivedData).items[0].allocatedSize >= 16_384)
    }

    @Test
    func oldDownloadsUseTheAgeCutoff() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let now = Date()
        try write(1_024, to: home.appendingPathComponent("Downloads/ancient.dmg"), modifiedAt: now.addingTimeInterval(-120 * 24 * 60 * 60))
        try write(1_024, to: home.appendingPathComponent("Downloads/fresh.dmg"), modifiedAt: now.addingTimeInterval(-2 * 24 * 60 * 60))

        let results = try await CleanScanner.scan(home: home, now: now).categories
        #expect(result(results, .oldDownloads).items.map(\.name) == ["ancient.dmg"])
    }

    @Test
    func duplicateDownloadsKeepTheNewestCopy() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let now = Date()
        let downloads = home.appendingPathComponent("Downloads")
        try write(2_048, to: downloads.appendingPathComponent("copy-old.pdf"), modifiedAt: now.addingTimeInterval(-3 * 24 * 60 * 60), repeating: 0x41)
        try write(2_048, to: downloads.appendingPathComponent("copy-new.pdf"), modifiedAt: now.addingTimeInterval(-1 * 24 * 60 * 60), repeating: 0x41)
        try write(2_048, to: downloads.appendingPathComponent("same-size.pdf"), modifiedAt: now.addingTimeInterval(-2 * 24 * 60 * 60), repeating: 0x42)

        let results = try await CleanScanner.scan(home: home, now: now).categories
        let duplicates = result(results, .duplicateDownloads)
        #expect(duplicates.items.map(\.name) == ["copy-old.pdf"])
    }

    @Test
    func packageCachesAreSingleItemsAndNotDoubleCounted() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        try write(4_096, to: home.appendingPathComponent(".npm/_cacache/content-v2/entry"))
        try write(4_096, to: home.appendingPathComponent("Library/Caches/Homebrew/downloads/pkg.tar.gz"))
        try write(4_096, to: home.appendingPathComponent("Library/Caches/com.example.app/data.bin"))

        let results = try await CleanScanner.scan(home: home).categories
        let package = result(results, .packageCaches)
        #expect(package.items.contains { $0.url.path.hasSuffix(".npm/_cacache") })
        #expect(package.items.contains { $0.url.lastPathComponent == "Homebrew" })
        #expect(package.items.allSatisfy { $0.allocatedSize >= 4_096 })
        #expect(result(results, .userCaches).items.map(\.name) == ["com.example.app"])
    }

    @Test
    func xdgCachesExcludePackageAndAIToolFolders() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let packages = [".cache/uv", ".npm/_npx", ".bun/install/cache", ".m2/repository", "go/pkg/mod"]
        for path in packages {
            try write(4_096, to: home.appendingPathComponent(path + "/nested/file"))
        }
        let cache = home.appendingPathComponent(".cache")
        for name in ["huggingface", "lm-studio", "gpt4all", "llama.cpp", "uv-tools", ".example"] {
            try write(4_096, to: cache.appendingPathComponent(name + "/nested/file"))
        }
        try write(4_096, to: cache.appendingPathComponent("loose-file"))
        try FileManager.default.createSymbolicLink(
            at: cache.appendingPathComponent("alias"), withDestinationURL: cache.appendingPathComponent("uv")
        )

        let results = try await CleanScanner.scan(home: home).categories
        let packageItems = result(results, .packageCaches).items
        #expect(packageItems.map { $0.url.path }.sorted() == packages.map { home.appendingPathComponent($0).path }.sorted())
        let xdg = result(results, .xdgCaches)
        #expect(xdg.items.map(\.name).sorted() == [".example", "uv-tools"])
        #expect(xdg.items.allSatisfy { $0.category == .xdgCaches })
        #expect(results.flatMap(\.items).count == packages.count + 2)
    }

    @Test
    func orbStackImageUsesAllocatedBytesAlongsideDockerVMs() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        try write(4_096, to: home.appendingPathComponent("Library/Containers/com.docker.docker/Data/vms/0/disk"))
        let image = home.appendingPathComponent("Library/Group Containers/HUAQ24HBR6.dev.orbstack/data/data.img.raw")
        try write(4_096, to: image)
        let handle = try FileHandle(forWritingTo: image)
        try handle.truncate(atOffset: 256 * 1024 * 1024)
        try handle.close()
        var info = stat()
        try #require(stat(image.path, &info) == 0)
        let allocated = Int64(info.st_blocks) * 512
        try #require(allocated > 0 && allocated < info.st_size)

        let results = try await CleanScanner.scan(home: home).categories
        let docker = result(results, .dockerData)
        #expect(docker.items.map(\.name).sorted() == ["0", "data.img.raw"])
        let item = try #require(docker.items.first { $0.name == "data.img.raw" })
        #expect(item.category == .dockerData)
        #expect(item.allocatedSize == allocated)
    }

    @Test
    func emptyHomeReturnsEveryCategoryEmpty() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let results = try await CleanScanner.scan(home: home).categories
        #expect(results.count == CleanCategoryID.allCases.filter { !$0.isBuildCategory }.count)
        #expect(results.allSatisfy { $0.items.isEmpty && $0.totalSize == 0 })
    }

    @Test
    func careCategoriesFindBackupsArchivesAndDockerData() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        try write(8_192, to: home.appendingPathComponent("Library/Application Support/MobileSync/Backup/00008110-abc/Manifest.plist"))
        try write(8_192, to: home.appendingPathComponent("Library/Developer/Xcode/Archives/2026-01-01/App.xcarchive/Info.plist"))
        try write(8_192, to: home.appendingPathComponent("Library/Containers/com.docker.docker/Data/vms/0/data/Docker.raw"))

        let results = try await CleanScanner.scan(home: home).categories
        #expect(result(results, .iosBackups).items.map(\.name) == ["00008110-abc"])
        #expect(result(results, .xcodeArchives).items.map(\.name) == ["App.xcarchive"])
        #expect(result(results, .dockerData).items.map(\.name) == ["0"])
        #expect(result(results, .iosBackups).risk == .care)
    }
}