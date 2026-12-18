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
    /// Estimated space freed by cleaning every cleanable item, refreshed with `categories`.
    private(set) var estimatedCleanableSize: Int64 = 0
    private var reclaim = CleanReclaimIndex.empty
    private var categoryEstimates: [CleanCategoryID: Int64] = [:]

    @Published private(set) var runningCommand: CacheCleanup?
    @Published private(set) var cleanupResult: CacheCleanupExecutor.Result?
    @Published private(set) var availableCommands: Set<CacheCleanup> = []
    @Published private(set) var isDeletingClones = false
    @Published private(set) var cloneReport: CodeSignClonePruneReport?
    /// Opt-in weekly unattended removal of unused browser clones.
    @Published var autoDeletesClones: Bool {
        didSet { defaults.set(autoDeletesClones, forKey: Self.autoDeleteKey) }
    }
    private let executor: CacheCleanupExecutor
    private let cloneRemover: CodeSignCloneRemover
    private let codeSignCloneRoot: URL?
    private let activityLog: CleanupActivityLog
    private let defaults: UserDefaults
    let devRootsStore: CleanDevRootsStore
    private var cleanupTask: Task<CacheCleanupExecutor.Result, Never>?
    private var scanTask: Task<Void, Never>?
    private var scheduleTask: Task<Void, Never>?

    private static let autoDeleteKey = "clean.autoDeleteCodeSignClones"
    private static let lastAutoDeleteKey = "clean.lastAutoDeleteCodeSignClones"
    private static let scheduleCheckInterval: Duration = .seconds(3600)

    init(
        devRootsStore: CleanDevRootsStore = CleanDevRootsStore(),
        executor: CacheCleanupExecutor = .init(),
        cloneRemover: CodeSignCloneRemover = .init(),
        codeSignCloneRoot: URL? = CodeSignCloneScanner.userRoot(),
        activityLog: CleanupActivityLog = .standard,
        defaults: UserDefaults = .standard
    ) {
        self.executor = executor
        self.devRootsStore = devRootsStore
        self.cloneRemover = cloneRemover
        self.codeSignCloneRoot = codeSignCloneRoot
        self.activityLog = activityLog
        self.defaults = defaults
        self.autoDeletesClones = defaults.bool(forKey: Self.autoDeleteKey)
    }

    deinit {
        cleanupTask?.cancel()
        scanTask?.cancel()
        scheduleTask?.cancel()
    }

    var totalCleanableSize: Int64 {
        categories.lazy.flatMap(\.items).filter(isCleanable).reduce(0) { $0 + $1.allocatedSize }
    }

    private func isCleanable(_ item: CleanItem) -> Bool {
        let available = item.cleanupCommand.map(availableCommands.contains) ?? false
        let removableClone = item.deletesPermanently && item.codeSignBlock == nil
        return item.canTrash || removableClone || (item.category != .dockerData && available)
    }

    /// The one rule for which items get a freed-space estimate: Docker data has none.
    private static func hasEstimate(_ category: CleanCategoryID) -> Bool {
        category != .dockerData
    }

    /// Estimated space deleting `items` frees, counting storage they share with
    /// anything else as kept. Items without an estimate count as 0.
    func freedSize(for items: some Sequence<CleanItem>) -> Int64 {
        reclaim.reclaimableBytes(for: items.lazy.filter { Self.hasEstimate($0.category) }.map(\.url))
    }

    /// Estimated space freed by the whole category, or nil when it has no estimate.
    func estimatedSize(for category: CleanCategoryID) -> Int64? {
        Self.hasEstimate(category) ? categoryEstimates[category] ?? 0 : nil
    }

    /// Estimated space freed by `item` alone, or nil when it has no estimate.
    func estimatedSize(for item: CleanItem) -> Int64? {
        Self.hasEstimate(item.category) ? freedSize(for: [item]) : nil
    }

    private func updateEstimates() {
        estimatedCleanableSize = freedSize(for: categories.lazy.flatMap(\.items).filter(isCleanable))
        categoryEstimates = Dictionary(categories.map { ($0.id, freedSize(for: $0.items)) }) { first, _ in first }
    }

    func size(for risk: CleanRisk) -> Int64 {
        categories.filter { $0.risk == risk }.reduce(0) { $0 + $1.totalSize }
    }

    func items(for risk: CleanRisk) -> [CleanCategoryResult] {
        categories.filter { $0.risk == risk && !$0.items.isEmpty }
    }

    var selectedItems: [CleanItem] {
        categories.flatMap(\.items).filter { $0.canTrash && selectedIDs.contains($0.url) }
    }

    var selectedSize: Int64 {
        selectedItems.reduce(0) { $0 + $1.allocatedSize }
    }

    var selectedFreedSize: Int64 {
        freedSize(for: selectedItems)
    }

    /// Browser clones that are not in use and old enough to remove now.
    var removableClones: [CleanItem] {
        categories.first { $0.id == .browserCodeSignClones }?.items.filter { $0.codeSignBlock == nil } ?? []
    }

    var removableClonesFreedSize: Int64 {
        freedSize(for: removableClones)
    }

    /// Permanently removes the listed removable clones after the user confirmed.
    /// Each clone is revalidated and its processes rechecked right before removal.
    func deleteRemovableClones(readOnly: Bool) async {
        let urls = removableClones.map(\.url)
        guard !readOnly, !isScanning, !isDeletingClones, runningCommand == nil,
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
        guard autoDeletesClones, !readOnly, !isScanning, !isDeletingClones, runningCommand == nil,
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

    func runConfirmedCleanup(_ item: CleanItem, readOnly: Bool) async {
        guard !readOnly, !isScanning, !isDeletingClones, runningCommand == nil,
              let command = item.cleanupCommand, availableCommands.contains(command),
              categories.contains(where: { $0.items.contains(item) }) else { return }
        runningCommand = command
        cleanupResult = nil
        let task = Task.detached(priority: .userInitiated) { [executor] in
            await executor.execute(item)
        }
        cleanupTask = task
        let result = await task.value
        cleanupResult = result
        activityLog.append([CleanupActivityLog.line(for: command, at: item.url, result: result)])
        cleanupTask = nil
        runningCommand = nil
        refresh()
    }

    func cancelCleanup() {
        cleanupTask?.cancel()
    }

    /// Runs a full clean scan. Replaces any in-flight scan; keeps previous
    /// results visible meanwhile.
    func refresh() {
        guard runningCommand == nil, !isDeletingClones else { return }
        scanTask?.cancel()
        isScanning = true
        let devRoots = devRootsStore.load()
        let cloneRoot = codeSignCloneRoot
        scanTask = Task { [weak self] in
            let model = self
            let result = try? await CleanScanner.scan(devRoots: devRoots, codeSignCloneRoot: cloneRoot) { count in
                Task { @MainActor in
                    model?.examinedItemCount = count
                }
            }
            guard let self, !Task.isCancelled else { return }
            if let result {
                apply(result)
            }
            self.isScanning = false
        }
    }

    func apply(_ result: CleanScanResult) {
        let commands = Set(result.categories.flatMap(\.items).compactMap(\.cleanupCommand))
        availableCommands = commands.filter { executor.resolve($0) != nil }
        categories = result.categories
        reclaim = result.reclaim
        updateEstimates()
        runningBuildTools = result.runningBuildTools
        scannedAt = Date()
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
        selectedIDs.formUnion(result.items.filter(\.canTrash).map(\.url))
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
    func recordMovedToTrash(_ urls: [URL]) {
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