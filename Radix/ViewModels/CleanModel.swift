import Combine
import Foundation

/// Owns the clean-by-risk results. One scan groups candidates into categories;
/// only Trash candidates participate in multi-selection.
@MainActor
final class CleanModel: ObservableObject {
    @Published private(set) var reviewingProject: URL?
    private var scannedRoots: [URL] = []
    private(set) var projectsOnly = false
    #if DEBUG
    var useFixtureScan = false
    #endif
    @Published private(set) var categories: [CleanCategoryResult] = []
    @Published private(set) var isScanning = false
    @Published private(set) var scannedAt: Date?
    @Published private(set) var examinedItemCount = 0
    @Published var selectedIDs: Set<URL> = []
    @Published var expandedCategory: CleanCategoryID? {
        didSet { visibleRowLimit = Self.rowPageSize }
    }
    /// Rows rendered for the expanded category; long categories page in
    /// `rowPageSize` steps so expanding them stays responsive.
    @Published private(set) var visibleRowLimit = rowPageSize
    static let rowPageSize = 200
    @Published private(set) var runningBuildTools: [String] = []
    @Published private(set) var runningBrowsers: [String] = []
    /// Categories with a folder macOS did not let the last scan read.
    @Published private(set) var unreadableCategories: Set<CleanCategoryID> = []
    private var reclaim = CleanReclaimIndex.empty
    private var scanSuggestion: (category: CleanCategoryID, bytes: Int64)?

    var suggestion: (category: CleanCategoryID, bytes: Int64)? {
        guard !isScanning, !isCleaning, !projectsOnly, reviewingProject == nil, scannedAt != nil,
              let scanSuggestion, !unreadableCategories.contains(scanSuggestion.category) else { return nil }
        return scanSuggestion
    }

    private var categoryEstimates: [CleanCategoryID: Int64] = [:]
    private var riskSizes: [CleanRisk: Int64] = [:]
    /// Free space now and after cleaning, per disk holding cleanable items. Empty
    /// until a complete scan provides estimates.
    @Published private(set) var diskSummaries: [CleanDiskSummary] = []
    /// Summarized disks below their low-space threshold, refreshed with `diskSummaries`.
    @Published private(set) var lowSpaceAlerts: [CleanLowSpaceAlert] = []

    @Published private(set) var runningCommand: CacheCleanup?
    @Published private(set) var cleanupResult: CacheCleanupExecutor.Result?
    @Published private(set) var isDeletingClones = false
    @Published private(set) var cloneReport: CodeSignClonePruneReport?
    @Published private(set) var isDeletingPermanently = false
    @Published private(set) var deletionReport: PermanentDeletionReport?
    /// A cleanup or deletion is changing files, so no other may start.
    var isCleaning: Bool { runningCommand != nil || isDeletingClones || isDeletingPermanently }
    /// Opt-in weekly unattended removal of unused browser clones.
    @Published var autoDeletesClones: Bool {
        didSet { defaults.set(autoDeletesClones, forKey: Self.autoDeleteKey) }
    }
    private let executor: CacheCleanupExecutor
    private let cloneRemover: CodeSignCloneRemover
    private let deleter: PermanentDeleter
    private let codeSignCloneRoot: URL?
    private let activityLog: CleanupActivityLog
    private let defaults: UserDefaults
    private let scan: Scan
    var onCleanup: ((URL) -> Void)?
    private var readings: [VolumeSpaceReading] = []
    private var swap: Int64?
    private var recentlyTrashed: [URL] = []
    private var archiveReview: [URL] = []
    private let volumeReadings: @Sendable () -> [VolumeSpaceReading]
    private let alertSettings: () -> LowSpaceAlertSettings
    private let swapUsedBytes: @Sendable () -> Int64?
    let devRootsStore: CleanDevRootsStore
    private var cleanupTask: Task<CacheCleanupExecutor.Result, Never>?
    private var scanTask: Task<Void, Never>?
    /// Identifies the current scan, so partials from a replaced scan are dropped.
    private var scanGeneration = 0
    private var scheduleTask: Task<Void, Never>?
    private var liveReadOnly: @MainActor @Sendable () -> Bool = { false }

