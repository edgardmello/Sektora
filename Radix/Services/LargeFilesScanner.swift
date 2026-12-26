import Foundation

nonisolated struct LargeFileEntry: Equatable, Identifiable, Sendable {
    let url: URL
    let name: String
    let allocatedSize: Int64
    let modifiedAt: Date?
    var preview: CleanupPreview?

    nonisolated init(url: URL, name: String, allocatedSize: Int64, modifiedAt: Date?) {
        self.url = url
        self.name = name
        self.allocatedSize = allocatedSize
        self.modifiedAt = modifiedAt
    }

    nonisolated var id: URL { url }
}

/// Finds the biggest regular files under the given roots. Hidden files and
/// symbolic links are skipped; package contents are traversed so large disk
/// images inside bundles are still reported.
nonisolated enum LargeFilesScanner {
    @concurrent
    nonisolated static func scan(
        roots: [URL] = [FileManager.default.homeDirectoryForCurrentUser],
        minimumSize: Int64,
        exclusions: CleanScanExclusions = .virtualMachines(),
        progress: (@Sendable (Int) -> Void)? = nil
    ) async throws -> [LargeFileEntry] {
        try await inventory(roots: roots, minimumSize: minimumSize, exclusions: exclusions, progress: progress).entries
    }

    struct Inventory: Sendable {
        var entries: [LargeFileEntry]
        let reclaim: CleanReclaimIndex
        let isIncomplete: Bool
    }

    /// The table and the selection estimate reuse the same file attributes.
    @concurrent
    static func inventory(
        roots: [URL] = [FileManager.default.homeDirectoryForCurrentUser],
        minimumSize: Int64,
        exclusions: CleanScanExclusions = .virtualMachines(),
        policy: TrashSafetyPolicy? = nil,
        progress: (@Sendable (Int) -> Void)? = nil
    ) async throws -> Inventory {
        let policy = policy ?? .liveForMutation()
        var entries: [LargeFileEntry] = []
        var reclaims: [URL: ItemReclaim] = [:]
        var examined = 0
        var incomplete = false
        for root in CleanReclaimIndex.nonOverlapping(exclusions.allowedRoots(roots), url: { $0 }) {
            try Task.checkCancellation()
            try CleanTreeWalker.walk(root, skipsHiddenFiles: true, tick: {
                examined += 1
                if examined % 4096 == 0 {
                    try Task.checkCancellation()
                    progress?(examined)
                }
            }, shouldDescend: { parent, name in
                !exclusions.contains(directoryPath: parent, name: name)
            }, onIncomplete: { incomplete = true }) { file in
                guard file.allocatedSize >= minimumSize else { return }
                let url = file.url
                var entry = LargeFileEntry(
                    url: url, name: url.lastPathComponent, allocatedSize: file.allocatedSize, modifiedAt: file.modifiedAt
                )
                if policy.blockReason(for: url) == nil, !BuildArtifactScanner.hasRepositoryAncestor(url) {
                    entry.preview = CleanupPreview.capture(url)
                }
                if entry.preview != nil {
                    var tally = ReclaimTally()
                    tally.addFile(file)
                    reclaims[url] = tally.finish()
                }
                entries.append(entry)
            }
        }
        try Task.checkCancellation()
        progress?(examined)
        entries.sort { $0.allocatedSize > $1.allocatedSize }
        return Inventory(entries: entries, reclaim: CleanReclaimIndex(reclaims), isIncomplete: incomplete)
    }
}
