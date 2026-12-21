import Foundation

nonisolated struct LargeFileEntry: Equatable, Identifiable, Sendable {
    let url: URL
    let name: String
    let allocatedSize: Int64
    let modifiedAt: Date?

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
        let keys: Set<URLResourceKey> = [
            .totalFileAllocatedSizeKey,
            .fileAllocatedSizeKey,
            .isRegularFileKey,
            .isDirectoryKey,
            .isSymbolicLinkKey,
            .contentModificationDateKey
        ]
        var entries: [LargeFileEntry] = []
        var seenPaths: Set<String> = []
        var examined = 0
        for root in exclusions.allowedRoots(roots) {
            guard let enumerator = FileManager.default.enumerator(
                at: root,
                includingPropertiesForKeys: Array(keys),
                options: [.skipsHiddenFiles],
                errorHandler: { _, _ in true }
            ) else { continue }
            while let fileURL = enumerator.nextObject() as? URL {
                examined += 1
                if examined % 4096 == 0 {
                    try Task.checkCancellation()
                    progress?(examined)
                }
                guard let values = try? fileURL.resourceValues(forKeys: keys) else { continue }
                if values.isSymbolicLink == true {
                    // The enumerator never follows links; skipDescendants() here would skip the next directory.
                    continue
                }
                if values.isDirectory == true && exclusions.contains(fileURL) {
                    enumerator.skipDescendants()
                    continue
                }
                guard values.isRegularFile == true else { continue }
                let size = Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0)
                guard size >= minimumSize else { continue }
                let path = fileURL.standardizedFileURL.path
                guard seenPaths.insert(path).inserted else { continue }
                entries.append(
                    LargeFileEntry(
                        url: fileURL,
                        name: fileURL.lastPathComponent,
                        allocatedSize: size,
                        modifiedAt: values.contentModificationDate
                    )
                )
            }
        }
        progress?(examined)
        entries.sort { $0.allocatedSize > $1.allocatedSize }
        return entries
    }
}