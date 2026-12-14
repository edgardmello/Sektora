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

    nonisolated static func discover(
        roots: [URL],
        maxDepth: Int = 13,
        fileManager: FileManager = .default,
        measureSizes: Bool = true,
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
            guard fileManager.fileExists(atPath: root.path) else {
                coverage.append(String(localized: "Disconnected or unavailable root: \(root.path)"))
                continue
            }
            walk(
                root, depth: 0, maxDepth: maxDepth, fileManager: fileManager,
                measureSizes: measureSizes, statusRunner: statusRunner,
                seen: &seen, facts: &facts, buildBackups: &buildBackups,
                coverage: &coverage, examined: &examined
            )
            progress?(examined)
        }
        return GitDiscoveryResult(
            facts: facts, buildBackups: buildBackups,
            coverageIssues: coverage, examinedDirectories: examined
        )
    }

    private nonisolated static func walk(
        _ directory: URL, depth: Int, maxDepth: Int, fileManager: FileManager,
        measureSizes: Bool, statusRunner: (@Sendable (URL) -> GitStatusCounts?)?,
        seen: inout Set<String>, facts: inout [GitRepositoryFacts],
        buildBackups: inout [BuildBackupCandidate],
        coverage: inout [String], examined: inout Int
    ) {
        guard depth <= maxDepth, !Task.isCancelled else { return }
        let key = directory.path.lowercased()
        guard !seen.contains(key) else { return }
        seen.insert(key)
        examined += 1

        let entry = GitRepositoryReader.entry(in: directory, fileManager: fileManager)
        if let entry {
            facts.append(readFacts(
                at: directory, entry: entry, fileManager: fileManager,
                measureSizes: measureSizes, statusRunner: statusRunner
            ))
            // Continue descending to find nested worktrees/submodules, but the
            // walk below still prunes build/dependency trees.
        }

        let children: [URL]
        do {
            children = try fileManager.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: []
            )
        } catch {
            coverage.append(String(localized: "Access denied: \(directory.path)"))
            return
        }

        // A non-repo directory made only of build artifacts is a backup candidate.
        if entry == nil, let backup = BuildBackupDetector.detect(
            in: directory, children: children, fileManager: fileManager
        ) {
            buildBackups.append(backup)
        }

        for child in children {
            if Task.isCancelled { return }
            let name = child.lastPathComponent
            if name == ".git" { continue }
            let lower = name.lowercased()
            if skipNames.contains(lower) || BuildArtifactScanner.isArtifactDirectoryName(name) { continue }
            let values = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            if values?.isSymbolicLink == true { continue }
            guard values?.isDirectory == true else { continue }
            walk(
                child, depth: depth + 1, maxDepth: maxDepth, fileManager: fileManager,
                measureSizes: measureSizes, statusRunner: statusRunner,
                seen: &seen, facts: &facts, buildBackups: &buildBackups,
                coverage: &coverage, examined: &examined
            )
        }
    }

    private nonisolated static func readFacts(
        at directory: URL, entry: GitRepositoryReader.GitEntry, fileManager: FileManager,
        measureSizes: Bool, statusRunner: (@Sendable (URL) -> GitStatusCounts?)?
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
            linkExists = fileManager.fileExists(atPath: resolved.path)
            kind = GitRepositoryReader.classify(entry, resolvedGitDir: resolved)
            if linkExists {
                gitDir = resolved
                commonDir = GitRepositoryReader.readCommonDir(gitDir: resolved, fileManager: fileManager)
                head = GitRepositoryReader.readHead(gitDir: resolved, commonDir: commonDir ?? resolved, fileManager: fileManager)
                remote = GitRepositoryReader.readRemote(
                    configURL: (commonDir ?? resolved).appendingPathComponent("config"), fileManager: fileManager
                )
            } else {
                accessError = String(localized: "Broken Git reference: the path \(resolved.path) does not exist.")
            }
        }

        let size = measureSizes ? ProjectSizeBreakdownMeasurer.measure(directory, fileManager: fileManager) : nil
        return GitRepositoryFacts(
            path: directory, kind: kind, toolOwner: toolOwner,
            headCommit: head.commit, branch: head.branch, isDetached: head.detached,
            remoteRaw: remote, remoteNormalized: GitRemoteNormalizer.normalize(remote),
            gitDir: gitDir, commonDir: commonDir,
            worktreeLinkTarget: linkTarget, worktreeLinkExists: linkExists,
            status: statusRunner?(directory), uniqueCommitCount: nil,
            lastCommitDate: nil, size: size, accessError: accessError
        )
    }

    /// Real status runner: one `git status --porcelain` call per working tree.
    /// Kept separate so tests inject deterministic counts instead of processes.
    nonisolated static func gitStatusRunner() -> @Sendable (URL) -> GitStatusCounts? {
        { url in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.arguments = ["-C", url.path, "status", "--porcelain=v1", "--ignored=traditional"]
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            do { try process.run() } catch { return nil }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return nil }
            guard let text = String(data: data, encoding: .utf8) else { return nil }
            return GitRepositoryReader.parseStatus(text)
        }
    }
}