    private static let autoDeleteKey = "clean.autoDeleteCodeSignClones"
    private static let lastAutoDeleteKey = "clean.lastAutoDeleteCodeSignClones"
    private static let scheduleCheckInterval: Duration = .seconds(3600)

    typealias Scan = @Sendable (
        _ devRoots: [URL], _ codeSignCloneRoot: URL?,
        _ progress: @escaping @Sendable (Int) -> Void,
        _ onCategory: (@Sendable (CleanCategoryResult) -> Void)?
    ) async throws -> CleanScanResult

    init(
        devRootsStore: CleanDevRootsStore = CleanDevRootsStore(),
        executor: CacheCleanupExecutor = .init(),
        cloneRemover: CodeSignCloneRemover = .init(),
        deleter: PermanentDeleter = .init(),
        codeSignCloneRoot: URL? = CodeSignCloneScanner.userRoot(),
        activityLog: CleanupActivityLog = .standard,
        defaults: UserDefaults = .standard,
        scan: @escaping Scan = { devRoots, cloneRoot, progress, onCategory in
            try await CleanScanner.scan(
                devRoots: devRoots, codeSignCloneRoot: cloneRoot, sources: .live,
                progress: progress, onCategory: onCategory
            )
        },
        volumeReadings: @escaping @Sendable () -> [VolumeSpaceReading] = { VolumeSpaceSampler.readings() },
        alertSettings: @escaping () -> LowSpaceAlertSettings = { .defaults },
        swapUsedBytes: @escaping @Sendable () -> Int64? = { SwapUsage.usedBytes() }
    ) {
        self.executor = executor
        self.devRootsStore = devRootsStore
        self.cloneRemover = cloneRemover
        self.deleter = deleter
        self.codeSignCloneRoot = codeSignCloneRoot
        self.activityLog = activityLog
        self.defaults = defaults
        self.scan = scan
        self.volumeReadings = volumeReadings
        self.alertSettings = alertSettings
        self.swapUsedBytes = swapUsedBytes
        self.autoDeletesClones = defaults.bool(forKey: Self.autoDeleteKey)
    }

    deinit {
        cleanupTask?.cancel()
        scanTask?.cancel()
        scheduleTask?.cancel()
    }

    func freedSize(for items: some Sequence<CleanItem>) -> Int64 {
        reclaim.recovery(items).bytes
    }

    func completeCacheEstimate(_ item: CleanItem) -> Int64? {
        guard item.isCleanable else { return nil }
        let result = reclaim.estimate(for: [item.url])
        return result.isPartial ? nil : result.bytes
    }

    func recovery(for items: [CleanItem]) -> (bytes: Int64, isPartial: Bool) { reclaim.recovery(items) }

    func partial(_ items: [CleanItem]) -> Bool { reclaim.recovery(items).isPartial }

    func archiveCandidates(for diskID: String) -> [URL] {
        Array(archiveReview.lazy.filter { self.disk(for: $0) == diskID }.prefix(3))
    }

    private func disk(for url: URL) -> String? {
        CleanDiskSummary.disk(forPath: url.path, in: readings).map(DiskSpaceGrouping.diskID(for:))
    }

    /// Estimates need every item's measurement, so the categories a first scan shows
    /// before it completes have none.
    private var hasEstimates: Bool { scannedAt != nil }

    /// Estimated space freed by the whole category, or nil when it has no estimate.
    func estimatedSize(for category: CleanCategoryID) -> Int64? {
        hasEstimates && category.hasEstimate ? categoryEstimates[category] ?? 0 : nil
    }

    /// Estimated space freed by `item` alone, or nil when it has no estimate.
    func estimatedSize(for item: CleanItem) -> Int64? {
        hasEstimates && item.category.hasEstimate ? freedSize(for: [item]) : nil
    }

