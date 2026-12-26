import Foundation

nonisolated struct GitDiscoveryResult: Sendable {
    let facts: [GitRepositoryFacts]
    let buildBackups: [BuildBackupCandidate]
    let coverageIssues: [String]
    let examinedDirectories: Int
}

/// Discovers Git working trees under user-chosen roots (including external
/// disks). Bounded depth, never follows symlinks, prunes libraries/caches/builds
/// and dependencies during discovery. Runs off the main actor and is cancellable.
/// Nothing here moves, repairs or deletes anything.
nonisolated enum GitRepositoryScanner {
    private static let skipNames: Set<String> = [
        "library", ".trash", ".spotlight-v100", ".fseventsd", ".documentrevisions-v100",
        ".ds_store", "caches", ".cache", ".npm", ".cargo", ".rustup", ".gradle",
        "node_modules", ".venv", "venv", "pods", "vendor", "__pycache__",
        ".next", ".nuxt", ".output", ".svelte-kit", ".astro", ".turbo", ".parcel-cache",
        ".pytest_cache", ".mypy_cache", ".ruff_cache", "coverage",
    ]

    @concurrent nonisolated static func discover(
        roots: [URL],
        maxDepth: Int = 13,
        fileManager: FileManager = .default,
        measureSizes: Bool = true,
        processes: [SystemProcessInfo] = [],
        statusRunner: (@Sendable (URL) -> GitStatusCounts?)? = nil,
        progress: (@Sendable (Int) -> Void)? = nil
    ) async throws -> GitDiscoveryResult {
        var facts: [GitRepositoryFacts] = []
        var buildBackups: [BuildBackupCandidate] = []
        var coverage: [String] = []
        var examined = 0
        var seen: Set<String> = []

        for root in CleanDevRoots.normalized(roots.map(\.path)) {
            try Task.checkCancellation()
            guard ArtifactGitProbe.verifiedPath(root) != nil, !CleanupSafety.blocksProject(root),
                  !root.pathComponents.contains(where: BuildArtifactScanner.isArtifactDirectoryName) else {
                coverage.append(String(localized: "Disconnected or unavailable root: \(root.path)"))
                continue
            }
            walk(
                root, depth: 0, maxDepth: maxDepth, fileManager: fileManager,
                statusRunner: statusRunner, progress: progress,
                seen: &seen, facts: &facts, buildBackups: &buildBackups,
                coverage: &coverage, examined: &examined
            )
            progress?(examined)
        }
        let paths = Set(facts.map { $0.path.path })
        let executables = Set(processes.map(\.executablePath).filter { !$0.isEmpty }.map {
            CleanupSafety.canonical(URL(filePath: $0, directoryHint: .notDirectory))
        })
        for index in facts.indices {
            try Task.checkCancellation()
            let path = facts[index].path
            if measureSizes {
                facts[index].size = ProjectSizeBreakdownMeasurer.measure(
                    path, fileManager: fileManager, otherProjects: paths
                )
            }
            facts[index].volumeName = try? path.resourceValues(forKeys: [.volumeNameKey]).volumeName
            let prefix = CleanupSafety.canonical(path) + "/"
            facts[index].observedActivity = executables.contains { $0.hasPrefix(prefix) }
        }
        try Task.checkCancellation()
        return GitDiscoveryResult(
            facts: facts, buildBackups: buildBackups,
            coverageIssues: coverage, examinedDirectories: examined
        )
    }

    private nonisolated static func walk(
        _ directory: URL, depth: Int, maxDepth: Int, fileManager: FileManager,
        statusRunner: (@Sendable (URL) -> GitStatusCounts?)?, progress: (@Sendable (Int) -> Void)?,
        seen: inout Set<String>, facts: inout [GitRepositoryFacts],
        buildBackups: inout [BuildBackupCandidate],
        coverage: inout [String], examined: inout Int
    ) {
        guard !Task.isCancelled else { return }
        guard depth <= maxDepth else {
            coverage.append(String(localized: "Discovery depth limit: \(directory.path)"))
            return
        }
        guard seen.insert(CleanupSafety.canonical(directory)).inserted else { return }
        examined += 1
        if examined.isMultiple(of: 100) { progress?(examined) }

        let children: [URL]
        do {
            children = try fileManager.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: []
            )
        } catch {
            coverage.append(String(localized: "Access denied: \(directory.path)"))
            return
        }

        if children.contains(where: { $0.lastPathComponent == ".git" }) {
            if let entry = GitRepositoryReader.entry(in: directory, fileManager: fileManager) {
                facts.append(readFacts(at: directory, entry: entry, fileManager: fileManager, statusRunner: statusRunner))
            } else {
                facts.append(GitRepositoryFacts(
                    path: directory, kind: .unknown, toolOwner: GitRepositoryReader.toolOwner(for: directory),
                    accessError: String(localized: "Git metadata could not be verified.")
                ))
            }
        } else if workingFolder(directory, depth: depth, children: children) {
            facts.append(GitRepositoryFacts(path: directory, kind: .workingFolder,
                                            toolOwner: GitRepositoryReader.toolOwner(for: directory)))
        } else if let backup = BuildBackupDetector.detect(
            in: directory, children: children, fileManager: fileManager
        ) {
            buildBackups.append(backup)
        }

        for child in children {
            if Task.isCancelled { return }
            let name = child.lastPathComponent
            if name == ".git" { continue }
            let lower = name.lowercased()
            if skipNames.contains(lower) || CleanupSafety.reservedName(lower)
                || BuildArtifactScanner.isArtifactDirectoryName(name) { continue }
            guard let values = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else {
                coverage.append(String(localized: "Access denied: \(child.path)"))
                continue
            }
            guard values.isDirectory == true, values.isSymbolicLink == false else { continue }
            walk(
                child, depth: depth + 1, maxDepth: maxDepth, fileManager: fileManager,
                statusRunner: statusRunner, progress: progress,
                seen: &seen, facts: &facts, buildBackups: &buildBackups,
                coverage: &coverage, examined: &examined
            )
        }
    }

    private static func workingFolder(_ directory: URL, depth: Int, children: [URL]) -> Bool {
        let parent = directory.deletingLastPathComponent()
        let name = directory.lastPathComponent.lowercased()
        guard !name.hasPrefix(".") else { return false }
        if parent.lastPathComponent.lowercased() == "orca" {
            return !["workspaces", "projects"].contains(name)
        }
        if parent.path.lowercased().hasSuffix("/orca/projects") { return true }
        if parent.deletingLastPathComponent().path.lowercased().hasSuffix("/orca/workspaces") { return true }
        // An independently chosen non-Git project can still have original work.
        return depth == 0 && children.contains { BuildArtifactScanner.markerFiles.contains($0.lastPathComponent) }
    }

    private nonisolated static func readFacts(
        at directory: URL, entry: GitRepositoryReader.GitEntry, fileManager: FileManager,
        statusRunner: (@Sendable (URL) -> GitStatusCounts?)?
    ) -> GitRepositoryFacts {
        let toolOwner = GitRepositoryReader.toolOwner(for: directory)
        var gitDir: URL?
        var commonDir: URL?
        var linkTarget: URL?
        var linkExists = true
        var head: (commit: String?, branch: String?, detached: Bool) = (nil, nil, false)
        var remote: String?
        var accessError: String?
        var kind: GitCopyKind = .unknown

        switch entry {
        case .directory(let dir):
            kind = .clone
            gitDir = dir
            commonDir = dir
            head = GitRepositoryReader.readHead(gitDir: dir, commonDir: dir, fileManager: fileManager)
            remote = GitRepositoryReader.readRemote(configURL: dir.appendingPathComponent("config"), fileManager: fileManager)
        case .file(let target):
            let resolved = GitRepositoryReader.resolveTarget(target, relativeTo: directory)
            linkTarget = resolved
            kind = GitRepositoryReader.classify(entry, resolvedGitDir: resolved)
            linkExists = ArtifactGitProbe.verifiedPath(resolved) != nil
            if linkExists && kind == .worktree {
                let backlink = resolved.appendingPathComponent("gitdir")
                let common = GitRepositoryReader.readCommonDir(gitDir: resolved, fileManager: fileManager)
                let target = ArtifactGitProbe.verifiedPath(backlink).flatMap { _ in
                    try? String(contentsOf: backlink, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
                }
                if let target, let source = ArtifactGitProbe.verifiedPath(directory.appendingPathComponent(".git")),
                   let commonPath = ArtifactGitProbe.verifiedPath(common), commonPath.hasSuffix("/.git") {
                    linkExists = ArtifactGitProbe.verifiedPath(GitRepositoryReader.resolveTarget(target, relativeTo: resolved)) == source
                        && ArtifactGitProbe.verifiedPath(resolved.deletingLastPathComponent().deletingLastPathComponent()) == commonPath
                } else { linkExists = false }
            }
            if linkExists && kind != .unknown {
                gitDir = resolved
                commonDir = GitRepositoryReader.readCommonDir(gitDir: resolved, fileManager: fileManager)
                head = GitRepositoryReader.readHead(gitDir: resolved, commonDir: commonDir ?? resolved, fileManager: fileManager)
                remote = GitRepositoryReader.readRemote(
                    configURL: (commonDir ?? resolved).appendingPathComponent("config"), fileManager: fileManager
                )
            } else {
                accessError = fileManager.fileExists(atPath: resolved.path)
                    ? String(localized: "Git metadata could not be verified.")
                    : String(localized: "Broken Git reference: the path \(resolved.path) does not exist.")
            }
        }

        let status = accessError == nil ? statusRunner?(directory) : nil
        if statusRunner != nil, status == nil, accessError == nil {
            accessError = String(localized: "Git status not obtained for this copy.")
        }
        let sanitizedRemote = remote?.split(whereSeparator: { $0 == "?" || $0 == "#" }).first.map(String.init)
        return GitRepositoryFacts(
            path: directory, kind: kind, toolOwner: toolOwner,
            headCommit: head.commit, branch: head.branch, isDetached: head.detached,
            remoteRaw: nil, remoteNormalized: GitRemoteNormalizer.normalize(sanitizedRemote),
            gitDir: gitDir, commonDir: commonDir,
            worktreeLinkTarget: linkTarget, worktreeLinkExists: linkExists,
            status: status, uniqueCommitCount: nil,
            lastCommitDate: nil, accessError: accessError
        )
    }

    /// Real status runner: one `git status --porcelain` call per working tree.
    /// Kept separate so tests inject deterministic counts instead of processes.
    nonisolated static func gitStatusRunner() -> @Sendable (URL) -> GitStatusCounts? {
        { url in
            guard let data = ReadOnlyGit.status(url), let text = String(data: data, encoding: .utf8)
            else { return nil }
            return GitRepositoryReader.parseStatus(text)
        }
    }
}
