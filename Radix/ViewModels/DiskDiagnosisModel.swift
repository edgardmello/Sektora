import Combine
import Foundation

/// Owns the lightweight per-disk free-space history and the configurable
/// low-space alert. Sampling runs on its own timer, independent of the full
/// scan engine. When a disk crosses below its threshold the model fires
/// `onAlert` once (edge-triggered) so the app can open that disk's diagnosis.
@MainActor
final class DiskDiagnosisModel: ObservableObject {
    @Published private(set) var trends: [DiskSpaceTrend] = []
    @Published var selectedDiskID: String?
    @Published private(set) var alertSettings: LowSpaceAlertSettings
    @Published private(set) var lastAlertDiskID: String?
    @Published private(set) var isRefreshing = false
    @Published private(set) var mounted: Set<String> = []
    @Published private(set) var samplingFolders = false
    @Published private(set) var coveragePartial = false
    @Published private(set) var growth = FolderGrowthHistory()
    @Published private(set) var cleanupDates: [String: Date]
    private let folderSampler = FolderGrowthSampler()
    private let foldersURL: URL
    private var restored = false

    /// Set by the app to open the diagnosis screen for the alerting disk.
    var onAlert: ((String) -> Void)?

    static let sampleInterval: TimeInterval = 300
    private static let settingsKey = "diskDiagnosis.alertSettings"
    private static let stateKey = "diskDiagnosis.alertState"
    private static let cleanupKey = "diskDiagnosis.cleanupDates"

    private var history: DiskSpaceHistoryStore
    private var alertState: LowSpaceAlertState
    private let historyURL: URL
    private let defaults: UserDefaults
    private let sampler: @Sendable () -> [DiskSpaceSample]
    private var loopTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?

    init(
        directoryURL: URL? = nil,
        defaults: UserDefaults = .standard,
        sampler: @escaping @Sendable () -> [DiskSpaceSample] = { VolumeSpaceSampler.samples() }
    ) {
        let directory = directoryURL ?? Self.defaultDirectory()
        self.historyURL = directory.appendingPathComponent("DiskSpaceHistory.json")
        self.defaults = defaults
        self.sampler = sampler
        self.foldersURL = directory.appendingPathComponent("FolderGrowth.json")
        self.history = DiskSpaceHistoryStore()
        self.cleanupDates = defaults.dictionary(forKey: Self.cleanupKey) as? [String: Date] ?? [:]
        self.alertSettings = Self.loadSettings(defaults: defaults)
        self.alertState = Self.loadState(defaults: defaults)
        recomputeTrends()
    }