    /// The one size Clean shows for `items`: what deleting them frees, or the listed size
    /// for those without an estimate. Listed sizes of clones count shared storage once per
    /// copy, so they are never shown instead: nil until the items have been measured.
    func shownSize(of items: [CleanItem]) -> Int64? {
        guard hasEstimates || !items.contains(where: { $0.category.hasEstimate }) else { return nil }
        return reclaim.shownSize(items)
    }

    /// `shownSize(of:)` for a whole category, from the cached estimate.
    func shownSize(for category: CleanCategoryResult) -> Int64? {
        category.id.hasEstimate ? estimatedSize(for: category.id) : category.totalSize
    }

    /// `shownSize(of:)` for every item of a risk group; nil when it has none.
    func shownSize(for risk: CleanRisk) -> Int64? {
        riskSizes[risk]
    }

    private func updateEstimates(_ prepared: CleanScanEstimates? = nil) {
        let totals = prepared ?? CleanScanEstimates(scopedCategories, reclaim: reclaim, readings: readings,
                                                    swap: swap, settings: alertSettings(), recentlyTrashed: recentlyTrashed)
        scanSuggestion = totals.suggestion
        categoryEstimates = totals.categories
        riskSizes = totals.risks
        diskSummaries = totals.disks
        lowSpaceAlerts = totals.alerts
    }

    var scopedCategories: [CleanCategoryResult] {
        guard let project = reviewingProject else { return categories }
        let path = CleanupSafety.canonical(project)
        return categories.filter { $0.id.isBuildCategory }.map { category in
            CleanCategoryResult(id: category.id, items: category.items.filter {
                $0.projectRoot.map(CleanupSafety.canonical) == path
            })
        }
    }

    func reviewProject(_ project: URL) {
        guard !isCleaning else { return }
        selectedIDs = []
        reviewingProject = project
        if !isScanning && (scannedAt == nil || scannedRoots != devRootsStore.load()) {
            refresh(projectsOnly: true)
        } else {
            expandedCategory = scopedCategories.first { !$0.items.isEmpty }?.id
            updateEstimates()
        }
    }

    func refreshProjectInventory() {
        reviewingProject = nil
        refresh(projectsOnly: true)
    }

    func cancelScan() {
        scanGeneration += 1
        scanTask?.cancel()
        isScanning = false
        selectedIDs = []
        if scannedAt == nil { categories = [] }
    }

    func items(for risk: CleanRisk) -> [CleanCategoryResult] {
        scopedCategories.filter { $0.risk == risk && !$0.items.isEmpty }
    }

    /// Categories a complete scan checked and found empty, in the fixed order. Those it
    /// could not read are reported separately.
    var emptyCategories: [CleanCategoryID] {
        guard scannedAt != nil else { return [] }
        return scopedCategories.filter { $0.items.isEmpty && !unreadableCategories.contains($0.id) }.map(\.id)
    }

    var selectedItems: [CleanItem] {
        guard !isScanning, hasEstimates else { return [] }
        var seen = Set<URL>()
        return scopedCategories.flatMap(\.items).filter {
            selectedIDs.contains($0.url) && $0.canTrash && !unreadableCategories.contains($0.category) && seen.insert($0.url).inserted
        }
    }

    /// Browser clones that are not in use and old enough to remove now.
    var removableClones: [CleanItem] {
        categories.first { $0.id == .browserCodeSignClones }?.items.filter { $0.decision == .permanent } ?? []
    }

    /// Permanently removes the listed removable clones after the user confirmed.
    /// Each clone is revalidated and its processes rechecked right before removal.
    func deleteRemovableClones(_ confirmed: [CleanItem], readOnly: Bool) async {
        guard confirmed == removableClones else { return }
        let urls = confirmed.map(\.url)
        let previews = Dictionary(uniqueKeysWithValues: confirmed.compactMap { item in
            item.preview.map { (item.url, $0) }
        })
        guard !readOnly, !liveReadOnly(), !isScanning, !isCleaning, hasEstimates,
              !urls.isEmpty, let root = codeSignCloneRoot else { return }
        await runCloneRemoval(trigger: "manual") { [liveReadOnly] remover in
            await remover.prune(urls, root: root, requireMinimumAge: false, previews: previews, isReadOnly: liveReadOnly)
        }
    }

