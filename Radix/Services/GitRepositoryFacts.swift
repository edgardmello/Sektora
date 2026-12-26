import Foundation

/// What a working tree is relative to its Git storage. Worktrees and submodules
/// share storage with a parent and must never be treated as disposable clones.
nonisolated enum GitCopyKind: String, Sendable, CaseIterable {
    case clone       // independent `.git` directory
    case worktree    // `.git` file → <common>/worktrees/<name>
    case submodule   // `.git` file → <parent>/.git/modules/<name>
    case workingFolder // Original work may live here even without Git.
    case unknown
}

/// Tools that manage their own copies; these are not consolidated manually.
nonisolated enum GitToolOwner: String, Sendable {
    case none, claude, codex, orca, pluginCache, other

    nonisolated var label: String {
        switch self {
        case .none: return ""
        case .claude: return "Claude"
        case .codex: return "Codex"
        case .orca: return "Orca"
        case .pluginCache: return "Plugin/cache"
        case .other: return "Tool"
        }
    }
}

/// Counts parsed from `git status --porcelain` (tracked + untracked + ignored).
nonisolated struct GitStatusCounts: Equatable, Sendable {
    var modified: Int = 0
    var added: Int = 0
    var deleted: Int = 0
    var renamed: Int = 0
    var untracked: Int = 0
    var ignored: Int = 0
    var conflicts: Int = 0

    nonisolated var trackedChanges: Int { modified + added + deleted + renamed + conflicts }
    nonisolated var total: Int { trackedChanges + untracked + ignored }
    nonisolated var hasLocalWork: Bool { trackedChanges + untracked > 0 }
    nonisolated var hasRelevantIgnored: Bool { ignored > 0 }
}

/// Everything the Projects area knows about one working tree. `nil` fields mean
/// "not obtained" (incomplete coverage), never "zero" or "equal".
nonisolated struct GitRepositoryFacts: Identifiable, Equatable, Sendable {
    let path: URL
    let kind: GitCopyKind
    let toolOwner: GitToolOwner
    let headCommit: String?
    let branch: String?
    let isDetached: Bool
    let remoteRaw: String?
    let remoteNormalized: String?
    let gitDir: URL?
    let commonDir: URL?
    let worktreeLinkTarget: URL?
    let worktreeLinkExists: Bool
    let status: GitStatusCounts?
    /// Commits reachable here but not from the primary's branches/tags.
    /// `nil` = not verified yet (a pending check, never assumed zero).
    let uniqueCommitCount: Int?
    let lastCommitDate: Date?
    var size: ProjectSizeBreakdown?
    var volumeName: String?
    var observedActivity = false
    let accessError: String?

    nonisolated var id: URL { path }
    nonisolated var name: String { path.lastPathComponent }
    nonisolated var isBrokenWorktree: Bool { kind == .worktree && !worktreeLinkExists }
    nonisolated var isIndependentClone: Bool { kind == .clone && toolOwner == .none }

    nonisolated init(
        path: URL, kind: GitCopyKind, toolOwner: GitToolOwner = .none,
        headCommit: String? = nil, branch: String? = nil, isDetached: Bool = false,
        remoteRaw: String? = nil, remoteNormalized: String? = nil,
        gitDir: URL? = nil, commonDir: URL? = nil,
        worktreeLinkTarget: URL? = nil, worktreeLinkExists: Bool = true,
        status: GitStatusCounts? = nil, uniqueCommitCount: Int? = nil,
        lastCommitDate: Date? = nil, size: ProjectSizeBreakdown? = nil,
        accessError: String? = nil
    ) {
        self.path = path; self.kind = kind; self.toolOwner = toolOwner
        self.headCommit = headCommit; self.branch = branch; self.isDetached = isDetached
        self.remoteRaw = remoteRaw; self.remoteNormalized = remoteNormalized
        self.gitDir = gitDir; self.commonDir = commonDir
        self.worktreeLinkTarget = worktreeLinkTarget; self.worktreeLinkExists = worktreeLinkExists
        self.status = status; self.uniqueCommitCount = uniqueCommitCount
        self.lastCommitDate = lastCommitDate; self.size = size; self.accessError = accessError
    }
}

