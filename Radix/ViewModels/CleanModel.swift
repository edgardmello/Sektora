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
    @Published var expandedCategory: CleanCategoryID?
    @Published private(set) var runningBuildTools: [String] = []

    @Published private(set) var runningCommand: CacheCleanup?
    @Published private(set) var cleanupResult: CacheCleanupExecutor.Result?
    @Published private(set) var availableCommands: Set<CacheCleanup> = []
    private let executor: CacheCleanupExecutor
    let devRootsStore: CleanDevRootsStore
    private var cleanupTask: Task<CacheCleanupExecutor.Result, Never>?
    private var scanTask: Task<Void, Never>?

    init(devRootsStore: CleanDevRootsStore = CleanDevRootsStore(), executor: CacheCleanupExecutor = .init()) {
        self.executor = executor
        self.devRootsStore = devRootsStore
    }

    deinit {
        cleanupTask?.cancel()
        scanTask?.cancel()
    }

    var totalCleanableSize: Int64 {
        categories.lazy.flatMap(\.items).reduce(0) { total, item in
            let available = item.cleanupCommand.map(availableCommands.contains) ?? false
            return total + (item.canTrash || (item.category != .dockerData && available) ? item.allocatedSize : 0)
        }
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

    func runConfirmedCleanup(_ item: CleanItem, readOnly: Bool) async {
        guard !readOnly, !isScanning, runningCommand == nil,
              let command = item.cleanupCommand, availableCommands.contains(command),
              categories.contains(where: { $0.items.contains(item) }) else { return }
        runningCommand = command
        cleanupResult = nil
        let task = Task.detached(priority: .userInitiated) { [executor] in
            await executor.execute(item)
        }
        cleanupTask = task
        cleanupResult = await task.value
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
        guard runningCommand == nil else { return }
        scanTask?.cancel()
        isScanning = true
        let devRoots = devRootsStore.load()
        scanTask = Task { [weak self] in
            let model = self
            let result = try? await CleanScanner.scan(devRoots: devRoots) { count in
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
        runningBuildTools = result.runningBuildTools
        scannedAt = Date()
        let live = Set(result.categories.flatMap(\.items).filter(\.canTrash).map(\.url))
        selectedIDs.formIntersection(live)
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

    /// Drops items that were successfully moved to the Trash, across every
    /// category (an old download can also be a duplicate download).
    func removeItems(_ urls: [URL]) {
        let removed = Set(urls)
        categories = categories.map { result in
            CleanCategoryResult(id: result.id, items: result.items.filter { !removed.contains($0.url) })
        }
        selectedIDs.subtract(removed)
    }
}