    /// Checks hourly while the app runs; removes unused clones older than
    /// 24 hours once a week when the user turned it on.
    func startCloneSchedule(isReadOnly: @escaping @MainActor @Sendable () -> Bool) {
        liveReadOnly = isReadOnly
        guard scheduleTask == nil else { return }
        scheduleTask = Task { [weak self] in
            while !Task.isCancelled {
                // Hold the model only while checking, never across the sleep.
                if let model = self {
                    await model.runScheduledCloneRemovalIfDue(readOnly: isReadOnly())
                } else {
                    return
                }
                try? await Task.sleep(for: Self.scheduleCheckInterval)
            }
        }
    }

    func runScheduledCloneRemovalIfDue(readOnly: Bool, now: Date = Date()) async {
        let lastRun = defaults.object(forKey: Self.lastAutoDeleteKey) as? Date
        guard autoDeletesClones, !readOnly, !isScanning, !isCleaning,
              let root = codeSignCloneRoot, CodeSignCloneSchedule.isDue(lastRun: lastRun, now: now)
        else { return }
        defaults.set(now, forKey: Self.lastAutoDeleteKey)
        await runCloneRemoval(trigger: "scheduled") { [liveReadOnly] remover in
            await remover.pruneEligible(root: root, requireMinimumAge: true, isReadOnly: liveReadOnly)
        }
    }

    private func runCloneRemoval(
        trigger: String,
        _ work: @escaping @Sendable (CodeSignCloneRemover) async -> CodeSignClonePruneReport
    ) async {
        isDeletingClones = true
        let task = Task.detached(priority: .utility) { [cloneRemover] in await work(cloneRemover) }
        let report = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        await activityLog.append(CleanupActivityLog.lines(for: report, trigger: trigger))
        cloneReport = report
        isDeletingClones = false
        if let first = report.removed.first { onCleanup?(first) }
        removeItems(report.removed)
    }

    /// Permanently deletes one listed Trash item after the user confirmed.
    func deletePermanently(_ items: [CleanItem], readOnly: Bool) async {
        guard !readOnly, !liveReadOnly(), !isScanning, !isCleaning, hasEstimates,
              items.count == 1, let item = items.first, item.category == .trash, item.decision == .permanent,
              categories.contains(where: { $0.id == item.category && $0.items.contains(item) }) else { return }
        isDeletingPermanently = true
        var report = await deleter.delete(items, isReadOnly: liveReadOnly)
        report.estimatedBytes = reclaim.reclaimableBytes(for: report.removed)
        await activityLog.append(CleanupActivityLog.lines(for: report))
        deletionReport = report
        isDeletingPermanently = false
        if let first = report.removed.first { onCleanup?(first) }
        removeItems(report.removed)
    }

    /// Runs `command`, one of the item's cleanup commands; its main one by default.
    func runConfirmedCleanup(_ item: CleanItem, command: CacheCleanup? = nil, readOnly: Bool) async {
        guard !readOnly, !isScanning, !isCleaning,
              let command = command ?? (item.cleanupCommand == .uv ? .uvPrune : item.cleanupCommand),
              let preview = item.nativePreview?.forCommand(command),
              !liveReadOnly(), hasEstimates, item.decision == .native,
              categories.contains(where: { $0.items.contains(item) }) else { return }
        runningCommand = command
        cleanupResult = nil
        let task = Task.detached(priority: .userInitiated) { [executor, liveReadOnly] in
            await executor.execute(item, command: command, preview: preview, isReadOnly: liveReadOnly)
        }
        cleanupTask = task
        let result = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        cleanupResult = result
        if case .completed = result { onCleanup?(item.url) }
        await activityLog.append([CleanupActivityLog.line(for: command, result: result)])
        cleanupTask = nil
        runningCommand = nil
        // Nothing ran, so the results still hold.
        if result != .inUse, result != .unavailable { refresh() }
    }

