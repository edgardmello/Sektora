import Foundation

/// Append-only record of every cleanup Sektora performs, with free space
/// before and after, at `~/Library/Logs/Sektora/cleanup.log`.
nonisolated struct CleanupActivityLog: Sendable {
    let fileURL: URL

    nonisolated static let standard = CleanupActivityLog(
        fileURL: FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/Sektora/cleanup.log")
    )

    func append(_ lines: [String], at date: Date = Date()) {
        guard !lines.isEmpty else { return }
        let stamp = date.formatted(.iso8601)
        let text = lines.map { "\(stamp) \($0)\n" }.joined()
        let directory = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if let handle = try? FileHandle(forWritingTo: fileURL) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(text.utf8))
        } else {
            try? Data(text.utf8).write(to: fileURL, options: .atomic)
        }
    }

    /// Log lines for one clone removal run.
    nonisolated static func lines(for report: CodeSignClonePruneReport, trigger: String) -> [String] {
        var lines = ["[\(trigger)] code_sign_clone: removed \(report.removed.count), "
            + "skipped \(report.skipped.count), failed \(report.failed.count), "
            + "estimated \(report.removedBytes) B, free before \(report.freeBefore.map(String.init) ?? "?") B, "
            + "free after \(report.freeAfter.map(String.init) ?? "?") B"]
        lines += report.removed.map { "  removed \($0.path)" }
        lines += report.skipped.map { "  skipped \($0.url.path) (\($0.reason))" }
        lines += report.failed.map { "  failed \($0.path)" }
        return lines
    }

    /// Log line for one confirmed cache cleanup command.
    nonisolated static func line(
        for command: CacheCleanup, at url: URL, result: CacheCleanupExecutor.Result
    ) -> String {
        let outcome = switch result {
        case .completed(let gain?): "completed, gained \(gain) B"
        case .completed(nil): "completed, gain unknown"
        case .unavailable: "unavailable"
        case .failed: "failed"
        case .cancelled: "cancelled"
        case .timedOut: "timed out"
        case .inUse: "not run, cache in use by other processes"
        }
        return "[manual] \(command.display) at \(url.path): \(outcome)"
    }

    /// Log lines for one confirmed permanent deletion (Trash contents or snapshots).
    nonisolated static func lines(for report: PermanentDeletionReport) -> [String] {
        ["[manual] deleted permanently: \(report.removed.count) items, failed \(report.failed.count), "
            + "estimated \(report.estimatedBytes) B, free before \(report.freeBefore.map(String.init) ?? "?") B, "
            + "free after \(report.freeAfter.map(String.init) ?? "?") B"]
            + report.removed.map { "  deleted \($0.path)" }
            + report.failed.map { "  failed \($0.path)" }
    }

    /// Log lines for items the Clean tool moved to the Trash.
    nonisolated static func lines(forTrashed urls: [URL], bytes: Int64) -> [String] {
        ["[manual] moved to Trash: \(urls.count) items, \(bytes) B"] + urls.map { "  trashed \($0.path)" }
    }
}