    static func defaultDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("Sektora", isDirectory: true)
    }

    // MARK: Lifecycle

    func start() {
        guard loopTask == nil else { return }
        refreshNow()
        loopTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.sampleInterval))
                guard !Task.isCancelled else { return }
                self?.refreshNow()
            }
        }
    }

    func stop() {
        loopTask?.cancel()
        loopTask = nil
    }

    func refreshNow() {
        guard refreshTask == nil else { return }
        isRefreshing = true
        let sampler = self.sampler
        let first = !restored
        let historyURL = self.historyURL, foldersURL = self.foldersURL
        refreshTask = Task { [weak self] in
            let (samples, diskHistory, records) = await Task.detached(priority: .utility) {
                let history = first ? DiskSpaceHistoryStore.load(from: historyURL) : nil
                let folders = first ? (try? JSONDecoder().decode(
                    FolderGrowthHistory.self, from: Data(contentsOf: foldersURL)
                )) : nil
                return (sampler(), history, folders)
            }.value
            guard let self else { return }
            defer { isRefreshing = false; refreshTask = nil }
            if let diskHistory { history = diskHistory }
            if let records { growth = records }
            restored = true
            let now = Date()
            ingest(samples, now: now)
            let roots = CleanDevRootsStore(defaults: defaults).load()
            let update = await folderSampler.sample(roots: roots, disks: samples, now: now, cleanup: cleanupDates)
            samplingFolders = update.pending
            let oldCount = growth.records.count
            growth.record(update.rows, now: now)
            let copy = history
            let changes = update.rows.isEmpty && oldCount == growth.records.count ? nil : growth
            let saved = await Task.detached(priority: .utility) {
                do {
                    try copy.save(to: historyURL)
                    if let changes { try JSONEncoder().encode(changes).write(to: foldersURL, options: .atomic) }
                    return true
                } catch { return false }
            }.value
            coveragePartial = update.partial || !saved
        }
    }

    /// Records samples, evaluates the alert edge, and refreshes published trends.
    /// Exposed so tests can drive the model with simulated samples.
    func ingest(_ samples: [DiskSpaceSample], now: Date = Date()) {
        mounted = Set(samples.map(\.diskID))
        for sample in samples {
            history.record(sample, now: now)
            let decision = LowSpaceAlertEvaluator.evaluate(
                diskID: sample.diskID,
                freeBytes: sample.freeBytes,
                isInternal: sample.isInternal,
                settings: alertSettings,
                state: &alertState
            )
            if decision == .fire || decision == .critical {
                lastAlertDiskID = sample.diskID
                onAlert?(sample.diskID)
            }
        }
        history.prune(now: now)
        Self.saveState(alertState, defaults: defaults)
        recomputeTrends()
    }

    func trend(for diskID: String) -> DiskSpaceTrend? {
        trends.first(where: { $0.diskID == diskID })
    }

    func selectDisk(_ diskID: String) {
        selectedDiskID = diskID
    }

    func freeChange(diskID: String, since start: Date?) -> Int64? {
        guard let start, let last = history.latest(for: diskID),
              let first = history.history(for: diskID).first(where: { $0.sampledAt >= start }),
              first.sampledAt < last.sampledAt, first.sampledAt.timeIntervalSince(start) < 86400 else { return nil }
        return last.freeBytes - first.freeBytes
    }

    func recordCleanup(at date: Date, url: URL) {
        let disks = history.diskIDs.compactMap { mounted.contains($0) ? history.latest(for: $0) : nil }
        guard let id = DiskSpaceSample.owner(of: url, disks: disks)?.diskID else { return }
        cleanupDates[id] = date
        defaults.set(cleanupDates, forKey: Self.cleanupKey)
    }

    func isCritical(_ trend: DiskSpaceTrend) -> Bool {
        alertSettings.isEnabled && trend.isInternal &&
            alertSettings.mutedDiskIDs?.contains(trend.diskID) != true &&
            trend.currentFreeBytes < alertSettings.criticalThresholdBytes
    }

    func setMuted(_ muted: Bool, diskID: String) {
        var mutedDisks = alertSettings.mutedDiskIDs ?? []
        if muted { mutedDisks.insert(diskID) } else { mutedDisks.remove(diskID) }
        alertSettings.mutedDiskIDs = mutedDisks
        saveSettings()
    }

    func setCriticalThresholdGB(_ gb: Double) {
        alertSettings.criticalThresholdBytes = Int64(gb * 1_000_000_000)
        saveSettings()
    }

    // MARK: Settings

    func setAlertsEnabled(_ enabled: Bool) {
        alertSettings.isEnabled = enabled
        saveSettings()
    }

    func setInternalThresholdGB(_ gigabytes: Double) {
        alertSettings.internalThresholdBytes = max(Int64(0), Int64(gigabytes * 1_000_000_000))
        saveSettings()
    }

    func setExternalThresholdGB(_ gigabytes: Double?) {
        alertSettings.externalThresholdBytes = gigabytes.map { max(Int64(0), Int64($0 * 1_000_000_000)) }
        saveSettings()
    }

    // MARK: Private

    private func recomputeTrends() {
        trends = history.diskIDs.compactMap { id in
            guard let first = history.reference(for: id), let last = history.latest(for: id) else { return nil }
            return DiskSpaceTrendBuilder.trend(for: id, history: [first, last])
        }
        if selectedDiskID == nil || !trends.contains(where: { $0.diskID == selectedDiskID }) {
            selectedDiskID = trends.first(where: { $0.isInternal })?.diskID ?? trends.first?.diskID
        }
    }

    private func saveSettings() {
        if let data = try? JSONEncoder().encode(alertSettings) {
            defaults.set(data, forKey: Self.settingsKey)
        }
    }

    /// The saved alert settings; every change is saved at once, so this matches a
    /// live model's `alertSettings` without instantiating one.
    static func loadSettings(defaults: UserDefaults = .standard) -> LowSpaceAlertSettings {
        guard let data = defaults.data(forKey: settingsKey),
              let settings = try? JSONDecoder().decode(LowSpaceAlertSettings.self, from: data) else {
            return .defaults
        }
        return settings
    }

    private static func loadState(defaults: UserDefaults) -> LowSpaceAlertState {
        guard let data = defaults.data(forKey: stateKey),
              let state = try? JSONDecoder().decode(LowSpaceAlertState.self, from: data) else {
            return LowSpaceAlertState()
        }
        return state
    }

    private static func saveState(_ state: LowSpaceAlertState, defaults: UserDefaults) {
        if let data = try? JSONEncoder().encode(state) {
            defaults.set(data, forKey: stateKey)
        }
    }
}
