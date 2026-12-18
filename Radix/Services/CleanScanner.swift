import CryptoKit
import Foundation

/// How much caution a clean category deserves. Mirrors the three risk groups
/// used by mainstream Mac cleaners: regenerable data, personal files, and
/// data that cannot be recreated.
nonisolated enum CleanRisk: String, CaseIterable, Comparable, Sendable {
    case safe
    case review
    case care

    nonisolated private var order: Int {
        switch self {
        case .safe: 0
        case .review: 1
        case .care: 2
        }
    }

    nonisolated static func < (lhs: CleanRisk, rhs: CleanRisk) -> Bool {
        lhs.order < rhs.order
    }
}

nonisolated enum CleanCategoryID: String, CaseIterable, Sendable {
    case userCaches
    case browserCodeSignClones
    case xdgCaches
    case browserCaches
    case systemLogs
    case xcodeDerivedData
    case packageCaches
    case oldDownloads
    case duplicateDownloads
    case largeOldFiles
    case duplicateFiles
    case iosBackups
    case xcodeArchives
    case dockerData
    case buildArtifacts
    case dependencies
    case trackedBuildOutput

    nonisolated var risk: CleanRisk {
        switch self {
        case .userCaches, .browserCodeSignClones, .xdgCaches, .browserCaches, .systemLogs, .xcodeDerivedData, .packageCaches, .buildArtifacts:
            .safe
        case .oldDownloads, .duplicateDownloads, .largeOldFiles, .duplicateFiles, .dependencies, .trackedBuildOutput:
            .review
        case .iosBackups, .xcodeArchives, .dockerData:
            .care
        }
    }

    /// Categories whose items are grouped by project root in the UI.
    nonisolated var isBuildCategory: Bool {
        self == .buildArtifacts || self == .dependencies || self == .trackedBuildOutput
    }
}

nonisolated struct CleanItem: Equatable, Identifiable, Sendable {
    let url: URL
    let name: String
    let allocatedSize: Int64
    let modifiedAt: Date?
    let category: CleanCategoryID
    /// Project root that owns this build artifact/dependency (nil for other categories).
    let projectRoot: URL?
    /// Short technical label for the artifact kind (e.g. "Rust/Maven target").
    let detail: String?
    let cleanupCommand: CacheCleanup?
    /// For browser clones: why it cannot be removed now (nil = removable).
    let codeSignBlock: CodeSignCloneBlock?
    var canTrash: Bool {
        cleanupCommand == nil && !deletesPermanently && category != .dockerData && category != .packageCaches
    }
    /// Regenerable copies removed permanently (the Trash would free nothing).
    var deletesPermanently: Bool { category == .browserCodeSignClones }

    nonisolated init(
        url: URL, name: String, allocatedSize: Int64, modifiedAt: Date?,
        category: CleanCategoryID, projectRoot: URL? = nil, detail: String? = nil,
        cleanupCommand: CacheCleanup? = nil, codeSignBlock: CodeSignCloneBlock? = nil
    ) {
        self.url = url
        self.name = name
        self.allocatedSize = allocatedSize
        self.modifiedAt = modifiedAt
        self.category = category
        self.projectRoot = projectRoot
        self.detail = detail
        self.cleanupCommand = cleanupCommand
        self.codeSignBlock = codeSignBlock
    }

    nonisolated var id: URL { url }
}

nonisolated struct CleanCategoryResult: Sendable {
    let id: CleanCategoryID
    let items: [CleanItem]

    nonisolated var totalSize: Int64 { items.reduce(0) { $0 + $1.allocatedSize } }
    nonisolated var risk: CleanRisk { id.risk }
}

/// Full clean scan output: the risk-grouped categories plus any build tools
/// detected running (used to warn before cleaning regenerable build output).
nonisolated struct CleanScanResult: Sendable {
    let categories: [CleanCategoryResult]
    let runningBuildTools: [String]
    /// Space each item frees, measured during the scan. Docker data has no estimate.
    var reclaim: CleanReclaimIndex = .empty
}