/// Filesystem-level Git reading. Pure and `nonisolated` so tests can build fake
/// repositories in temporary directories without spawning any process.
nonisolated enum GitRepositoryReader {
    /// The `.git` entry inside a working tree: a directory (clone) or a file
    /// whose `gitdir:` line points elsewhere (worktree/submodule).
    nonisolated enum GitEntry: Equatable, Sendable {
        case directory(URL)
        case file(target: String)
    }

    nonisolated static func entry(in directory: URL, fileManager: FileManager = .default) -> GitEntry? {
        let gitURL = directory.appendingPathComponent(".git")
        guard let values = try? gitURL.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey, .fileSizeKey]),
              values.isSymbolicLink == false else { return nil }
        if values.isDirectory == true { return .directory(gitURL) }
        guard values.isRegularFile == true, let size = values.fileSize, size < 16_384 else { return nil }
        guard let text = try? String(contentsOf: gitURL, encoding: .utf8) else { return nil }
        for line in text.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("gitdir:") {
                return .file(target: trimmed.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces))
            }
        }
        return nil
    }

    nonisolated static func classify(_ entry: GitEntry, resolvedGitDir: URL?) -> GitCopyKind {
        switch entry {
        case .directory:
            return .clone
        case .file:
            guard let dir = resolvedGitDir?.path else { return .unknown }
            if dir.contains("/worktrees/") { return .worktree }
            if dir.contains("/modules/") { return .submodule }
            return .unknown
        }
    }

    nonisolated static func toolOwner(for path: URL) -> GitToolOwner {
        let components = path.pathComponents.map { $0.lowercased() }
        func has(_ a: String, _ b: String) -> Bool {
            guard let i = components.firstIndex(of: a), i + 1 < components.count else { return false }
            return components[i + 1] == b
        }
        if has(".claude", "worktrees") { return .claude }
        if has(".codex", "worktrees") { return .codex }
        if components.contains("orca") { return .orca }
        if components.contains("marketplaces") || components.contains("marketplace-cache")
            || has("plugins", "cache") || has(".tmp", "marketplaces") { return .pluginCache }
        if components.contains(".claude") || components.contains(".codex") {
            return .other
        }
        return .none
    }

    /// Resolves a `gitdir:` target (absolute or relative to the working tree).
    nonisolated static func resolveTarget(_ target: String, relativeTo directory: URL) -> URL {
        if target.hasPrefix("/") { return URL(fileURLWithPath: target).standardizedFileURL }
        if target.hasPrefix("~") {
            return URL(fileURLWithPath: (target as NSString).expandingTildeInPath).standardizedFileURL
        }
        return directory.appendingPathComponent(target).standardizedFileURL
    }

    nonisolated static func readHead(gitDir: URL, commonDir: URL, fileManager: FileManager = .default)
        -> (commit: String?, branch: String?, detached: Bool)
    {
        guard let text = try? String(contentsOf: gitDir.appendingPathComponent("HEAD"), encoding: .utf8) else {
            return (nil, nil, false)
        }
        let head = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if head.hasPrefix("ref:") {
            let ref = head.dropFirst(4).trimmingCharacters(in: .whitespaces)
            guard ref.hasPrefix("refs/"), !ref.contains("..") else { return (nil, nil, false) }
            let branch = ref.hasPrefix("refs/heads/") ? String(ref.dropFirst("refs/heads/".count)) : ref
            let commit = readRef(ref, gitDir: gitDir, commonDir: commonDir, fileManager: fileManager)
            return (commit, branch, false)
        }
        return (head.isEmpty ? nil : head, nil, true)
    }

    private nonisolated static func readRef(
        _ ref: String, gitDir: URL, commonDir: URL, fileManager: FileManager
    ) -> String? {
        for base in [gitDir, commonDir] {
            let url = base.appendingPathComponent(ref)
            if let text = try? String(contentsOf: url, encoding: .utf8) {
                let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !value.isEmpty { return value }
            }
        }
        return nil
    }

    nonisolated static func readCommonDir(gitDir: URL, fileManager: FileManager = .default) -> URL {
        let commondirFile = gitDir.appendingPathComponent("commondir")
        if let text = try? String(contentsOf: commondirFile, encoding: .utf8) {
            let rel = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !rel.isEmpty {
                return resolveTarget(rel, relativeTo: gitDir)
            }
        }
        return gitDir
    }

    /// Reads the `origin` remote URL from a Git config file (no credentials kept).
    nonisolated static func readRemote(configURL: URL, fileManager: FileManager = .default) -> String? {
        guard let text = try? String(contentsOf: configURL, encoding: .utf8) else { return nil }
        var inOrigin = false
        for rawLine in text.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") {
                inOrigin = line.lowercased().hasPrefix("[remote \"origin\"]")
                continue
            }
            if inOrigin, line.lowercased().hasPrefix("url") {
                let parts = line.split(separator: "=", maxSplits: 1)
                if parts.count == 2 {
                    return parts[1].trimmingCharacters(in: .whitespaces)
                }
            }
        }
        return nil
    }

    /// Preserve newlines in paths from the NUL-delimited read-only Git query.
    nonisolated static func parseStatus(_ output: String) -> GitStatusCounts? {
        guard output.isEmpty || output.last == "\0" else { return nil }
        var counts = GitStatusCounts()
        for line in output.split(separator: "\0") {
            guard line.count > 3, line.dropFirst(2).first == " " else { return nil }
            let chars = Array(line.prefix(2))
            let x = chars[0], y = chars[1]
            if x == "?" && y == "?" { counts.untracked += 1; continue }
            if x == "!" && y == "!" { counts.ignored += 1; continue }
            if (x == "U" || y == "U") || (x == "A" && y == "A") || (x == "D" && y == "D") {
                counts.conflicts += 1; continue
            }
            if x == "R" || y == "R" { counts.renamed += 1 }
            if x == "D" || y == "D" { counts.deleted += 1 }
            if x == "A" || y == "A" { counts.added += 1 }
            if x == "M" || y == "M" || x == "T" || y == "T" { counts.modified += 1 }
        }
        return counts
    }
}
