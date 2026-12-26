import Combine
import SwiftUI

/// Cancellation stops the next move. The report includes prior successes.
@MainActor
final class ToolTrashProgress: ObservableObject {
    @Published private(set) var report: ToolTrashExecutor.Report?
    @Published private var task: Task<Void, Never>?
    var running: Bool { task != nil }

    func run(_ work: @escaping @MainActor () async -> ToolTrashExecutor.Report) {
        guard task == nil else { return }
        report = nil
        task = Task {
            report = await work()
            task = nil
        }
    }

    func cancel() { task?.cancel() }
}

struct ToolTrashStatus: View {
    @ObservedObject var move: ToolTrashProgress

    var body: some View {
        if move.running {
            Button(String(localized: "Cancel")) { move.cancel() }.padding(.top, 8)
        } else if let report = move.report {
            VStack(spacing: 3) {
                if !report.moved.isEmpty {
                    Text(verbatim: String(localized: "Pending in Trash") + " · " + String(report.moved.count))
                }
                if report.interrupted > 0 { Text(String(localized: "Cleanup cancelled.")) }
                let remaining = report.interrupted + report.failed.count + report.blocked.count
                if remaining > 0 {
                    Text(String(format: String(localized: "%lld items could not be moved to the Trash."), remaining))
                        .foregroundStyle(.orange)
                }
                ForEach(report.observations, id: \.parent) { observation in
                    Text(verbatim: observation.volume + " · " + observedChange(observation.change))
                }
            }.font(.caption).foregroundStyle(.secondary).padding(.top, 8)
        }
    }
}

func observedChange(_ bytes: Int64?) -> String {
    guard let bytes else { return String(localized: "Cleanup finished. Free space could not be measured.") }
    let sign = bytes < 0 ? "−" : "+"
    return String(localized: "Observed free space change") + " " + sign + RadixFormatters.size(abs(bytes))
        + " · " + String(localized: "Other processes can also change free space.")
}

/// Shared by Clean, AI Usage and Large Files. Trash does not release the allocation
/// until the selected items are removed from it.
struct CleanupSelectionSummary: View {
    let count: Int
    let allocated: Int64
    let recovery: (bytes: Int64, isPartial: Bool)

    var body: some View {
        let label = recovery.isPartial ? String(localized: "Partial estimate") : String(localized: "Estimated recovery")
        VStack(alignment: .leading, spacing: 1) {
            Text(String(format: String(localized: "%lld selected · %@"), count,
                        String(localized: "Allocated") + " " + RadixFormatters.size(allocated)))
                .font(.callout.monospacedDigit())
            Text(label + " ~" + RadixFormatters.size(recovery.bytes))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .help(String(localized: "Estimated after emptying the selected items"))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 4)
        .background(.quaternary, in: Capsule())
        .accessibilityElement(children: .combine)
    }
}
