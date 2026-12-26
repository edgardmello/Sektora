import Foundation

/// Observed allocation by kind. No bucket grants cleanup permission. The
/// physical estimate comes from the same approved items presented in Clean.
nonisolated struct ProjectSizeBreakdown: Equatable, Sendable {
    let totalAllocated: Int64
    let sources: Int64
    let builds: Int64
    let dependencies: Int64
    let data: Int64
    let isComplete: Bool
    let lastModified: Date?

    nonisolated init(
        totalAllocated: Int64, sources: Int64, builds: Int64,
        dependencies: Int64, data: Int64, isComplete: Bool = true, lastModified: Date? = nil
    ) {
        self.totalAllocated = totalAllocated; self.sources = sources
        self.builds = builds; self.dependencies = dependencies
        self.data = data; self.isComplete = isComplete
        self.lastModified = lastModified
    }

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

    /// Each file belongs to a single working tree. The directory walk stops
    /// at other projects and treats dependencies inside a build as part of it.
    nonisolated static func measure(
        _ repo: URL,
        fileManager: FileManager = .default,
        otherProjects: Set<String> = []
    ) -> ProjectSizeBreakdown {
        var builds: Int64 = 0, dependencies: Int64 = 0, data: Int64 = 0, sources: Int64 = 0
        var complete = true
        var latest: Date?
        let rootMarkers = BuildArtifactScanner.markers(in: repo, fileManager: fileManager)

        func record(_ file: CleanTreeWalker.File) {
            if let date = file.modifiedAt, date > (latest ?? .distantPast) { latest = date }
        }
        func belongsHere(_ parent: String, _ name: String) -> Bool {
            guard !otherProjects.isEmpty else { return true }
            return !otherProjects.contains(parent + "/" + name)
        }
        func count(_ path: String) -> Int64 {
            var result: Int64 = 0
            do {
                try CleanTreeWalker.walk(URL(filePath: path, directoryHint: .isDirectory),
                    tick: { try Task.checkCancellation() }, shouldDescend: belongsHere,
                    onIncomplete: { complete = false }) { file in
                        record(file)
                        result += file.allocatedSize
                    }
            } catch { complete = false }
            return result
        }

        do {
            try CleanTreeWalker.walk(repo, tick: { try Task.checkCancellation() }, shouldDescend: { parent, name in
                guard belongsHere(parent, name) else { return false }
                let path = parent + "/" + name
                if name == ".git" {
                    sources += count(path)
                } else if dataDirectoryNames.contains(name.lowercased()) {
                    data += count(path)
                } else if BuildArtifactScanner.isArtifactDirectoryName(name) {
                    let markers = parent == repo.path ? rootMarkers :
                        BuildArtifactScanner.markers(in: URL(filePath: parent), fileManager: fileManager)
                    switch BuildArtifactScanner.rule(forName: name, markers: markers.isEmpty ? rootMarkers : markers)?.kind {
                    case .dependency: dependencies += count(path)
                    case .output: builds += count(path)
                    case nil: sources += count(path)
                    }
                } else { return true }
                return false
            }, onIncomplete: { complete = false }) { file in
                record(file)
                if dataFileExtensions.contains((file.path as NSString).pathExtension.lowercased()) {
                    data += file.allocatedSize
                } else {
                    sources += file.allocatedSize
                }
            }
        } catch { complete = false }
        return ProjectSizeBreakdown(
            totalAllocated: sources + builds + dependencies + data, sources: sources, builds: builds,
            dependencies: dependencies, data: data, isComplete: complete, lastModified: latest
        )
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
