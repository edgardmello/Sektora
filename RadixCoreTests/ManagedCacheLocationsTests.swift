import Foundation
import Testing
@testable import RadixCore

struct ManagedCacheLocationsTests {
    @Test func nativeTargetsNeverIncludeMixedParentsOrUseAnExternalAlias() async throws {
        let home = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: home) }
        let expected = [".cache/uv", ".gemini/antigravity-cli/cache/uv", ".hermes/cache/uv",
                        ".hermes/cache/pnpm/store", ".npm/_npx", ".npm/_cacache",
                        "external/orca-caches/uv", "external/orca-caches/npm/_npx",
                        "external/orca-caches/npm/_cacache", "Library/Caches/Orca-local-fallback/uv",
                        "Library/Caches/Orca-local-fallback/npm/_cacache"]
        for path in expected + [".gemini/antigravity-cli/cache/auth", ".hermes/cache/messages"] {
            let folder = home.appending(path: path)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(repeating: 1, count: 4096).write(to: folder.appending(path: "test"))
        }
        let disk = home.appending(path: "external")
        let alias = home.appending(path: "alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: disk)
        let scan = try await CleanScanner.scan(home: home, devRoots: [disk, alias, disk.appending(path: "orca-caches")])
        let items = scan.categories.flatMap(\.items)
        #expect(items.count == expected.count)
        #expect(Set(items.map { $0.url.path }) == Set(expected.map { home.appending(path: $0).path }))
        #expect(items.allSatisfy { !$0.canTrash && !$0.canBulkSelect })
        #expect(items.filter { $0.cleanupCommand == .uv }.count == 5)
        #expect(!items.contains { $0.url.path.contains("alias") })
    }
}
