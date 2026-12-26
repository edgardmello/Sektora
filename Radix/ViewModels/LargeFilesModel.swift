import Combine
import Foundation

/// Owns the large-files list. The disk is scanned once at the smallest
/// threshold; the slider then filters the cached entries instantly.
@MainActor
final class LargeFilesModel: ObservableObject {
    enum SortMode: String, CaseIterable, Identifiable {
        case size
        case name

        var id: String { rawValue }
    }

    /// Slider stops, smallest to largest. The scan runs at the first stop.
    nonisolated static let thresholdSteps: [Int64] = [
        100 * 1_024 * 1_024,
        250 * 1_024 * 1_024,
        500 * 1_024 * 1_024,
        1 * 1_024 * 1_024 * 1_024,
        2 * 1_024 * 1_024 * 1_024,
        5 * 1_024 * 1_024 * 1_024,
        10 * 1_024 * 1_024 * 1_024
    ]

    @Published private(set) var entries: [LargeFileEntry] = []
    @Published var thresholdIndex = 2
    @Published var sortMode: SortMode = .size
    @Published private(set) var selectedIDs: Set<URL> = []
    @Published private(set) var isScanning = false
    @Published private(set) var scannedAt: Date?
    @Published private(set) var examinedFileCount = 0

    @Published private(set) var isIncomplete = false
    private var reclaim: CleanReclaimIndex = .empty
    private var scanTask: Task<Void, Never>?
    #if DEBUG
    var fixtureInventory: LargeFilesScanner.Inventory?
    #endif

    deinit {
        scanTask?.cancel()
    }

    nonisolated var minimumSize: Int64 { Self.thresholdSteps[0] }

    var threshold: Int64 {
        Self.thresholdSteps[min(max(thresholdIndex, 0), Self.thresholdSteps.count - 1)]
    }

    var visibleEntries: [LargeFileEntry] {
        let filtered = entries.filter { $0.allocatedSize >= threshold }
        switch sortMode {
        case .size:
            return filtered // The scanner already sorts by descending allocation.
        case .name:
            return filtered.sorted {
                $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
        }
    }

    var selectedEntries: [LargeFileEntry] {
        guard !isScanning, !selectedIDs.isEmpty else { return [] }
        let minimum = threshold
        return entries.filter { $0.allocatedSize >= minimum && $0.preview != nil && selectedIDs.contains($0.url) }
    }

    var selectedSize: Int64 {
        selectedEntries.reduce(0) { ScanIntegerMath.saturatingAdd($0, $1.allocatedSize) }
    }

    var selectedRecovery: (bytes: Int64, isPartial: Bool) {
        reclaim.estimate(for: selectedEntries.map(\.url))
    }

    var visibleTotalSize: Int64 {
        let minimum = threshold
        return entries.reduce(0) { $1.allocatedSize >= minimum ? ScanIntegerMath.saturatingAdd($0, $1.allocatedSize) : $0 }
    }

    /// Scans the home directory for files at or above the smallest threshold.
    /// Replaces any in-flight scan; keeps previous results visible meanwhile.
    func refresh() {
        scanTask?.cancel()
        #if DEBUG
        if let fixtureInventory { apply(fixtureInventory); return }
        #endif
        isScanning = true
        selectedIDs = []
        examinedFileCount = 0
        let minimum = minimumSize
        scanTask = Task { [weak self] in
            let model = self
            let result = try? await LargeFilesScanner.inventory(minimumSize: minimum) { count in
                Task { @MainActor in
                    model?.examinedFileCount = count
                }
            }
            guard let self, !Task.isCancelled else { return }
            if let result {
                self.apply(result)
            } else {
                self.cancelScan()
            }
        }
    }

    func apply(_ inventory: LargeFilesScanner.Inventory) {
        entries = inventory.entries
        reclaim = inventory.reclaim
        isIncomplete = inventory.isIncomplete
        scannedAt = Date()
        selectedIDs = []
        isScanning = false
    }

    func cancelScan() {
        scanTask?.cancel()
        entries = []
        reclaim = .empty
        selectedIDs = []
        scannedAt = nil
        isIncomplete = true
        isScanning = false
    }

    func toggleSelection(_ url: URL) {
        if selectedIDs.contains(url) {
            selectedIDs.remove(url)
        } else if !isScanning && entries.contains(where: { $0.url == url && $0.allocatedSize >= threshold && $0.preview != nil }) {
            selectedIDs.insert(url)
        }
    }

    func clearSelection() {
        selectedIDs = []
    }

    /// Drops entries that were successfully moved to the Trash.
    func removeEntries(_ urls: [URL]) {
        let removed = Set(urls)
        entries.removeAll { removed.contains($0.url) }
        selectedIDs.subtract(removed)
    }
}