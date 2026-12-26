import Combine
import Darwin
import Foundation

/// Drives the live system monitor. Sampling runs off the main actor; only the
/// derived snapshot and history are published.
@MainActor
final class SystemMonitorModel: ObservableObject {
    @Published private(set) var snapshot: SystemMonitorSnapshot?
    @Published private(set) var history = MonitorHistory(capacity: 90)
    @Published private(set) var isRunning = false

    @Published private(set) var releasing = false
    @Published private(set) var releasedBytes: Int64?
    private let release: @Sendable () -> Int

    let sampleInterval: Duration
    private var samplingTask: Task<Void, Never>?
    private var previousRawSample: SystemMonitorRawSample?

    init(sampleInterval: Duration = .seconds(2), initial: SystemMonitorSnapshot? = nil,
         release: @escaping @Sendable () -> Int = { malloc_zone_pressure_relief(nil, 0) }) {
        self.release = release
        snapshot = initial
        self.sampleInterval = sampleInterval
    }

    func releaseUnusedMemory() async {
        guard !releasing else { return }
        releasing = true
        releasedBytes = nil
        let bytes = await Task.detached(priority: .utility, operation: release).value
        releasedBytes = Int64(max(0, bytes))
        releasing = false
    }

    deinit {
        samplingTask?.cancel()
    }

    func start() {
        guard !isRunning else { return }
        isRunning = true
        samplingTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.sampleOnce()
                do {
                    try await Task.sleep(for: self.sampleInterval)
                } catch {
                    return
                }
            }
        }
    }

    func stop() {
        samplingTask?.cancel()
        samplingTask = nil
        isRunning = false
    }

    /// Takes one sample immediately (used when the monitor or menu bar panel
    /// becomes visible so data appears without waiting for the next tick).
    func sampleOnce() async {
        let raw = await Task.detached(priority: .utility) {
            SystemMonitorSampler.sampleRaw()
        }.value
        guard !Task.isCancelled else { return }
        let snapshot = SystemMonitorMath.makeSnapshot(raw: raw, previous: previousRawSample)
        previousRawSample = raw
        self.snapshot = snapshot
        history.append(snapshot)
    }
}