    func cancelCleanup() {
        cleanupTask?.cancel()
    }

    /// Runs a full clean scan. Replaces any in-flight scan; keeps previous
    /// results visible meanwhile. Without previous results, shows each category
    /// as soon as it is final.
    func refresh() {
        guard !isCleaning else { return }
        reviewingProject = nil
        refresh(projectsOnly: false)
    }

    private func refresh(projectsOnly: Bool) {
        guard !isCleaning else { return }
        scanTask?.cancel()
        scanGeneration += 1
        let generation = scanGeneration
        isScanning = true
        examinedItemCount = 0
        selectedIDs = []
        let devRoots = devRootsStore.load()
        let cloneRoot = codeSignCloneRoot
        let showsPartialResults = !hasEstimates
        var inventoryOnly = projectsOnly
        #if DEBUG
        if useFixtureScan { inventoryOnly = false }
        #endif
        scanTask = Task { [weak self, scan, executor] in
            let model = self
            let progress: @Sendable (Int) -> Void = { count in
                Task { @MainActor in
                    guard model?.scanGeneration == generation, model?.isScanning == true else { return }
                    model?.examinedItemCount = count
                }
            }
            let onCategory: @Sendable (CleanCategoryResult) -> Void = { category in
                Task { @MainActor in
                    model?.showPartial(category, generation: generation)
                }
            }
            let result: CleanScanResult?
            if inventoryOnly {
                result = try? await CleanScanner.projectInventory(roots: devRoots, progress: progress)
            } else {
                result = try? await scan(devRoots, cloneRoot, progress, showsPartialResults ? onCategory : nil)
            }
            guard let self, !Task.isCancelled else { return }
            if let result {
                let prepared = await Self.prepare(result, executor: executor)
                let (capacity, totals) = await Self.summarize(prepared, volumes: volumeReadings,
                                                              swap: swapUsedBytes, settings: alertSettings())
                guard !Task.isCancelled, generation == scanGeneration else { return }
                self.projectsOnly = projectsOnly
                scannedRoots = devRoots
                apply(prepared, capacity: capacity, estimates: reviewingProject == nil ? totals : nil)
                if reviewingProject != nil { expandedCategory = scopedCategories.first { !$0.items.isEmpty }?.id }
            }
            self.isScanning = false
        }
    }

    /// Adds one category of an incomplete first scan, in the final order. Ignored
    /// once a complete result is applied, or when a newer scan replaced its scan.
    private func showPartial(_ category: CleanCategoryResult, generation: Int) {
        guard generation == scanGeneration, isScanning, !hasEstimates else { return }
        let order = CleanScanner.categoryOrder
        categories = (categories.filter { $0.id != category.id } + [category]).sorted {
            (order.firstIndex(of: $0.id) ?? order.count) < (order.firstIndex(of: $1.id) ?? order.count)
        }
    }

    @concurrent nonisolated private static func prepare(
        _ result: CleanScanResult, executor: CacheCleanupExecutor
    ) async -> CleanScanResult {
        let categories = result.categories.map { category in
            CleanCategoryResult(id: category.id, items: category.items.map { item in
                guard !Task.isCancelled, let command = item.cleanupCommand, !item.verificationFailed else { return item }
                var checked = item
                checked.nativePreview = executor.preview(item, command: command)
                return checked
            })
        }
        return CleanScanResult(categories: categories, runningBuildTools: result.runningBuildTools,
                               reclaim: result.reclaim, unreadable: result.unreadable, runningBrowsers: result.runningBrowsers,
                               archiveReview: result.archiveReview)
    }

    @concurrent nonisolated private static func summarize(
        _ result: CleanScanResult, volumes: @Sendable () -> [VolumeSpaceReading],
        swap: @Sendable () -> Int64?, settings: LowSpaceAlertSettings
    ) async -> (([VolumeSpaceReading], Int64?), CleanScanEstimates) {
        let capacity = (volumes(), swap())
        let totals = CleanScanEstimates(result.categories, reclaim: result.reclaim, readings: capacity.0,
                                        swap: capacity.1, settings: settings)
        return (capacity, totals)
    }

