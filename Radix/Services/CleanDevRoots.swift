import Foundation

/// User-defined developer root folders that the Clean tool scans for
/// regenerable build artifacts and installed dependencies. Kept separate from
/// the AI Usage custom paths because the two features scan for different things.
nonisolated enum CleanDevRoots {
    /// Expands tildes, standardizes paths, drops empty/root entries and removes
    /// case-insensitive duplicates while preserving the user's order.
    nonisolated static func normalized(_ paths: [String]) -> [URL] {
        var seen: Set<String> = []
        var result: [URL] = []
        for raw in paths {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let expanded = (trimmed as NSString).expandingTildeInPath
            let url = URL(fileURLWithPath: expanded).standardizedFileURL
            let path = url.path
            guard path != "/", !path.isEmpty else { continue }
            let key = path.lowercased()
            guard !seen.contains(key) else { continue }
            seen.insert(key)
            result.append(url)
        }
        return result
    }

    /// Common default locations offered as one-tap suggestions in Settings.
    nonisolated static func suggestedRoots(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [URL] {
        var suggestions = ["Developer", "Projects", "Dev", "Code", "repos"].map {
            home.appendingPathComponent($0, isDirectory: true).standardizedFileURL
        }
        if let orca = orcaRoot(home: home) { suggestions.append(orca) }
        return suggestions
    }

    static func orcaRoot(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL? {
        let folder = home.appendingPathComponent("orca", isDirectory: true)
        guard let values = try? folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              values.isDirectory == true, values.isSymbolicLink == false else { return nil }
        return folder
    }
}

/// Persists the developer roots in UserDefaults. `nonisolated` so both the
/// MainActor settings UI and synchronous tests can use it without await.
nonisolated final class CleanDevRootsStore {
    nonisolated static let storageKey = "cleanDevRoots"
    private let defaults: UserDefaults

    nonisolated init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    nonisolated func load() -> [URL] {
        let raw = defaults.string(forKey: Self.storageKey) ?? ""
        return CleanDevRoots.normalized(raw.split(separator: "\n").map(String.init))
    }

    nonisolated func save(_ roots: [URL]) {
        let paths = CleanDevRoots.normalized(roots.map(\.path)).map(\.path)
        defaults.set(paths.joined(separator: "\n"), forKey: Self.storageKey)
    }
}


/// Prune trees managed by other cleanup actions, even if the user directly
/// selects a nested developer root or reaches it through an alias.
nonisolated struct CleanScanExclusions: Sendable {
    static func vmRoots(home: URL) -> (docker: URL, orbStack: URL) {
        (home.appendingPathComponent("Library/Containers/com.docker.docker/Data/vms"),
         home.appendingPathComponent("Library/Group Containers/HUAQ24HBR6.dev.orbstack/data"))
    }

    static func virtualMachines(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> Self {
        let roots = vmRoots(home: home)
        return Self([roots.docker, roots.orbStack])
    }

    private let names: Set<String>
    private let paths: Set<String>

    init(_ roots: [URL]) {
        let resolved = roots.map { $0.resolvingSymlinksInPath() }
        names = Set(resolved.map { $0.lastPathComponent.lowercased() })
        paths = Set(resolved.map { $0.path.lowercased() })
    }

    func allowedRoots(_ roots: [URL]) -> [URL] {
        return roots.filter { root in
            guard CleanupSafety.canonical(root) == CleanupSafety.canonical(root.resolvingSymlinksInPath()),
                  !CleanupSafety.blocksProject(root) else { return false }
            let path = root.resolvingSymlinksInPath().path.lowercased()
            return !paths.contains { path == $0 || path.hasPrefix($0 + "/") }
        }
    }

    /// Walkers skip links and prune on entry, so only exact matches are needed here.
    func contains(_ directory: URL) -> Bool {
        CleanupSafety.reservedName(directory.lastPathComponent.lowercased()) || (names.contains(directory.lastPathComponent.lowercased()) && containsPath(of: directory))
    }

    /// `contains(_:)` for a walker's subdirectory; builds a URL only when the name matches.
    func contains(directoryPath parent: String, name: String) -> Bool {
        CleanupSafety.reservedName(name.lowercased()) || (names.contains(name.lowercased()) && containsPath(of: URL(fileURLWithPath: parent).appendingPathComponent(name)))
    }

    private func containsPath(of directory: URL) -> Bool {
        // Directory enumeration can return /private/var for a /var root.
        paths.contains(directory.standardizedFileURL.path.lowercased())
    }
}