/// Scans well-known regenerable and personal data locations and groups them
/// into clean categories. Tool caches are cleaned separately —
/// nothing here deletes directly. Directory items carry their full recursive
/// size so caches can be reviewed one app at a time.
nonisolated enum CleanScanner {
    /// Downloads older than this are offered in the "review" group.
    nonisolated static let oldDownloadAge: TimeInterval = 90 * 24 * 60 * 60

    /// Large-old-files: a personal file must be both older than this…
    nonisolated static let largeFileAge: TimeInterval = 180 * 24 * 60 * 60
    /// …and larger than this (allocated bytes) to be offered for review.
    nonisolated static let largeFileSize: Int64 = 100 * 1024 * 1024

    /// Extended duplicates only consider files at least this large, so tiny
    /// files are never hashed across developer roots.
    nonisolated static let duplicateFileMinSize: Int64 = 1 * 1024 * 1024

    /// Cache folders under ~/Library/Caches that belong to dedicated
    /// categories (browsers, package managers) and must not be double-counted
    /// in user caches.
    nonisolated static let reservedCachePrefixes = [
        "Google/Chrome", "com.apple.Safari", "Firefox", "BraveSoftware",
        "company.thebrowser.Browser", "com.microsoft.edgemac",
        "Yarn", "Homebrew", "pip"
    ]

    private nonisolated static let packageCachePaths = [
        ".npm/_cacache", ".npm/_npx", ".cache/uv", ".bun/install/cache",
        "Library/Caches/Yarn", "Library/Caches/Homebrew", "Library/Caches/pip",
        "Library/pnpm/store", ".yarn/berry/cache", ".cargo/registry",
        ".gradle/caches", ".m2/repository", "go/pkg/mod"
    ]

    // Reserve the whole top-level folder even when a catalog entry owns only a subtree.
    private nonisolated static let reservedXDGNames: Set<String> = {
        let paths = packageCachePaths + AIToolCatalog.tools.flatMap(\.locations).map(\.path)
        return Set(paths.compactMap { path in
            guard path.hasPrefix(".cache/") else { return nil }
            return path.dropFirst(".cache/".count).split(separator: "/").first?.lowercased()
        })
    }()

    @concurrent
    nonisolated static func scan(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        now: Date = Date(),
        devRoots: [URL] = [],
        processes: [SystemProcessInfo]? = nil,
        codeSignCloneRoot: URL? = nil,
        progress: (@Sendable (Int) -> Void)? = nil
    ) async throws -> CleanScanResult {
        var examined = 0
        let tick: () throws -> Void = {
            examined += 1
            if examined % 4096 == 0 {
                try Task.checkCancellation()
                progress?(examined)
            }
        }

        var reclaims: [URL: ItemReclaim] = [:]
        let record: (URL, ItemReclaim) -> Void = { reclaims[$0] = $1 }

        let caches = home.appendingPathComponent("Library/Caches")
        var results: [CleanCategoryResult] = []

        // User caches: one item per top-level entry, minus reserved folders.
        var userCacheItems: [CleanItem] = []
        for child in immediateChildren(of: caches) {
            let relative = child.lastPathComponent
            let reserved = reservedCachePrefixes.contains { prefix in
                if relative == prefix { return true }
                guard prefix.hasPrefix(relative + "/") else { return false }
                return FileManager.default.fileExists(atPath: caches.appendingPathComponent(prefix).path)
            }
            if reserved { continue }
            if let item = try makeItem(child, category: .userCaches, tick: tick, record: record) {
                userCacheItems.append(item)
            }
        }
        results.append(CleanCategoryResult(id: .userCaches, items: sorted(userCacheItems)))

        if let codeSignCloneRoot {
            results.append(codeSignCloneCategory(root: codeSignCloneRoot, processes: processes, now: now, record: record))
        }

        var xdgItems: [CleanItem] = []
        let xdgRoot = home.appendingPathComponent(".cache")
        let scanXDG = (try? xdgRoot.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == false
        let xdgChildren = scanXDG ? try? FileManager.default.contentsOfDirectory(
            at: xdgRoot,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]
        ) : nil
        for child in xdgChildren ?? [] {
            guard !reservedXDGNames.contains(child.lastPathComponent.lowercased()),
                  let values = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  values.isSymbolicLink == false, values.isDirectory == true
            else { continue }
            if let item = try makeItem(child, category: .xdgCaches, tick: tick, record: record) {
                xdgItems.append(item)
            }
        }
        results.append(CleanCategoryResult(id: .xdgCaches, items: sorted(xdgItems)))

        // Browser caches: one item per browser cache root.
        var browserItems: [CleanItem] = []
        for prefix in reservedCachePrefixes.prefix(6) {
            let root = caches.appendingPathComponent(prefix)
            if let item = try makeItem(root, category: .browserCaches, tick: tick, record: record) {
                browserItems.append(item)
            }
        }
        results.append(CleanCategoryResult(id: .browserCaches, items: sorted(browserItems)))

        results.append(try directoryCategory(.systemLogs, roots: [home.appendingPathComponent("Library/Logs")], tick: tick, record: record))
        results.append(try directoryCategory(.xcodeDerivedData, roots: [home.appendingPathComponent("Library/Developer/Xcode/DerivedData")], tick: tick, record: record))

        // Package manager caches: each root is a single regenerable item.
        var packageItems: [CleanItem] = []
        for path in packageCachePaths {
            if !scanXDG && path.hasPrefix(".cache/") { continue }
            let command: CacheCleanup? = switch path {
            case ".npm/_cacache": .npm
            case ".npm/_npx": .npx
            case ".cache/uv": .uv
            case "Library/Caches/Homebrew": .brew
            default: nil
            }
            let root = home.appendingPathComponent(path)
            if let item = try makeItem(root, category: .packageCaches, command: command, tick: tick, record: record) {
                packageItems.append(item)
            }
        }
        results.append(CleanCategoryResult(id: .packageCaches, items: sorted(packageItems)))

        let downloads = home.appendingPathComponent("Downloads")
        let downloadFiles = try regularFiles(under: downloads, tick: tick)
        let cutoff = now.addingTimeInterval(-oldDownloadAge)
        let oldItems = downloadFiles
            .filter { ($0.modifiedAt ?? now) < cutoff }
            .map { fileItem($0, category: .oldDownloads, record: record) }
        results.append(CleanCategoryResult(id: .oldDownloads, items: sorted(oldItems)))
        let duplicateDownloadItems = try duplicateItems(in: downloadFiles, category: .duplicateDownloads, tick: tick, record: record)
        results.append(CleanCategoryResult(id: .duplicateDownloads, items: duplicateDownloadItems))

        results.append(try directoryCategory(.iosBackups, roots: [home.appendingPathComponent("Library/Application Support/MobileSync/Backup")], tick: tick, record: record))

        // Xcode nests archives in date folders; list the archives themselves.
        var archiveItems: [CleanItem] = []
        let archivesRoot = home.appendingPathComponent("Library/Developer/Xcode/Archives")
        for child in immediateChildren(of: archivesRoot) {
            if child.pathExtension == "xcarchive" {
                if let item = try makeItem(child, category: .xcodeArchives, tick: tick, record: record) {
                    archiveItems.append(item)
                }
            } else {
                for archive in immediateChildren(of: child) {
                    if let item = try makeItem(archive, category: .xcodeArchives, tick: tick, record: record) {
                        archiveItems.append(item)
                    }
                }
            }
        }
        results.append(CleanCategoryResult(id: .xcodeArchives, items: sorted(archiveItems)))

        let (vms, orbData) = CleanScanExclusions.vmRoots(home: home)
        var dockerItems = try immediateChildren(of: vms).compactMap {
            try makeItem($0, category: .dockerData, command: .docker, tick: tick, record: record)
        }
        let image = orbData.appendingPathComponent("data.img.raw")
        if let item = try makeItem(image, category: .dockerData, command: .orbStack, tick: tick, record: record) {
            dockerItems.append(item)
        }
        results.append(CleanCategoryResult(id: .dockerData, items: sorted(dockerItems)))

        // Build artifacts and dependencies inside user-defined developer roots.
        let exclusions = CleanScanExclusions([vms, orbData] + packageItems.map(\.url))
        var runningTools: [String] = []
        if !devRoots.isEmpty {
            let base = examined
            let builds = try await BuildArtifactScanner.scan(roots: devRoots, processes: processes, exclusions: exclusions) { count in
                progress?(base + count)
            }
            runningTools = builds.runningTools
            reclaims.merge(builds.reclaims) { _, new in new }
            if !builds.output.isEmpty {
                results.append(CleanCategoryResult(id: .buildArtifacts, items: builds.output))
            }
            if !builds.dependencies.isEmpty {
                results.append(CleanCategoryResult(id: .dependencies, items: builds.dependencies))
            }
            if !builds.trackedOutput.isEmpty {
                results.append(CleanCategoryResult(id: .trackedBuildOutput, items: builds.trackedOutput))
            }
        }

        // Large old personal files (>180 days and >100 MB) across developer
        // roots and Downloads. Regenerable build/deps directories are pruned
        // during the walk, and files already offered as old/duplicate downloads
        // are excluded so nothing is counted or trashed twice.
        var alreadyOffered = Set(oldItems.map { $0.url.standardizedFileURL })
        alreadyOffered.formUnion(duplicateDownloadItems.map { $0.url.standardizedFileURL })
        let personalRoots = CleanDevRoots.normalized(devRoots.map(\.path)) + [downloads]
        let largeOld = try largeOldItems(in: personalRoots, now: now, excluding: alreadyOffered, exclusions: exclusions, tick: tick, record: record)
        results.append(CleanCategoryResult(id: .largeOldFiles, items: largeOld))

        // Extended duplicates across the same roots (>=1 MB), keeping the newest
        // copy and excluding files already offered above so nothing counts twice.
        var duplicateExclusions = alreadyOffered
        duplicateExclusions.formUnion(largeOld.map { $0.url.standardizedFileURL })
        let duplicateFiles = try extendedDuplicateItems(in: personalRoots, excluding: duplicateExclusions, exclusions: exclusions, tick: tick, record: record)
        results.append(CleanCategoryResult(id: .duplicateFiles, items: duplicateFiles))

        progress?(examined)
        // Only listed items: a family counts as freeable only when every member is one.
        let listed = Set(results.lazy.flatMap(\.items).map(\.url))
        return CleanScanResult(
            categories: results, runningBuildTools: runningTools,
            reclaim: CleanReclaimIndex(reclaims.filter { listed.contains($0.key) })
        )
    }

    // MARK: - Helpers

    /// `record` receives the space each listed clone frees.
    nonisolated static func codeSignCloneCategory(
        root: URL, processes: [SystemProcessInfo]?, now: Date,
        record: (URL, ItemReclaim) -> Void = { _, _ in }
    ) -> CleanCategoryResult {
        let live = processes ?? SystemProcessList.allProcesses()
        let clones = CodeSignCloneScanner.clones(in: root, estimatingReclaim: true).filter { $0.allocatedSize > 0 }
        let items = clones.map { clone in
            if let reclaim = clone.reclaim { record(clone.url, reclaim) }
            return CleanItem(
                url: clone.url, name: clone.url.lastPathComponent, allocatedSize: clone.allocatedSize,
                modifiedAt: clone.createdAt, category: .browserCodeSignClones, detail: clone.browserBundleID,
                codeSignBlock: CodeSignCloneScanner.blockReason(for: clone, processes: live, now: now)
            )
        }
        return CleanCategoryResult(id: .browserCodeSignClones, items: sorted(items))
    }

    private struct FileRecord {
        let url: URL
        let size: Int64
        let modifiedAt: Date?
    }

    /// Records the space deleting one regular file frees.
    private nonisolated static func recordFile(_ url: URL, size: Int64, _ record: (URL, ItemReclaim) -> Void) {
        var tally = ReclaimTally()
        tally.addFile(at: url, allocatedSize: size)
        record(url, tally.finish())
    }

    /// An item for one regular file, recording the space deleting it frees.
    private nonisolated static func fileItem(
        _ file: FileRecord, category: CleanCategoryID, record: (URL, ItemReclaim) -> Void
    ) -> CleanItem {
        recordFile(file.url, size: file.size, record)
        return CleanItem(url: file.url, name: file.url.lastPathComponent, allocatedSize: file.size, modifiedAt: file.modifiedAt, category: category)
    }

    private nonisolated static func sorted(_ items: [CleanItem]) -> [CleanItem] {
        items.sorted { $0.allocatedSize > $1.allocatedSize }
    }

    private nonisolated static func immediateChildren(of directory: URL) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        )) ?? []
    }

    /// Builds one item for a file or directory, computing the recursive
    /// allocated size for directories. Returns nil for missing paths,
    /// symlinks and empty directories. `record` receives the space the item
    /// frees; Docker data gets no estimate (deleting files inside a VM image
    /// does not shrink the image).
    private nonisolated static func makeItem(
        _ url: URL,
        category: CleanCategoryID,
        command: CacheCleanup? = nil,
        tick: () throws -> Void,
        record: (URL, ItemReclaim) -> Void
    ) throws -> CleanItem? {
        guard let values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .contentModificationDateKey]),
              values.isSymbolicLink != true
        else { return nil }
        if values.isRegularFile == true {
            let size = allocatedFileSize(url)
            guard size > 0 else { return nil }
            if category != .dockerData { recordFile(url, size: size, record) }
            return CleanItem(url: url, name: url.lastPathComponent, allocatedSize: size, modifiedAt: values.contentModificationDate, category: category, cleanupCommand: command)
        }
        var tally: ReclaimTally? = category == .dockerData ? nil : ReclaimTally()
        var total: Int64 = 0
        var newest: Date?
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .contentModificationDateKey]
        if let enumerator = FileManager.default.enumerator(
            at: url, includingPropertiesForKeys: Array(keys),
            options: [], errorHandler: { _, _ in true }
        ) {
            while let fileURL = enumerator.nextObject() as? URL {
                try tick()
                guard let values = try? fileURL.resourceValues(forKeys: keys) else { continue }
                if values.isSymbolicLink == true {
                    // The enumerator never follows links; skipDescendants() here would skip the next directory.
                    continue
                }
                guard values.isRegularFile == true else { continue }
                let size = Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0)
                total += size
                tally?.addFile(at: fileURL, allocatedSize: size)
                if let date = values.contentModificationDate, date > (newest ?? .distantPast) {
                    newest = date
                }
            }
        }
        guard total > 0 else { return nil }
        if let tally { record(url, tally.finish()) }
        return CleanItem(url: url, name: url.lastPathComponent, allocatedSize: total, modifiedAt: newest, category: category, cleanupCommand: command)
    }

    private nonisolated static func allocatedFileSize(_ url: URL) -> Int64 {
        let values = try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey])
        return Int64(values?.totalFileAllocatedSize ?? values?.fileAllocatedSize ?? 0)
    }

    private nonisolated static func directoryCategory(
        _ id: CleanCategoryID,
        roots: [URL],
        tick: () throws -> Void,
        record: (URL, ItemReclaim) -> Void
    ) throws -> CleanCategoryResult {
        var items: [CleanItem] = []
        for root in roots {
            for child in immediateChildren(of: root) {
                if let item = try makeItem(child, category: id, tick: tick, record: record) {
                    items.append(item)
                }
            }
        }
        return CleanCategoryResult(id: id, items: sorted(items))
    }

    private nonisolated static func regularFiles(
        under root: URL,
        tick: () throws -> Void
    ) throws -> [FileRecord] {
        var records: [FileRecord] = []
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .contentModificationDateKey]
        guard let enumerator = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles], errorHandler: { _, _ in true }
        ) else { return records }
        while let fileURL = enumerator.nextObject() as? URL {
            try tick()
            guard let values = try? fileURL.resourceValues(forKeys: keys) else { continue }
            if values.isSymbolicLink == true {
                // The enumerator never follows links; skipDescendants() here would skip the next directory.
                continue
            }
            guard values.isRegularFile == true else { continue }
            let size = Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0)
            guard size > 0 else { continue }
            records.append(FileRecord(url: fileURL, size: size, modifiedAt: values.contentModificationDate))
        }
        return records
    }

    /// Regular files larger than `minSize` under `roots`, walking each tree once
    /// while pruning regenerable build/dependency directories (they belong to
    /// their own categories), never following symlinks, skipping hidden files,
    /// and deduplicating overlapping roots by path.
    private nonisolated static func prunedRegularFiles(
        in roots: [URL],
        minSize: Int64,
        exclusions: CleanScanExclusions,
        tick: () throws -> Void
    ) throws -> [FileRecord] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .contentModificationDateKey]
        var records: [FileRecord] = []
        var seen: Set<String> = []
        for root in exclusions.allowedRoots(roots) {
            try Task.checkCancellation()
            guard FileManager.default.fileExists(atPath: root.path) else { continue }
            guard let enumerator = FileManager.default.enumerator(
                at: root, includingPropertiesForKeys: Array(keys),
                options: [.skipsHiddenFiles], errorHandler: { _, _ in true }
            ) else { continue }
            while let url = enumerator.nextObject() as? URL {
                try tick()
                guard let values = try? url.resourceValues(forKeys: keys) else { continue }
                if values.isSymbolicLink == true {
                    // The enumerator never follows links; skipDescendants() here would skip the next directory.
                    continue
                }
                if values.isDirectory == true {
                    if BuildArtifactScanner.isArtifactDirectoryName(url.lastPathComponent) || exclusions.contains(url) {
                        enumerator.skipDescendants()
                    }
                    continue
                }
                guard values.isRegularFile == true else { continue }
                let size = Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0)
                guard size > minSize else { continue }
                let key = url.standardizedFileURL.path.lowercased()
                guard !seen.contains(key) else { continue }
                seen.insert(key)
                records.append(FileRecord(url: url, size: size, modifiedAt: values.contentModificationDate))
            }
        }
        return records
    }

    /// Large old personal files across the given roots, excluding files already
    /// offered elsewhere. Thresholds are injectable for tests; production uses
    /// `largeFileSize`/`largeFileAge`.
    nonisolated static func largeOldItems(
        in roots: [URL],
        now: Date,
        minSize: Int64 = largeFileSize,
        maxAge: TimeInterval = largeFileAge,
        excluding: Set<URL> = [],
        exclusions: CleanScanExclusions = .virtualMachines(),
        tick: () throws -> Void,
        record: (URL, ItemReclaim) -> Void = { _, _ in }
    ) throws -> [CleanItem] {
        let cutoff = now.addingTimeInterval(-maxAge)
        let files = try prunedRegularFiles(in: roots, minSize: minSize, exclusions: exclusions, tick: tick)
        let items = files
            .filter { ($0.modifiedAt ?? now) < cutoff && !excluding.contains($0.url.standardizedFileURL) }
            .map { fileItem($0, category: .largeOldFiles, record: record) }
        return sorted(items)
    }

    /// Same-content copies across the developer roots and Downloads, at least
    /// `minSize` bytes, keeping the newest copy of each group. Build/dependency
    /// trees are pruned and files already offered elsewhere are excluded.
    nonisolated static func extendedDuplicateItems(
        in roots: [URL],
        minSize: Int64 = duplicateFileMinSize,
        excluding: Set<URL> = [],
        exclusions: CleanScanExclusions = .virtualMachines(),
        tick: () throws -> Void,
        record: (URL, ItemReclaim) -> Void = { _, _ in }
    ) throws -> [CleanItem] {
        let candidates = try prunedRegularFiles(in: roots, minSize: minSize, exclusions: exclusions, tick: tick)
        return try duplicateItems(in: candidates, category: .duplicateFiles, tick: tick, record: record)
            .filter { !excluding.contains($0.url.standardizedFileURL) }
    }

    /// Same-content files: group by size, confirm with SHA-256, keep the newest
    /// copy and offer the rest under `category`.
    private nonisolated static func duplicateItems(
        in files: [FileRecord],
        category: CleanCategoryID,
        tick: () throws -> Void,
        record: (URL, ItemReclaim) -> Void
    ) throws -> [CleanItem] {
        var bySize: [Int64: [FileRecord]] = [:]
        for file in files {
            bySize[file.size, default: []].append(file)
        }
        var items: [CleanItem] = []
        for (_, group) in bySize where group.count > 1 {
            var byDigest: [String: [FileRecord]] = [:]
            for file in group {
                try Task.checkCancellation()
                try tick()
                guard let digest = sha256(of: file.url) else { continue }
                byDigest[digest, default: []].append(file)
            }
            for (_, copies) in byDigest where copies.count > 1 {
                let keep = copies.max { ($0.modifiedAt ?? .distantPast) < ($1.modifiedAt ?? .distantPast) }
                for copy in copies where copy.url != keep?.url {
                    items.append(fileItem(copy, category: category, record: record))
                }
            }
        }
        return sorted(items)
    }

    private nonisolated static func sha256(of url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk: Data
            do {
                chunk = try handle.read(upToCount: 1 << 20) ?? Data()
            } catch {
                return nil // a partial hash could fake a duplicate match
            }
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}