import Foundation

/// Destinations are enumerated independently. A missing or unmounted cache
/// never resolves to a different entry in this inventory.
nonisolated enum ManagedCacheLocations {
    struct Target: Sendable, Equatable {
        let url: URL
        let command: CacheCleanup?
        let origin: String
    }

    static func targets(home: URL, roots: [URL]) -> [Target] {
        var result: [Target] = []
        var seen = Set<String>()
        func add(_ directory: URL, _ path: String, _ command: CacheCleanup?, _ origin: String) {
            let url = directory.appendingPathComponent(path, isDirectory: true)
            guard seen.insert(CleanupSafety.canonical(url)).inserted,
                  ArtifactGitProbe.verifiedPath(url) != nil else { return }
            result.append(Target(url: url, command: command, origin: origin))
        }
        func orca(_ root: URL, _ label: String) {
            add(root, "uv", .uv, label)
            add(root, "npm/_cacache", .npm, label)
            add(root, "npm/_npx", .npx, label)
        }
        add(home, ".cache/uv", .uv, "uv")
        add(home, ".gemini/antigravity-cli/cache/uv", .uv, "Antigravity")
        add(home, ".hermes/cache/uv", .uv, "Hermes")
        add(home, ".hermes/cache/pnpm/store", nil, "Hermes · pnpm")
        add(home, ".npm/_cacache", .npm, "npm")
        add(home, ".npm/_npx", .npx, "npx")
        add(home, "Library/Caches/Homebrew", .brew, "Homebrew")
        orca(home.appendingPathComponent("Library/Caches/Orca-local-fallback"), "Orca-local-fallback")
        for root in roots {
            let parent = root.lastPathComponent == "orca-caches" ? root.deletingLastPathComponent() : root
            guard !CleanupSafety.blocksProject(parent), ArtifactGitProbe.verifiedPath(parent) != nil else { continue }
            let directory = parent.appendingPathComponent("orca-caches")
            orca(directory, "Orca")
        }
        return result
    }
}
