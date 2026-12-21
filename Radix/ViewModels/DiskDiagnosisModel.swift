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

    /// Set by the app to open the diagnosis screen for the alerting disk.
    var onAlert: ((String) -> Void)?

    static let sampleInterval: TimeInterval = 300
    private static let settingsKey = "diskDiagnosis.alertSettings"
    private static let stateKey = "diskDiagnosis.alertState"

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
        self.history = DiskSpaceHistoryStore.load(from: historyURL)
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
        refreshTask = Task { [weak self] in
            let samples = await Task.detached(priority: .utility) { sampler() }.value
            guard let self else { return }
            self.ingest(samples, now: Date())
            self.isRefreshing = false
            self.refreshTask = nil
        }
    }

    /// Records samples, evaluates the alert edge, and refreshes published trends.
    /// Exposed so tests can drive the model with simulated samples.
    func ingest(_ samples: [DiskSpaceSample], now: Date = Date()) {
        for sample in samples {
            history.record(sample, now: now)
            let decision = LowSpaceAlertEvaluator.evaluate(
                diskID: sample.diskID,
                freeBytes: sample.freeBytes,
                isInternal: sample.isInternal,
                settings: alertSettings,
                state: &alertState
            )
            if decision == .fire {
                lastAlertDiskID = sample.diskID
                onAlert?(sample.diskID)
            }
        }
        history.prune(now: now)
        persist()
        recomputeTrends()
    }

    func trend(for diskID: String) -> DiskSpaceTrend? {
        trends.first(where: { $0.diskID == diskID })
    }

    func selectDisk(_ diskID: String) {
        selectedDiskID = diskID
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
        trends = history.diskIDs.compactMap { DiskSpaceTrendBuilder.trend(for: $0, history: history.history(for: $0)) }
        if selectedDiskID == nil || !trends.contains(where: { $0.diskID == selectedDiskID }) {
            selectedDiskID = trends.first(where: { $0.isInternal })?.diskID ?? trends.first?.diskID
        }
    }

    private func persist() {
        try? history.save(to: historyURL)
        Self.saveState(alertState, defaults: defaults)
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
