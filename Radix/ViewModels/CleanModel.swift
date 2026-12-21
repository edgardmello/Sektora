import Combine
import Foundation

/// Owns the clean-by-risk results. One scan groups candidates into categories;
/// only Trash candidates participate in multi-selection.
@MainActor
final class CleanModel: ObservableObject {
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
    private var categoryEstimates: [CleanCategoryID: Int64] = [:]
    /// Free space now and after cleaning, per disk holding cleanable items. Empty
    /// until a complete scan provides estimates.
    @Published private(set) var diskSummaries: [CleanDiskSummary] = []
    /// Summarized disks below their low-space threshold, refreshed with `diskSummaries`.
    @Published private(set) var lowSpaceAlerts: [CleanLowSpaceAlert] = []

    @Published private(set) var runningCommand: CacheCleanup?
    @Published private(set) var cleanupResult: CacheCleanupExecutor.Result?
    @Published private(set) var availableCommands: Set<CacheCleanup> = []
    @Published private(set) var isDeletingClones = false
    @Published private(set) var cloneReport: CodeSignClonePruneReport?
    @Published private(set) var isDeletingPermanently = false
    @Published private(set) var deletionReport: PermanentDeletionReport?
    /// Items the last "Move to Trash" could not move.
    @Published private(set) var failedTrashCount = 0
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
    private let volumeReadings: () -> [VolumeSpaceReading]
    private let alertSettings: () -> LowSpaceAlertSettings
    private let swapUsedBytes: () -> Int64?
    let devRootsStore: CleanDevRootsStore
    private var cleanupTask: Task<CacheCleanupExecutor.Result, Never>?
    private var scanTask: Task<Void, Never>?
    /// Identifies the current scan, so partials from a replaced scan are dropped.
    private var scanGeneration = 0
    private var scheduleTask: Task<Void, Never>?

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
        volumeReadings: @escaping () -> [VolumeSpaceReading] = { VolumeSpaceSampler.readings() },
        alertSettings: @escaping () -> LowSpaceAlertSettings = { .defaults },
        swapUsedBytes: @escaping () -> Int64? = { SwapUsage.usedBytes() }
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

    private func isCleanable(_ item: CleanItem) -> Bool {
        let available = item.cleanupCommand.map(availableCommands.contains) ?? false
        let removableClone = item.deletesPermanently && item.codeSignBlock == nil
        return item.canTrash || removableClone || (item.category != .dockerData && available)
    }

    /// The one rule for which items get a freed-space estimate: Docker data and snapshots have none.
    private static func hasEstimate(_ category: CleanCategoryID) -> Bool {
        category != .dockerData && category != .localSnapshots
    }

    /// Estimated space deleting `items` frees, counting storage they share with
    /// anything else as kept. Items without an estimate count as 0.
    func freedSize(for items: some Sequence<CleanItem>) -> Int64 {
        reclaim.reclaimableBytes(for: items.lazy.filter { Self.hasEstimate($0.category) }.map(\.url))
    }

    /// Estimates need every item's measurement, so the categories a first scan shows
    /// before it completes have none.
    private var hasEstimates: Bool { scannedAt != nil }

    /// Estimated space freed by the whole category, or nil when it has no estimate.
    func estimatedSize(for category: CleanCategoryID) -> Int64? {
        hasEstimates && Self.hasEstimate(category) ? categoryEstimates[category] ?? 0 : nil
    }

    /// Estimated space freed by `item` alone, or nil when it has no estimate.
    func estimatedSize(for item: CleanItem) -> Int64? {
        hasEstimates && Self.hasEstimate(item.category) ? freedSize(for: [item]) : nil
    }

