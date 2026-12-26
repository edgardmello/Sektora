import Darwin
import Foundation

/// Append-only record of every cleanup Sektora performs, with free space
/// before and after, at `~/Library/Logs/Sektora/cleanup.log`.
nonisolated struct CleanupActivityLog: Sendable {
    let fileURL: URL

    nonisolated static let standard = CleanupActivityLog(
        fileURL: FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/Sektora/cleanup.log")
    )

    @concurrent func append(_ lines: [String], at date: Date = Date()) async {
        guard !lines.isEmpty else { return }
        let stamp = date.formatted(.iso8601)
        let text = lines.map { "\(stamp) \($0)\n" }.joined()
        let directory = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard let path = CleanupPreview.safePath(fileURL) else { return }
        let descriptor = open(path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard descriptor >= 0 else { return }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_nlink == 1, info.st_uid == getuid() else { return }
        try? handle.write(contentsOf: Data(text.utf8))
    }

    /// Log lines for one clone removal run.
    nonisolated static func lines(for report: CodeSignClonePruneReport, trigger: String) -> [String] {
        ["[\(trigger)] code_sign_clone: removed \(report.removed.count), "
            + "skipped \(report.skipped.count), failed \(report.failed.count), "
            + "estimated \(report.removedBytes) B, free before \(report.freeBefore.map(String.init) ?? "?") B, "
            + "free after \(report.freeAfter.map(String.init) ?? "?") B"]
    }

    /// Log line for one confirmed cache cleanup command.
    nonisolated static func line(
        for command: CacheCleanup, result: CacheCleanupExecutor.Result
    ) -> String {
        let outcome = switch result {
        case .completed(let gain?): "completed, observed change \(gain) B"
        case .completed(nil): "completed, change unknown"
        case .unavailable: "unavailable"
        case .failed: "failed"
        case .cancelled: "cancelled"
        case .timedOut: "timed out"
        case .inUse: "not run, cache in use by other processes"
        }
        return "[manual] \(command.display): \(outcome)"
    }

    /// Log lines for one confirmed permanent Trash deletion.
    nonisolated static func lines(for report: PermanentDeletionReport) -> [String] {
        ["[manual] deleted permanently: \(report.removed.count) items, failed \(report.failed.count), "
            + "estimated \(report.estimatedBytes) B, free before \(report.freeBefore.map(String.init) ?? "?") B, "
            + "free after \(report.freeAfter.map(String.init) ?? "?") B"]
    }

    /// Log lines for items the Clean tool moved to the Trash.
    nonisolated static func line(for report: ToolTrashExecutor.Report) -> String {
        let reasons = report.reasons.map { "\($0.key.rawValue)=\($0.value)" }.sorted()
        let summary = "[manual] trash moved \(report.moved.count), blocked \(report.blocked.count), "
            + "failed \(report.failed.count), interrupted \(report.interrupted)"
        return ([summary] + reasons).joined(separator: ", ")
    }

    nonisolated static func lines(forTrashed urls: [URL], bytes: Int64) -> [String] {
        ["[manual] moved to Trash: \(urls.count) items, \(bytes) B"]
    }
}
