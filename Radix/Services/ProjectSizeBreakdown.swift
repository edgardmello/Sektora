import Foundation

/// Approximate split of a working tree's allocated size. Builds and dependencies
/// are regenerable; data (databases, documents, uploads, models) must be
/// preserved. `sources` is the remainder. Because APFS can share blocks between
/// clones and snapshots, and parent/child measurements overlap, these numbers
/// are occupied size — NOT a promise of recoverable space.
nonisolated struct ProjectSizeBreakdown: Equatable, Sendable {
    let totalAllocated: Int64
    let sources: Int64
    let builds: Int64
    let dependencies: Int64
    let data: Int64
    let isComplete: Bool

    nonisolated init(
        totalAllocated: Int64, sources: Int64, builds: Int64,
        dependencies: Int64, data: Int64, isComplete: Bool = true
    ) {
        self.totalAllocated = totalAllocated; self.sources = sources
        self.builds = builds; self.dependencies = dependencies
        self.data = data; self.isComplete = isComplete
    }

    /// Regenerable portion. Still subject to APFS block sharing — review before
    /// treating any of it as recoverable.
    nonisolated var regenerable: Int64 { builds + dependencies }
    nonisolated var hasPreservableData: Bool { data > 0 }
}

nonisolated enum ProjectSizeBreakdownMeasurer {
    private static let dataDirectoryNames: Set<String> = [
        "data", "uploads", "models", "documents", "attachments", "storage",
        "volumes", "datasets", "media", "assets-data",
    ]
    private static let dataFileExtensions: Set<String> = [
        "sqlite", "sqlite3", "db", "duckdb", "realm", "mdb",
    ]

    nonisolated static func measure(
        _ repo: URL,
        fileManager: FileManager = .default,
        maxDepth: Int = 8
    ) -> ProjectSizeBreakdown {
        let total = (try? DirectorySizeMeasurer.measure(repo))?.allocatedSize ?? 0
        var builds: Int64 = 0
        var dependencies: Int64 = 0
        var data: Int64 = 0
        var complete = true
        walk(
            repo, depth: 0, project: nil, maxDepth: maxDepth, fileManager: fileManager,
            builds: &builds, dependencies: &dependencies, data: &data, complete: &complete
        )
        let sources = max(0, total - builds - dependencies - data)
        return ProjectSizeBreakdown(
            totalAllocated: total, sources: sources, builds: builds,
            dependencies: dependencies, data: data, isComplete: complete
        )
    }

    private nonisolated static func walk(
        _ directory: URL, depth: Int, project: (root: URL, markers: Set<String>)?,
        maxDepth: Int, fileManager: FileManager,
        builds: inout Int64, dependencies: inout Int64, data: inout Int64, complete: inout Bool
    ) {
        guard depth <= maxDepth, !Task.isCancelled else { return }
        let ownMarkers = BuildArtifactScanner.markers(in: directory, fileManager: fileManager)
        let context = ownMarkers.isEmpty ? project : (root: directory, markers: ownMarkers)

        let children: [URL]
        do {
            children = try fileManager.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: []
            )
        } catch {
            complete = false
            return
        }

        for child in children {
            if Task.isCancelled { return }
            let name = child.lastPathComponent
            if name == ".git" { continue }
            let values = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            if values?.isSymbolicLink == true { continue }
            let isDir = values?.isDirectory == true

            if isDir, let context, let rule = BuildArtifactScanner.rule(forName: name, markers: context.markers) {
                let size = (try? DirectorySizeMeasurer.measure(child))?.allocatedSize ?? 0
                if rule.kind == .output { builds += size } else { dependencies += size }
                continue  // prune regenerable trees
            }

            if isDir, dataDirectoryNames.contains(name.lowercased()) {
                data += (try? DirectorySizeMeasurer.measure(child))?.allocatedSize ?? 0
                continue
            }
            if !isDir, dataFileExtensions.contains(child.pathExtension.lowercased()) {
                data += (try? child.resourceValues(forKeys: [.totalFileAllocatedSizeKey]))?.totalFileAllocatedSize.map(Int64.init) ?? 0
                continue
            }

            if isDir {
                walk(
                    child, depth: depth + 1, project: context, maxDepth: maxDepth,
                    fileManager: fileManager, builds: &builds, dependencies: &dependencies,
                    data: &data, complete: &complete
                )
            }
        }
    }
}

/// Detects a directory that is only a build-output backup (e.g. a folder whose
/// sole top-level content is `target/`), with no Git storage and no project
/// markers. These are review candidates, never auto-removed.
nonisolated struct BuildBackupCandidate: Identifiable, Equatable, Sendable {
    let path: URL
    let allocatedSize: Int64
    let artifactNames: [String]
    let evidence: [String]
    let pendingChecks: [String]
    nonisolated var id: URL { path }
}

nonisolated enum BuildBackupDetector {
    nonisolated static func detect(
        in directory: URL, fileManager: FileManager = .default
    ) -> BuildBackupCandidate? {
        guard let children = try? fileManager.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: []
        ) else { return nil }
        return detect(in: directory, children: children, fileManager: fileManager)
    }

    /// Core check using already-listed children, so a discovery walk can reuse
    /// the same invariant without enumerating the directory twice.
    nonisolated static func detect(
        in directory: URL, children: [URL], fileManager: FileManager = .default
    ) -> BuildBackupCandidate? {
        // Must not be a Git working tree or a live project root.
        if GitRepositoryReader.entry(in: directory, fileManager: fileManager) != nil { return nil }
        if !BuildArtifactScanner.markers(in: directory, fileManager: fileManager).isEmpty { return nil }
        guard !children.isEmpty else { return nil }

        var artifactNames: [String] = []
        for child in children {
            let values = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            if values?.isSymbolicLink == true { return nil }
            guard values?.isDirectory == true else { return nil }  // loose files → not a pure build backup
            let name = child.lastPathComponent
            guard BuildArtifactScanner.isArtifactDirectoryName(name) else { return nil }
            artifactNames.append(name)
        }
        guard !artifactNames.isEmpty else { return nil }

        let size = (try? DirectorySizeMeasurer.measure(directory))?.allocatedSize ?? 0
        return BuildBackupCandidate(
            path: directory,
            allocatedSize: size,
            artifactNames: artifactNames.sorted(),
            evidence: ["Contém apenas artefatos de build (\(artifactNames.joined(separator: ", "))), sem Git nem manifestos de projeto."],
            pendingChecks: ["Confirmar que é um backup dispensável de compilação.", "Verificar se o projeto de origem ainda precisa desses artefatos."]
        )
    }
}