    /// Also re-reads free space, so call it whenever the listed items or the disks change.
    private func updateEstimates() {
        let cleanable = categories.flatMap(\.items).filter(isCleanable)
        categoryEstimates = Dictionary(categories.map { ($0.id, freedSize(for: $0.items)) }) { first, _ in first }
        guard hasEstimates else {
            diskSummaries = []
            lowSpaceAlerts = []
            return
        }
        let readings = volumeReadings()
        diskSummaries = CleanDiskSummary.summaries(for: cleanable, readings: readings, freedSize: freedSize(for:))
        lowSpaceAlerts = CleanLowSpaceAlert.alerts(
            for: diskSummaries, items: cleanable, readings: readings, settings: alertSettings(),
            swapUsedBytes: swapUsedBytes, freedSize: { estimatedSize(for: $0) ?? 0 }
        )
    }

    func size(for risk: CleanRisk) -> Int64 {
        categories.filter { $0.risk == risk }.reduce(0) { $0 + $1.totalSize }
    }

    func items(for risk: CleanRisk) -> [CleanCategoryResult] {
        categories.filter { $0.risk == risk && !$0.items.isEmpty }
    }

    /// Categories a complete scan checked and found empty, in the fixed order. Those it
    /// could not read are reported separately.
    var emptyCategories: [CleanCategoryID] {
        guard scannedAt != nil else { return [] }
        return categories.filter { $0.items.isEmpty && !unreadableCategories.contains($0.id) }.map(\.id)
    }

    var selectedItems: [CleanItem] {
        categories.flatMap(\.items).filter { $0.canTrash && selectedIDs.contains($0.url) }
    }

    var selectedSize: Int64 {
        selectedItems.reduce(0) { $0 + $1.allocatedSize }
    }

    var selectedFreedSize: Int64? {
        hasEstimates ? freedSize(for: selectedItems) : nil
    }

    /// Browser clones that are not in use and old enough to remove now.
    var removableClones: [CleanItem] {
        categories.first { $0.id == .browserCodeSignClones }?.items.filter { $0.codeSignBlock == nil } ?? []
    }

    var removableClonesFreedSize: Int64? {
        hasEstimates ? freedSize(for: removableClones) : nil
    }

    /// Permanently removes the listed removable clones after the user confirmed.
    /// Each clone is revalidated and its processes rechecked right before removal.
    func deleteRemovableClones(readOnly: Bool) async {
        let urls = removableClones.map(\.url)
        guard !readOnly, !isScanning, !isCleaning,
              !urls.isEmpty, let root = codeSignCloneRoot else { return }
        await runCloneRemoval(trigger: "manual") { remover in
            remover.prune(urls, root: root, requireMinimumAge: false)
        }
    }

    /// Checks hourly while the app runs; removes unused clones older than
    /// 24 hours once a week when the user turned it on.
    func startCloneSchedule(isReadOnly: @escaping @MainActor () -> Bool) {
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
        await runCloneRemoval(trigger: "scheduled") { remover in
            remover.pruneEligible(root: root, requireMinimumAge: true)
        }
    }

    private func runCloneRemoval(
        trigger: String,
        _ work: @escaping @Sendable (CodeSignCloneRemover) -> CodeSignClonePruneReport
    ) async {
        isDeletingClones = true
        let report = await Task.detached(priority: .utility) { [cloneRemover] in work(cloneRemover) }.value
        activityLog.append(CleanupActivityLog.lines(for: report, trigger: trigger))
        cloneReport = report
        isDeletingClones = false
        removeItems(report.removed)
    }

    /// Permanently deletes listed Trash items or snapshots after the user confirmed.
    func deletePermanently(_ items: [CleanItem], readOnly: Bool) async {
        let listed = Set(categories.lazy.filter { $0.id == .trash || $0.id == .localSnapshots || $0.id == .spotlightJournals }.flatMap(\.items).map(\.url))
        let items = items.filter { listed.contains($0.url) }
        guard !readOnly, !isScanning, !isCleaning, !items.isEmpty else { return }
        isDeletingPermanently = true
        var report = await Task.detached(priority: .userInitiated) { [deleter] in await deleter.delete(items) }.value
        report.estimatedBytes = reclaim.reclaimableBytes(for: report.removed)
        activityLog.append(CleanupActivityLog.lines(for: report))
        deletionReport = report
        isDeletingPermanently = false
        removeItems(report.removed)
    }