    #if SWIFT_PACKAGE
    func apply(_ result: CleanScanResult) {
        apply(result, capacity: (volumeReadings(), swapUsedBytes()))
    }
    #endif

    private func apply(_ result: CleanScanResult, capacity: ([VolumeSpaceReading], Int64?),
                       estimates: CleanScanEstimates? = nil) {
        (readings, swap) = capacity
        recentlyTrashed = []
        archiveReview = result.archiveReview
        categories = result.categories
        reclaim = result.reclaim
        runningBuildTools = result.runningBuildTools
        runningBrowsers = result.runningBrowsers
        unreadableCategories = result.unreadable
        scannedAt = Date()
        updateEstimates(estimates)
        visibleRowLimit = Self.rowPageSize
        selectedIDs = []
    }

    /// The first `visibleRowLimit` items of `category`, in scanner order.
    func visibleItems(in category: CleanCategoryResult) -> [CleanItem] {
        Array(category.items.prefix(visibleRowLimit))
    }

    func hiddenItemCount(in category: CleanCategoryResult) -> Int {
        max(0, category.items.count - visibleRowLimit)
    }

    func showMoreRows() {
        visibleRowLimit += Self.rowPageSize
    }

    func toggleSelection(_ url: URL) {
        if selectedIDs.contains(url) {
            selectedIDs.remove(url)
        } else if !isScanning, hasEstimates,
                  let item = scopedCategories.lazy.flatMap(\.items).first(where: { $0.url == url && $0.canTrash }) {
            if item.requiresSeparateReview || selectedItems.contains(where: \.requiresSeparateReview) {
                selectedIDs = []
            }
            selectedIDs.insert(url)
        }
    }

    func selectAll(in category: CleanCategoryID) {
        guard !isScanning, hasEstimates, !unreadableCategories.contains(category),
              let result = scopedCategories.first(where: { $0.id == category }) else { return }
        setSelection(true, for: result.items.filter(\.canBulkSelect).map(\.url))
    }

    func clearSelection(in category: CleanCategoryID) {
        guard let result = scopedCategories.first(where: { $0.id == category }) else { return }
        selectedIDs.subtract(result.items.map(\.url))
    }

    /// Selects or deselects an explicit set of items (used by project grouping).
    func setSelection(_ selected: Bool, for urls: [URL]) {
        if selected {
            guard !isScanning, hasEstimates else { return }
            if !urls.isEmpty && selectedItems.contains(where: \.requiresSeparateReview) { selectedIDs = [] }
            let candidates = Set(urls)
            selectedIDs.formUnion(scopedCategories.flatMap(\.items).filter { candidates.contains($0.url) && $0.canBulkSelect }.map(\.url))
        } else {
            selectedIDs.subtract(urls)
        }
    }

    func clearSelection() {
        selectedIDs = []
    }

    /// Logs items the user moved to the Trash, then drops them from the results.
    func recordMovedToTrash(_ urls: [URL]) async {
        guard !urls.isEmpty else { return }
        let moved = Set(urls)
        var sizes: [URL: Int64] = [:]
        for item in categories.lazy.flatMap(\.items) where moved.contains(item.url) {
            sizes[item.url] = item.allocatedSize
        }
        let bytes = sizes.values.reduce(0, +)
        await activityLog.append(CleanupActivityLog.lines(forTrashed: urls, bytes: bytes))
        recentlyTrashed.append(contentsOf: urls)
        removeItems(urls)
    }

    /// Drops items that were successfully moved to the Trash, across every
    /// category (an old download can also be a duplicate download).
    func removeItems(_ urls: [URL]) {
        let removed = Set(urls)
        categories = categories.map { result in
            CleanCategoryResult(id: result.id, items: result.items.filter { !removed.contains($0.url) })
        }
        // Keeps the index: remaining estimates may be slightly stale until the next scan.
        updateEstimates()
        selectedIDs.subtract(removed)
    }
}