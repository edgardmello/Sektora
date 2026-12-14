import Foundation

/// Configurable low-space alert. The internal SSD defaults to 25 GB; external
/// disks have no alert until a threshold is configured (`nil`).
nonisolated struct LowSpaceAlertSettings: Codable, Sendable, Equatable {
    var isEnabled: Bool
    var internalThresholdBytes: Int64
    var externalThresholdBytes: Int64?

    static let defaults = LowSpaceAlertSettings(
        isEnabled: true,
        internalThresholdBytes: 25 * 1_000_000_000,
        externalThresholdBytes: nil
    )

    func threshold(forInternal isInternal: Bool) -> Int64? {
        isInternal ? internalThresholdBytes : externalThresholdBytes
    }
}

/// Per-disk edge state: whether the disk was already below its threshold on the
/// previous sample. Persisted so a relaunch does not re-fire a standing warning.
nonisolated struct LowSpaceAlertState: Codable, Sendable, Equatable {
    var belowByDisk: [String: Bool] = [:]
}

nonisolated enum LowSpaceAlertDecision: Equatable, Sendable {
    /// Crossed from at/above the threshold to below it — open the diagnosis once.
    case fire
    /// Still below the threshold after already firing — do not repeat.
    case suppressed
    /// Recovered to at/above the threshold — re-arms the alert.
    case recovered
    /// Comfortably above the threshold; nothing to do.
    case idle
    /// No alert configured for this disk, or alerts disabled.
    case disabled
}

nonisolated enum LowSpaceAlertEvaluator {
    /// Edge-triggered evaluation. Mutates `state` to remember the new below/above
    /// position so the warning fires only on the crossing, not on every sample
    /// while the disk stays low.
    static func evaluate(
        diskID: String,
        freeBytes: Int64,
        isInternal: Bool,
        settings: LowSpaceAlertSettings,
        state: inout LowSpaceAlertState
    ) -> LowSpaceAlertDecision {
        guard settings.isEnabled,
              let threshold = settings.threshold(forInternal: isInternal),
              threshold > 0 else {
            return .disabled
        }
        let below = freeBytes < threshold
        let wasBelow = state.belowByDisk[diskID] ?? false
        state.belowByDisk[diskID] = below
        switch (below, wasBelow) {
        case (true, false): return .fire
        case (true, true): return .suppressed
        case (false, true): return .recovered
        case (false, false): return .idle
        }
    }
}
