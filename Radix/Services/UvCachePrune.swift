import Foundation

/// Predicts what `uv cache prune` deletes; uv has no dry run. Checked against uv 0.13:
/// directories that are not a current cache bucket, every cached environment, and
/// unpacked archives that no remaining bucket links to.
nonisolated enum UvCachePrune {
    /// The native cleaner removes unknown buckets too. Reject a mixed root even
    /// if a caller labels it as the uv cache.
    static func isRecognizedCache(_ root: URL) -> Bool {
        guard let children = try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
        ) else { return false }
        let allowedBuckets: Set<Substring> = [
            "archive", "builds", "environments", "flat-index", "git", "interpreter",
            "sdists", "simple", "wheels", "python", "metadata", "index"
        ]
        var foundBucket = false
        for child in children {
            guard let values = try? child.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]),
                  values.isSymbolicLink == false else { return false }
            let name = child.lastPathComponent
            if values.isRegularFile == true {
                guard [".lock", ".gitignore", "CACHEDIR.TAG"].contains(name) else { return false }
            } else {
                guard values.isDirectory == true, let (bucket, version) = bucketVersion(name),
                      version >= 0, allowedBuckets.contains(bucket) else { return false }
                foundBucket = true
            }
        }
        guard foundBucket else { return false }
        let signature = Data("Signature: 8a477f597d28d172789f06886806bc55".utf8)
        return ArtifactContents.readFile(root.appendingPathComponent("CACHEDIR.TAG"), limit: signature.count, prefix: true) == signature
    }

    static func prunedDirectories(in cache: URL) -> [URL] {
        plan(cache) ?? []
    }

    private static func plan(_ cache: URL) -> [URL]? {
        guard let buckets = directories(in: cache) else { return nil }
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
            case "environments":
                guard let entries = directories(in: bucket) else { return nil }
                pruned += entries
            case "archive":
                guard let entries = directories(in: bucket) else { return nil }
                archives = entries
            default:
                guard let names = linkedArchives(in: bucket) else { return nil }
                linked.formUnion(names)
            }
        }
        return pruned + archives.filter { !linked.contains($0.lastPathComponent) }
    }

    /// Space `uv cache prune` frees, counting storage shared with other files as kept.
    static func freedBytes(in cache: URL, tick: () throws -> Void) rethrows -> Int64? {
        guard let directories = plan(cache) else { return nil }
        var tally = ReclaimTally()
        var incomplete = false
        for directory in directories {
            try CleanTreeWalker.walk(directory, tick: tick, onIncomplete: { incomplete = true }) { tally.addFile($0) }
        }
        let result = tally.finish()
        return incomplete || result.isPartial ? nil : result.exclusiveBytes
    }

    private static func bucketVersion(_ name: String) -> (name: Substring, version: Int)? {
        guard let separator = name.range(of: "-v", options: .backwards),
              let version = Int(name[separator.upperBound...]) else { return nil }
        return (name[..<separator.lowerBound], version)
    }

    private static func directories(in parent: URL) -> [URL]? {
        guard let children = try? FileManager.default.contentsOfDirectory(
            at: parent, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]
        ) else { return nil }
        return try? children.filter {
            try Task.checkCancellation()
            let values = try $0.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            return values.isDirectory == true && values.isSymbolicLink == false
        }
    }

    /// Names of the archives that links under `bucket` point to.
    private static func linkedArchives(in bucket: URL) -> Set<String>? {
        var names: Set<String> = []
        var failed = false
        guard let enumerator = FileManager.default.enumerator(
            at: bucket, includingPropertiesForKeys: [.isSymbolicLinkKey], options: [],
            errorHandler: { _, _ in failed = true; return false }
        ) else { return nil }
        while let url = enumerator.nextObject() as? URL {
            guard !Task.isCancelled, let isLink = try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink
            else { return nil }
            guard isLink else { continue }
            guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: url.path) else { return nil }
            let parts = target.split(separator: "/")
            if parts.count >= 2, parts[parts.count - 2].hasPrefix("archive-v") { names.insert(String(parts[parts.count - 1])) }
        }
        return failed ? nil : names
    }
}