    /// Runs `command`, one of the item's cleanup commands; its main one by default.
    func runConfirmedCleanup(_ item: CleanItem, command: CacheCleanup? = nil, readOnly: Bool) async {
        guard !readOnly, !isScanning, !isCleaning,
              let command = command ?? item.cleanupCommand, availableCommands.contains(command),
              categories.contains(where: { $0.items.contains(item) }) else { return }
        runningCommand = command
        cleanupResult = nil
        let task = Task.detached(priority: .userInitiated) { [executor] in
            await executor.execute(item, command: command)
        }
        cleanupTask = task
        let result = await task.value
        cleanupResult = result
        activityLog.append([CleanupActivityLog.line(for: command, at: item.url, result: result)])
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
        scanTask?.cancel()
        scanGeneration += 1
        let generation = scanGeneration
        isScanning = true
        let devRoots = devRootsStore.load()
        let cloneRoot = codeSignCloneRoot
        let showsPartialResults = !hasEstimates
        scanTask = Task { [weak self, scan] in
            let model = self
            let progress: @Sendable (Int) -> Void = { count in
                Task { @MainActor in
                    model?.examinedItemCount = count
                }
            }
            let onCategory: @Sendable (CleanCategoryResult) -> Void = { category in
                Task { @MainActor in
                    model?.showPartial(category, generation: generation)
                }
            }
            let result = try? await scan(devRoots, cloneRoot, progress, showsPartialResults ? onCategory : nil)
            guard let self, !Task.isCancelled else { return }
            if let result {
                apply(result)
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

    func apply(_ result: CleanScanResult) {
        let commands = Set(result.categories.flatMap(\.items).flatMap(\.cleanupCommands))
        availableCommands = commands.filter { executor.resolve($0) != nil }
        categories = result.categories
        reclaim = result.reclaim
        runningBuildTools = result.runningBuildTools
        runningBrowsers = result.runningBrowsers
        unreadableCategories = result.unreadable
        scannedAt = Date()
        updateEstimates()
        visibleRowLimit = Self.rowPageSize
        let live = Set(result.categories.flatMap(\.items).filter(\.canTrash).map(\.url))
        selectedIDs.formIntersection(live)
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
        } else {
            selectedIDs.insert(url)
        }
    }

    func selectAll(in category: CleanCategoryID) {
        guard let result = categories.first(where: { $0.id == category }) else { return }
        selectedIDs.formUnion(result.items.filter(\.canBulkSelect).map(\.url))
    }

    func clearSelection(in category: CleanCategoryID) {
        guard let result = categories.first(where: { $0.id == category }) else { return }
        selectedIDs.subtract(result.items.map(\.url))
    }

    /// Selects or deselects an explicit set of items (used by project grouping).
    func setSelection(_ selected: Bool, for urls: [URL]) {
        if selected {
            selectedIDs.formUnion(urls)
        } else {
            selectedIDs.subtract(urls)
        }
    }

    func clearSelection() {
        selectedIDs = []
    }

    /// Logs items the user moved to the Trash, then drops them from the results.
    func recordMovedToTrash(_ urls: [URL], requested: Int? = nil) {
        failedTrashCount = max(0, (requested ?? urls.count) - urls.count)
        guard !urls.isEmpty else { return }
        let moved = Set(urls)
        var sizes: [URL: Int64] = [:]
        for item in categories.lazy.flatMap(\.items) where moved.contains(item.url) {
            sizes[item.url] = item.allocatedSize
        }
        let bytes = sizes.values.reduce(0, +)
        activityLog.append(CleanupActivityLog.lines(forTrashed: urls, bytes: bytes))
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