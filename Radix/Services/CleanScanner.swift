import CryptoKit
import Foundation
import os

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
    case trash
    case localSnapshots
    case oldDownloads
    case duplicateDownloads
    case largeOldFiles
    case duplicateFiles
    case iosBackups
    case mailAttachments
    case appLeftovers
    case xcodeArchives
    case dockerData
    case buildArtifacts
    case dependencies
    case trackedBuildOutput

    nonisolated var risk: CleanRisk {
        switch self {
        case .userCaches, .browserCodeSignClones, .xdgCaches, .browserCaches, .systemLogs, .xcodeDerivedData, .packageCaches, .buildArtifacts:
            .safe
        case .trash, .localSnapshots, .oldDownloads, .duplicateDownloads, .largeOldFiles, .duplicateFiles, .dependencies, .trackedBuildOutput:
            .review
        case .iosBackups, .mailAttachments, .appLeftovers, .xcodeArchives, .dockerData:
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
    /// For the uv cache: estimated space `uv cache prune` frees.
    var pruneFreedBytes: Int64?
    var preview: CleanupPreview?
    var nativePreview: NativeCachePreview?
    var cacheOrigin: String?
    let protectedPersonalPath: Bool
    var verificationFailed = false
    var artifactReviewOnly = false
    var artifactBlock: ArtifactBlock?
    /// Every command that can clean this item, the main one first.
    var cleanupCommands: [CacheCleanup] {
        cleanupCommand == .uv ? [.uv, .uvPrune] : cleanupCommand.map { [$0] } ?? []
    }
    var decision: CleanupDecision { verificationFailed ? .unknown : CleanupSafety.decision(for: self) }
    var canTrash: Bool { decision.canTrash }
    var requiresSeparateReview: Bool { category.isBuildCategory && decision == .review }
    /// Removed permanently: for these the Trash would free nothing.
    var deletesPermanently: Bool {
        category == .browserCodeSignClones || category == .trash
    }
    /// Application data is chosen one item at a time, never through "Select all".
    var canBulkSelect: Bool {
        decision.canBulkSelect
    }
    /// macOS does not report how much space a snapshot holds.
    var hasKnownSize: Bool { category != .localSnapshots }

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
        switch category {
        case .oldDownloads, .duplicateDownloads, .largeOldFiles, .duplicateFiles:
            protectedPersonalPath = CleanupSafety.blocksManual(url)
        default:
            protectedPersonalPath = false
        }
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
    /// Categories with a folder macOS did not let the scan read.
    var unreadable: Set<CleanCategoryID> = []
    /// Browsers open during the scan; they write their caches again right away.
    var runningBrowsers: [String] = []
    var archiveReview: [URL] = []
}

/// What a scan reads from the system rather than from the home folder.
nonisolated struct CleanSystemSources: Sendable {
    /// Trash folders besides the one in the home folder.
    var otherTrashFolders: @Sendable () -> [URL] = { [] }
    var snapshotDates: @Sendable () -> [String] = { [] }
    /// Nil when the installed apps are unknown, which lists no leftovers.
    var leftovers: @Sendable () -> AppLeftovers? = { nil }

    static let live = CleanSystemSources(
        otherTrashFolders: { Array(TrashFolders.live().dropFirst()) },
        snapshotDates: { LocalSnapshots.liveDates() },
        leftovers: { AppLeftovers.live() }
    )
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

    /// Smaller Mail attachments free too little to review one by one.
    nonisolated static let mailAttachmentMinSize: Int64 = 1 * 1024 * 1024

    /// Cache folders under ~/Library/Caches that belong to dedicated
    /// categories (browsers, package managers) and must not be double-counted
    /// in user caches.
    nonisolated static let reservedCachePrefixes = [
        "Yarn", "Homebrew", "pip", "Orca-local-fallback"
    ] + BrowserCacheLocations.cacheFolders

    private nonisolated static let packageCachePaths = [
        ".bun/install/cache",
        "Library/Caches/Yarn", "Library/Caches/pip",
        "Library/pnpm/store", ".yarn/berry/cache", ".cargo/registry",
        ".gradle/caches", ".m2/repository", "go/pkg/mod"
    ]

    // Reserve the whole top-level folder even when a catalog entry owns only a subtree.
    private nonisolated static let reservedXDGNames: Set<String> = {
        let paths = [".cache/uv"] + packageCachePaths + AIToolCatalog.tools.flatMap(\.locations).map(\.path)
        return Set(paths.compactMap { path in
            guard path.hasPrefix(".cache/") else { return nil }
            return path.dropFirst(".cache/".count).split(separator: "/").first?.lowercased()
        })
    }()

    /// The order of `CleanScanResult.categories`, whichever group finishes first.
    nonisolated static let categoryOrder: [CleanCategoryID] = [
        .userCaches, .browserCodeSignClones, .xdgCaches, .browserCaches, .systemLogs,
        .xcodeDerivedData, .packageCaches, .trash, .localSnapshots, .oldDownloads, .duplicateDownloads,
        .iosBackups, .mailAttachments, .appLeftovers, .xcodeArchives, .dockerData, .buildArtifacts, .dependencies, .trackedBuildOutput,
        .largeOldFiles, .duplicateFiles
    ]

    /// Library and home caches, Downloads and the developer roots are scanned
    /// concurrently; large old files and extended duplicates follow Downloads and the
    /// developer roots. `onCategory` receives each category as soon as it is final;
    /// it is called concurrently from several groups, on different threads.
    @concurrent
    nonisolated static func scan(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        now: Date = Date(),
        devRoots: [URL] = [],
        processes: [SystemProcessInfo]? = nil,
        codeSignCloneRoot: URL? = nil,
        sources: CleanSystemSources = .init(),
        policy: TrashSafetyPolicy? = nil,
        progress: (@Sendable (Int) -> Void)? = nil,
        onCategory: (@Sendable (CleanCategoryResult) -> Void)? = nil
    ) async throws -> CleanScanResult {
        let counter = ExaminedCounter(progress: progress)
        let scanXDG = (try? home.appendingPathComponent(".cache").resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == false
        let managed = ManagedCacheLocations.targets(home: home, roots: devRoots)
        let packagePaths = managed + packageCachePaths.compactMap { path -> ManagedCacheLocations.Target? in
            let root = home.appendingPathComponent(path)
            guard ArtifactGitProbe.verifiedPath(root) != nil else { return nil }
            return .init(url: root, command: nil, origin: root.lastPathComponent)
        }
        let (vms, orbData) = CleanScanExclusions.vmRoots(home: home)
        // Package roots makeItem could list: present and not a link. An empty one excludes nothing.
        let exclusions = CleanScanExclusions([vms, orbData] + packagePaths.map(\.url))

        async let library = libraryCategories(
            home: home, now: now, processes: processes, codeSignCloneRoot: codeSignCloneRoot,
            scanXDG: scanXDG, packagePaths: packagePaths, vmRoots: (vms, orbData), sources: sources,
            tick: counter.tick(), onCategory: onCategory
        )
        async let system = systemCategories(home: home, sources: sources, tick: counter.tick(), onCategory: onCategory)
        async let downloads = downloadCategories(home: home, now: now, tick: counter.tick(), onCategory: onCategory)
        async let builds = buildCategories(
            devRoots: devRoots, processes: processes, exclusions: exclusions, counter: counter, onCategory: onCategory
        )

        // Large old personal files (>180 days and >100 MB) across developer
        // roots and Downloads. Regenerable build/deps directories are pruned
        // during the walk, and files already offered as old/duplicate downloads
        // are excluded so nothing is counted or trashed twice.
        var personal = ScanGroup(onCategory: onCategory)
        let downloadGroup = try await downloads
        let buildGroup = try await builds
        let tick = counter.tick()
        var personalReclaims: [URL: ItemReclaim] = [:]
        let record: (URL, ItemReclaim) -> Void = { personalReclaims[$0] = $1 }
        let alreadyOffered = Set(downloadGroup.categories.flatMap(\.items).map { $0.url.standardizedFileURL })
        let personalRoots = CleanDevRoots.normalized(devRoots.map(\.path)) + [home.appendingPathComponent("Downloads")]
        let files = try prunedRegularFiles(in: personalRoots, minSize: duplicateFileMinSize, exclusions: exclusions, tick: tick)
        let cutoff = now.addingTimeInterval(-largeFileAge)
        let largeOld = sorted(files.filter {
            $0.size > largeFileSize && ($0.modifiedAt ?? now) < cutoff && !alreadyOffered.contains($0.url.standardizedFileURL)
        }.map { fileItem($0, category: .largeOldFiles, record: record) })
        personal.add(CleanCategoryResult(id: .largeOldFiles, items: largeOld))

        // Extended duplicates across the same roots (>=1 MB), keeping the newest
        // copy and excluding files already offered above so nothing counts twice.
        var duplicateExclusions = alreadyOffered
        duplicateExclusions.formUnion(largeOld.map { $0.url.standardizedFileURL })
        let duplicateFiles = try duplicateItems(in: files, category: .duplicateFiles, tick: tick, record: record)
            .filter { !duplicateExclusions.contains($0.url.standardizedFileURL) }
        let media: Set<String> = ["mov", "mp4", "m4v", "mkv", "avi", "wav", "psd", "prores", "zip", "dmg", "pkg", "ipa"]
        let archiveReview = files.filter {
            $0.size > largeFileSize && media.contains($0.url.pathExtension.lowercased())
        }.sorted { $0.size > $1.size }.map(\.url)
        personal.add(CleanCategoryResult(id: .duplicateFiles, items: duplicateFiles))
        personal.reclaims = personalReclaims

        let groups = [try await library, try await system, downloadGroup, buildGroup.group, personal]
        let byID = Dictionary(uniqueKeysWithValues: groups.flatMap(\.categories).map { ($0.id, $0) })
        let unreadable = unreadableCategories(home: home, trashFolders: sources.otherTrashFolders())
        let live = processes ?? SystemProcessList.allProcesses()
        let browserBusy = live.isEmpty || !BrowserCacheLocations.running(in: live).isEmpty
        let policy = policy ?? TrashSafetyPolicy.liveForMutation(homeDirectory: home)
        let results = try categoryOrder.compactMap { id -> CleanCategoryResult? in
            guard let category = byID[id] else { return nil }
            let items = try category.items.map { source -> CleanItem in
                try Task.checkCancellation()
                var item = source
                if unreadable.contains(id) || policy.overlapsModels(item.url) || (id == .browserCaches && browserBusy) {
                    item.verificationFailed = true
                } else if item.canTrash || id == .trash {
                    if !id.isBuildCategory && BuildArtifactScanner.hasRepositoryAncestor(item.url) {
                        item.verificationFailed = true
                    } else {
                        item.preview = item.preview ?? CleanupPreview.capture(item.url)
                        item.verificationFailed = item.preview == nil
                    }
                }
                return item
            }
            return CleanCategoryResult(id: id, items: items)
        }
        var reclaims: [URL: ItemReclaim] = [:]
        for group in groups {
            reclaims.merge(group.reclaims) { _, new in new }
        }
        progress?(counter.total)
        // Only listed items: a family counts as freeable only when every member is one.
        let listed = Set(results.lazy.flatMap(\.items).map(\.url))
        return CleanScanResult(
            categories: results, runningBuildTools: buildGroup.runningTools,
            reclaim: CleanReclaimIndex(reclaims.filter { listed.contains($0.key) }),
            unreadable: unreadable,
            runningBrowsers: BrowserCacheLocations.running(in: live), archiveReview: archiveReview
        )
    }

    /// One concurrently scanned group: its categories, reported as each becomes final,
    /// and the space its items free.
    private nonisolated struct ScanGroup {
        let onCategory: (@Sendable (CleanCategoryResult) -> Void)?
        var categories: [CleanCategoryResult] = []
        var reclaims: [URL: ItemReclaim] = [:]

        mutating func add(_ category: CleanCategoryResult) {
            categories.append(category)
            onCategory?(category)
        }
    }

    /// Entries examined across concurrent groups. Each group's `tick` reports every
    /// 4096 of its entries.
    private nonisolated final class ExaminedCounter: Sendable {
        private static let batch = 4096
        private let state = OSAllocatedUnfairLock(initialState: (walked: 0, builds: 0))
        private let progress: (@Sendable (Int) -> Void)?

        init(progress: (@Sendable (Int) -> Void)?) {
            self.progress = progress
        }

        var total: Int { state.withLock { $0.walked + $0.builds } }

        func tick() -> () throws -> Void {
            var pending = 0
            return { [self] in
                pending += 1
                guard pending == Self.batch else { return }
                pending = 0
                try Task.checkCancellation()
                let total = state.withLock { $0.walked += Self.batch; return $0.walked + $0.builds }
                progress?(total)
            }
        }

        /// `BuildArtifactScanner` reports its own running count.
        func setBuilds(_ count: Int) {
            progress?(state.withLock { $0.builds = count; return $0.walked + $0.builds })
        }
    }

    private nonisolated static func libraryCategories(
        home: URL, now: Date, processes: [SystemProcessInfo]?, codeSignCloneRoot: URL?,
        scanXDG: Bool, packagePaths: [ManagedCacheLocations.Target], vmRoots: (docker: URL, orbStack: URL),
        sources: CleanSystemSources, tick: () throws -> Void,
        onCategory: (@Sendable (CleanCategoryResult) -> Void)?
    ) throws -> ScanGroup {
        var group = ScanGroup(onCategory: onCategory)
        var reclaims: [URL: ItemReclaim] = [:]
        let record: (URL, ItemReclaim) -> Void = { reclaims[$0] = $1 }
        let caches = home.appendingPathComponent("Library/Caches")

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
        group.add(CleanCategoryResult(id: .userCaches, items: sorted(userCacheItems)))

        if let codeSignCloneRoot {
            group.add(codeSignCloneCategory(root: codeSignCloneRoot, processes: processes, now: now, record: record))
        }

        var xdgItems: [CleanItem] = []
        let xdgChildren = scanXDG ? try? FileManager.default.contentsOfDirectory(
            at: home.appendingPathComponent(".cache"),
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
        group.add(CleanCategoryResult(id: .xdgCaches, items: sorted(xdgItems)))

        // Data of uninstalled apps. Listed before browser caches, which may lie inside.
        let leftoverItems = try leftoverItems(home: home, now: now, leftovers: sources.leftovers(), tick: tick, record: record)
        group.add(CleanCategoryResult(id: .appLeftovers, items: sorted(leftoverItems)))

        // Browser caches: one item per cache folder.
        var browserItems: [CleanItem] = []
        for (url, name) in BrowserCacheLocations.candidates(home: home)
        where !leftoverItems.contains(where: { url.path.hasPrefix($0.url.path + "/") }) {
            if let item = try makeItem(url, name: name, category: .browserCaches, tick: tick, record: record) {
                browserItems.append(item)
            }
        }
        group.add(CleanCategoryResult(id: .browserCaches, items: sorted(browserItems)))

        group.add(try directoryCategory(.systemLogs, roots: [home.appendingPathComponent("Library/Logs")], tick: tick, record: record))
        group.add(try directoryCategory(.xcodeDerivedData, roots: [home.appendingPathComponent("Library/Developer/Xcode/DerivedData")], tick: tick, record: record))

        // Package manager caches: each root is a single regenerable item.
        var packageItems: [CleanItem] = []
        for target in packagePaths {
            try Task.checkCancellation()
            if var item = try makeItem(target.url, category: .packageCaches, command: target.command, tick: tick, record: record) {
                item.cacheOrigin = target.origin
                if target.command == .uv, !item.verificationFailed, UvCachePrune.isRecognizedCache(target.url) {
                    item.pruneFreedBytes = try UvCachePrune.freedBytes(in: target.url, tick: tick)
                }
                packageItems.append(item)
            }
        }
        group.add(CleanCategoryResult(id: .packageCaches, items: sorted(packageItems)))

        group.add(try directoryCategory(.iosBackups, roots: [home.appendingPathComponent("Library/Application Support/MobileSync/Backup")], tick: tick, record: record))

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
        group.add(CleanCategoryResult(id: .xcodeArchives, items: sorted(archiveItems)))

        let (vms, orbData) = vmRoots
        var dockerItems = try immediateChildren(of: vms).compactMap {
            try makeItem($0, category: .dockerData, command: .docker, tick: tick, record: record)
        }
        let image = orbData.appendingPathComponent("data.img.raw")
        if let item = try makeItem(image, category: .dockerData, command: .orbStack, tick: tick, record: record) {
            dockerItems.append(item)
        }
        group.add(CleanCategoryResult(id: .dockerData, items: sorted(dockerItems)))
        group.reclaims = reclaims
        return group
    }

    /// The Trash, local snapshots and Mail attachments.
    private nonisolated static func systemCategories(
        home: URL, sources: CleanSystemSources, tick: () throws -> Void,
        onCategory: (@Sendable (CleanCategoryResult) -> Void)?
    ) throws -> ScanGroup {
        var group = ScanGroup(onCategory: onCategory)
        var reclaims: [URL: ItemReclaim] = [:]
        let record: (URL, ItemReclaim) -> Void = { reclaims[$0] = $1 }

        var trashItems: [CleanItem] = []
        for folder in [home.appendingPathComponent(".Trash")] + sources.otherTrashFolders() {
            // Hidden files count: emptying the Trash removes them too.
            let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
            for name in names where name != ".DS_Store" {
                if let item = try makeItem(folder.appendingPathComponent(name), category: .trash, tick: tick, record: record) {
                    trashItems.append(item)
                }
            }
        }
        group.add(CleanCategoryResult(id: .trash, items: sorted(trashItems)))

        let snapshots = sources.snapshotDates().sorted(by: >).map { date in
            CleanItem(
                url: URL(fileURLWithPath: "/System/Volumes/Data/com.apple.TimeMachine.\(date).local", isDirectory: false),
                name: date, allocatedSize: 0, modifiedAt: LocalSnapshots.date(from: date), category: .localSnapshots
            )
        }
        group.add(CleanCategoryResult(id: .localSnapshots, items: snapshots))

        // Attachments opened in Mail are copied to Mail Downloads; received ones stay
        // in each mailbox's "Attachments" folders, listed file by file.
        let library = home.appendingPathComponent("Library")
        let downloads = library.appendingPathComponent("Containers/com.apple.mail/Data/Library/Mail Downloads")
        var mailItems = try directoryCategory(.mailAttachments, roots: [downloads], tick: tick, record: record).items
        try CleanTreeWalker.walk(library.appendingPathComponent("Mail"), tick: tick) { file in
            guard file.allocatedSize >= mailAttachmentMinSize else { return }
            let url = file.url
            guard url.pathComponents.contains("Attachments") else { return }
            mailItems.append(fileItem(
                FileRecord(url: url, size: file.allocatedSize, modifiedAt: file.modifiedAt),
                category: .mailAttachments, record: record
            ))
        }
        group.add(CleanCategoryResult(id: .mailAttachments, items: sorted(mailItems)))
        group.reclaims = reclaims
        return group
    }

    /// Folders in `~/Library` named after an uninstalled app and unchanged for a while.
    private nonisolated static func leftoverItems(
        home: URL, now: Date, leftovers: AppLeftovers?, tick: () throws -> Void, record: (URL, ItemReclaim) -> Void
    ) throws -> [CleanItem] {
        guard let leftovers else { return [] }
        let cutoff = now.addingTimeInterval(-AppLeftovers.minimumAge)
        var items: [CleanItem] = []
        for folder in AppLeftovers.folders {
            for child in immediateChildren(of: home.appendingPathComponent("Library").appendingPathComponent(folder)) {
                // Loose files are often plug-in licenses. Docker data has its own category.
                guard (try? child.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true,
                      let id = leftovers.uninstalledID(forFolderNamed: child.lastPathComponent),
                      !id.lowercased().hasPrefix("com.docker."),
                      let item = try makeItem(child, category: .appLeftovers, tick: tick, record: record),
                      let modifiedAt = item.modifiedAt, modifiedAt < cutoff else { continue }
                items.append(item)
            }
        }
        return items
    }

    private nonisolated static func unreadableCategories(home: URL, trashFolders: [URL]) -> Set<CleanCategoryID> {
        func isDenied(_ url: URL) -> Bool {
            do {
                _ = try FileManager.default.contentsOfDirectory(atPath: url.path)
                return false
            } catch {
                return (error as? CocoaError)?.code == .fileReadNoPermission
            }
        }
        let library = home.appendingPathComponent("Library")
        var denied: Set<CleanCategoryID> = []
        if isDenied(home.appendingPathComponent(".Trash")) || trashFolders.contains(where: isDenied) { denied.insert(.trash) }
        if isDenied(library.appendingPathComponent("Application Support/MobileSync/Backup")) { denied.insert(.iosBackups) }
        if BrowserCacheLocations.chromiumFolders(home: home).contains(where: isDenied) { denied.insert(.browserCaches) }
        if isDenied(library.appendingPathComponent("Mail")) { denied.insert(.mailAttachments) }
        return denied
    }

    private nonisolated static func downloadCategories(
        home: URL, now: Date, tick: () throws -> Void,
        onCategory: (@Sendable (CleanCategoryResult) -> Void)?
    ) throws -> ScanGroup {
        var group = ScanGroup(onCategory: onCategory)
        var reclaims: [URL: ItemReclaim] = [:]
        let record: (URL, ItemReclaim) -> Void = { reclaims[$0] = $1 }
        let downloadFiles = try regularFiles(under: home.appendingPathComponent("Downloads"), tick: tick)
        let cutoff = now.addingTimeInterval(-oldDownloadAge)
        let oldItems = downloadFiles
            .filter { ($0.modifiedAt ?? now) < cutoff }
            .map { fileItem($0, category: .oldDownloads, record: record) }
        group.add(CleanCategoryResult(id: .oldDownloads, items: sorted(oldItems)))
        let duplicateDownloadItems = try duplicateItems(in: downloadFiles, category: .duplicateDownloads, tick: tick, record: record)
        group.add(CleanCategoryResult(id: .duplicateDownloads, items: duplicateDownloadItems))
        group.reclaims = reclaims
        return group
    }

    /// Build artifacts and dependencies inside user-defined developer roots.
    @concurrent static func projectInventory(
        roots: [URL], progress: @escaping @Sendable (Int) -> Void
    ) async throws -> CleanScanResult {
        let group = try await buildCategories(devRoots: roots, processes: nil, exclusions: .virtualMachines(),
                                              counter: ExaminedCounter(progress: progress), onCategory: nil)
        let policy = TrashSafetyPolicy.liveForMutation()
        let categories = group.group.categories.map { category in
            CleanCategoryResult(id: category.id, items: category.items.map { source in
                var item = source
                if policy.overlapsModels(item.url) { item.verificationFailed = true }
                return item
            })
        }
        return CleanScanResult(categories: categories, runningBuildTools: group.runningTools,
                               reclaim: CleanReclaimIndex(group.group.reclaims))
    }

    private nonisolated static func buildCategories(
        devRoots: [URL], processes: [SystemProcessInfo]?, exclusions: CleanScanExclusions,
        counter: ExaminedCounter, onCategory: (@Sendable (CleanCategoryResult) -> Void)?
    ) async throws -> (group: ScanGroup, runningTools: [String]) {
        var group = ScanGroup(onCategory: onCategory)
        guard !devRoots.isEmpty else { return (group, []) }
        let builds = try await BuildArtifactScanner.scan(roots: devRoots, processes: processes, exclusions: exclusions) { count in
            counter.setBuilds(count)
        }
        group.reclaims = builds.reclaims
        for (id, items) in [(CleanCategoryID.buildArtifacts, builds.output), (.dependencies, builds.dependencies), (.trackedBuildOutput, builds.trackedOutput)]
        where !items.isEmpty {
            group.add(CleanCategoryResult(id: id, items: items))
        }
        return (group, builds.runningTools)
    }

    // MARK: - Helpers

    /// `record` receives the space each listed clone frees.
    nonisolated static func codeSignCloneCategory(
        root: URL, processes: [SystemProcessInfo]?, now: Date,
        verifiedCopy: (CodeSignClone, URL) -> Bool = CodeSignCloneScanner.verifiedCopy,
        record: (URL, ItemReclaim) -> Void = { _, _ in }
    ) -> CleanCategoryResult {
        let live = processes ?? SystemProcessList.allProcesses()
        let clones = CodeSignCloneScanner.clones(in: root, estimatingReclaim: true).filter { $0.allocatedSize > 0 }
        let items = clones.map { clone in
            if let reclaim = clone.reclaim { record(clone.url, reclaim) }
            var item = CleanItem(
                url: clone.url, name: clone.url.lastPathComponent, allocatedSize: clone.allocatedSize,
                modifiedAt: clone.createdAt, category: .browserCodeSignClones, detail: clone.browserBundleID,
                codeSignBlock: CodeSignCloneScanner.blockReason(for: clone, processes: live, now: now)
            )
            item.preview = verifiedCopy(clone, root) ? CleanupPreview.browserClone(clone.url) : nil
            item.verificationFailed = item.preview == nil
            return item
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
        name: String? = nil,
        category: CleanCategoryID,
        command: CacheCleanup? = nil,
        tick: () throws -> Void,
        record: (URL, ItemReclaim) -> Void
    ) throws -> CleanItem? {
        guard ArtifactGitProbe.verifiedPath(url) != nil,
              let values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .contentModificationDateKey]),
              values.isSymbolicLink != true
        else { return nil }
        if values.isRegularFile == true {
            let size = allocatedFileSize(url)
            guard size > 0 else { return nil }
            if category != .dockerData { recordFile(url, size: size, record) }
            return CleanItem(url: url, name: name ?? url.lastPathComponent, allocatedSize: size, modifiedAt: values.contentModificationDate, category: category, cleanupCommand: command)
        }
        var tally: ReclaimTally? = category == .dockerData ? nil : ReclaimTally()
        var total: Int64 = 0
        var newest: Date?
        var incomplete = false
        try CleanTreeWalker.walk(url, tick: tick, onIncomplete: { incomplete = true }) { file in
            total += file.allocatedSize
            tally?.addFile(file)
            if let date = file.modifiedAt, date > (newest ?? .distantPast) {
                newest = date
            }
        }
        guard total > 0 else { return nil }
        if !incomplete, let tally { record(url, tally.finish()) }
        var item = CleanItem(url: url, name: name ?? url.lastPathComponent, allocatedSize: total, modifiedAt: newest,
                             category: category, cleanupCommand: command)
        item.verificationFailed = incomplete
        return item
    }

    private nonisolated static func allocatedFileSize(_ url: URL) -> Int64 {
        let values = try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey])
        return values?.allocatedFileSize ?? 0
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
        guard !CleanupSafety.blocksProject(root) else { return [] }
        try CleanTreeWalker.walk(root, skipsHiddenFiles: true, tick: tick, shouldDescend: { _, name in
            !CleanupSafety.reservedName(name.lowercased()) && !BuildArtifactScanner.isArtifactDirectoryName(name)
        }) { file in
            guard file.allocatedSize > 0 else { return }
            records.append(FileRecord(url: file.url, size: file.allocatedSize, modifiedAt: file.modifiedAt))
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
        var records: [FileRecord] = []
        var seen: Set<String> = []
        for root in exclusions.allowedRoots(roots) {
            try Task.checkCancellation()
            guard FileManager.default.fileExists(atPath: root.path) else { continue }
            try CleanTreeWalker.walk(root, skipsHiddenFiles: true, tick: tick, shouldDescend: { parent, name in
                !BuildArtifactScanner.isArtifactDirectoryName(name) && !CleanupSafety.reservedName(name.lowercased())
                    && !exclusions.contains(directoryPath: parent, name: name)
            }) { file in
                guard file.allocatedSize > minSize else { return }
                let url = file.url
                guard !CleanupSafety.blocksManual(url), seen.insert(CleanupSafety.canonical(url)).inserted else { return }
                records.append(FileRecord(url: url, size: file.allocatedSize, modifiedAt: file.modifiedAt))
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
