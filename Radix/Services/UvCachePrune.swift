import Foundation

/// Predicts what `uv cache prune` deletes; uv has no dry run. Checked against uv 0.13:
/// directories that are not a current cache bucket, every cached environment, and
/// unpacked archives that no remaining bucket links to.
nonisolated enum UvCachePrune {
    static func prunedDirectories(in cache: URL) -> [URL] {
        let buckets = directories(in: cache)
        // uv versions each bucket ("wheels-v7") and ignores the older ones.
        var newest: [Substring: Int] = [:]
        for bucket in buckets {
            guard let (name, version) = bucketVersion(bucket.lastPathComponent) else { continue }
            newest[name] = max(newest[name] ?? 0, version)
        }
        var pruned: [URL] = []
        var archives: [URL] = []
        var linked: Set<String> = []
        for bucket in buckets {
            guard let (name, version) = bucketVersion(bucket.lastPathComponent), newest[name] == version else {
                pruned.append(bucket)
                continue
            }
            switch name {
            case "environments": pruned += directories(in: bucket)
            case "archive": archives = directories(in: bucket)
            default: linked.formUnion(linkedArchives(in: bucket))
            }
        }
        return pruned + archives.filter { !linked.contains($0.lastPathComponent) }
    }

    /// Space `uv cache prune` frees, counting storage shared with other files as kept.
    static func freedBytes(in cache: URL, tick: () throws -> Void) rethrows -> Int64 {
        var tally = ReclaimTally()
        for directory in prunedDirectories(in: cache) {
            try CleanTreeWalker.walk(directory, tick: tick) { tally.addFile($0) }
        }
        return tally.finish().exclusiveBytes
    }

    private static func bucketVersion(_ name: String) -> (name: Substring, version: Int)? {
        guard let separator = name.range(of: "-v", options: .backwards),
              let version = Int(name[separator.upperBound...]) else { return nil }
        return (name[..<separator.lowerBound], version)
    }

    private static func directories(in parent: URL) -> [URL] {
        let children = (try? FileManager.default.contentsOfDirectory(
            at: parent, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]
        )) ?? []
        return children.filter {
            let values = try? $0.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            return values?.isDirectory == true && values?.isSymbolicLink != true
        }
    }

    /// Names of the archives that links under `bucket` point to.
    private static func linkedArchives(in bucket: URL) -> Set<String> {
        var names: Set<String> = []
        let enumerator = FileManager.default.enumerator(
            at: bucket, includingPropertiesForKeys: [.isSymbolicLinkKey], options: [], errorHandler: { _, _ in true }
        )
        while let url = enumerator?.nextObject() as? URL {
            guard (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true,
                  let target = try? FileManager.default.destinationOfSymbolicLink(atPath: url.path) else { continue }
            let parts = target.split(separator: "/")
            if parts.count >= 2, parts[parts.count - 2].hasPrefix("archive-v") { names.insert(String(parts[parts.count - 1])) }
        }
        return names
    }
}
