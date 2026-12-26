import Foundation
import os

nonisolated enum GrowthWindow: CaseIterable, Hashable, Sendable {
    case today, week, month, cleanup

    func start(now: Date, cleanup: Date?, calendar: Calendar = .current) -> Date? {
        switch self {
        case .today: calendar.startOfDay(for: now)
        case .week: calendar.date(byAdding: .day, value: -7, to: now)
        case .month: calendar.date(byAdding: .day, value: -30, to: now)
        case .cleanup: cleanup
        }
    }
}

nonisolated struct FolderMeasurement: Codable, Sendable, Identifiable {
    let diskID: String
    let relativePath: String
    let date: Date
    var bytes: Int64 = 0
    var recentBytes: Int64? = 0
    var partial = false

    var id: String { diskID + "/" + relativePath }
}

nonisolated struct FolderGrowth: Sendable, Identifiable {
    let current: FolderMeasurement
    let reference: Date?
    let growth: Int64?
    let hasGap: Bool
    var id: String { current.id }
}

/// Keep the first and last measurement per day. No individual filenames,
/// command lines or agent identifiers are collected.
nonisolated struct FolderGrowthHistory: Codable, Sendable {
    private(set) var records: [String: [FolderMeasurement]] = [:]

    mutating func record(_ rows: [FolderMeasurement], now: Date, calendar: Calendar = .current) {
        let cutoff = now.addingTimeInterval(-35 * 86400)
        for (id, values) in records where (values.first?.date ?? .distantPast) < cutoff {
            let retained = values.filter { $0.date >= cutoff }
            records[id] = retained.isEmpty ? nil : retained
        }
        for row in rows where row.date >= cutoff {
            var series = records[row.id] ?? []
            guard series.last?.date ?? .distantPast < row.date else { continue }
            if series.count >= 2, calendar.isDate(series[series.count - 2].date, inSameDayAs: row.date) {
                series.removeLast()
            }
            series.append(row)
            records[row.id] = series
        }
    }

    func changes(diskID: String, start: Date?, now: Date) -> [FolderGrowth] {
        records.values.compactMap { series -> FolderGrowth? in
            guard let latest = series.last, latest.diskID == diskID else { return nil }
            let history = start.map { date in series.filter { $0.date >= date } } ?? []
            let reference = history.first
            let gap = latest.partial || latest.date < now.addingTimeInterval(-86400)
                || history.contains { $0.partial }
                || zip(history, history.dropFirst()).contains { $1.date.timeIntervalSince($0.date) > 36 * 3600 }
                || (reference?.date.timeIntervalSince(start ?? now) ?? 0) > 86400
            let delta = reference.flatMap {
                $0.date < latest.date && !$0.partial && !latest.partial ? latest.bytes - $0.bytes : nil
            }
            return FolderGrowth(current: latest, reference: delta == nil ? nil : reference?.date,
                                growth: delta, hasGap: gap)
        }.sorted { ($0.growth ?? .min, $0.current.bytes) > ($1.growth ?? .min, $1.current.bytes) }
    }
}

extension DiskSpaceSample {
    nonisolated static func owner(of url: URL, disks: [Self]) -> Self? {
        let path = url.path
        return disks.filter {
            if $0.mountPath == "/" { return !path.hasPrefix("/Volumes/") }
            return path == $0.mountPath || path.hasPrefix($0.mountPath + "/")
        }.max { $0.mountPath.count < $1.mountPath.count }
    }
}

/// A resumable metadata-only walk. Each capacity tick advances at most one
/// bounded slice. A completed root rests for six hours before starting over.
actor FolderGrowthSampler {
    private var active: Cursor?
    private var lastVisit: [String: Date] = [:]

    struct Update: Sendable {
        let rows: [FolderMeasurement]
        let pending: Bool
        let partial: Bool
    }

    func sample(
        roots: [URL], disks: [DiskSpaceSample], now: Date,
        limit: Int = 15_000, cleanup: [String: Date] = [:]
    ) -> Update {
        let valid = roots.filter { !CleanupSafety.blocksProject($0) && ArtifactGitProbe.verifiedPath($0) != nil }
            .sorted { $0.path.count < $1.path.count }
        var queue: [(URL, DiskSpaceSample)] = []
        var partial = valid.count < roots.count
        for root in valid {
            guard let disk = DiskSpaceSample.owner(of: root, disks: disks), !disk.diskID.hasPrefix("path:") else {
                partial = true
                continue
            }
            if queue.contains(where: {
                $0.1.diskID == disk.diskID && (root.path == $0.0.path || root.path.hasPrefix($0.0.path + "/"))
            }) { continue }
            queue.append((root, disk))
        }
        if let cursor = active, (cleanup[cursor.disk.diskID] ?? .distantPast) > cursor.started ||
            !queue.contains(where: { $0.0 == cursor.root && $0.1.diskID == cursor.disk.diskID }) {
            active = nil
            partial = true
        }
        if active == nil, let (root, disk) = queue.first(where: {
            let previous = lastVisit[$0.1.diskID + $0.0.path] ?? .distantPast
            return now.timeIntervalSince(previous) >= 6 * 3600 || (cleanup[$0.1.diskID] ?? .distantPast) > previous
        }) {
            active = Cursor(root: root, disk: disk, started: now)
            lastVisit[disk.diskID + root.path] = now
        }
        guard let cursor = active else { return Update(rows: [], pending: false, partial: partial) }
        let deadline = ContinuousClock.now + .milliseconds(400)
        for _ in 0..<limit {
            guard !Task.isCancelled, ContinuousClock.now < deadline else { break }
            guard cursor.advance() else {
                active = nil
                lastVisit[cursor.disk.diskID + cursor.root.path] = now
                let incomplete = cursor.failed.withLock { $0 } || !cursor.sameRoot()
                let rows = cursor.rows.values.map { value in
                    var row = value
                    row.partial = incomplete
                    return row
                }
                return Update(rows: rows, pending: false, partial: partial || incomplete)
            }
        }
        return Update(rows: [], pending: true, partial: partial)
    }

    /// Actor-confined. Never follows links, crosses volumes or reads contents.
    private nonisolated final class Cursor {
        let root: URL
        let disk: DiskSpaceSample
        let started: Date
        let failed = OSAllocatedUnfairLock(initialState: false)
        var rows: [String: FolderMeasurement] = [:]
        private let entries: FileManager.DirectoryEnumerator?
        private let rootIsProject: Bool
        private let device: dev_t
        private let inode: ino_t
        private var owners: [Int: String] = [:]
        private static let keys: Set<URLResourceKey> = [
            .isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey, .totalFileAllocatedSizeKey,
            .fileAllocatedSizeKey, .creationDateKey
        ]

        init(root: URL, disk: DiskSpaceSample, started: Date) {
            self.root = root
            self.disk = disk
            self.started = started
            var info = stat()
            let readable = lstat(root.path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
            device = info.st_dev
            inode = info.st_ino
            rootIsProject = FileManager.default.fileExists(atPath: root.appending(path: ".git").path)
            let flag = failed
            entries = readable ? FileManager.default.enumerator(
                at: root, includingPropertiesForKeys: Array(Self.keys),
                errorHandler: { _, _ in flag.withLock { $0 = true }; return true }
            ) : nil
            if entries == nil { flag.withLock { $0 = true } }
            let name = relative(root)
            owners[0] = name
            rows[name] = FolderMeasurement(diskID: disk.diskID, relativePath: name, date: started)
        }

        func sameRoot() -> Bool {
            var info = stat()
            return lstat(root.path, &info) == 0 && info.st_dev == device && info.st_ino == inode
        }

        private func relative(_ url: URL) -> String {
            let path = url.standardizedFileURL.path
            let mount = disk.mountPath == "/" ? "" : disk.mountPath
            return String(path.dropFirst(mount.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        }

        func advance() -> Bool {
            guard let entries, let url = entries.nextObject() as? URL else { return false }
            guard let values = try? url.resourceValues(forKeys: Self.keys) else {
                failed.withLock { $0 = true }
                return true
            }
            if values.isSymbolicLink == true { return true }
            let depth = entries.level
            let owner = owners[depth - 1] ?? relative(root)
            if values.isDirectory == true {
                var info = stat()
                guard lstat(url.path, &info) == 0, info.st_dev == device, depth < 128 else {
                    failed.withLock { $0 = true }
                    entries.skipDescendants()
                    return true
                }
                let parent = url.deletingLastPathComponent().lastPathComponent
                let separate = (!rootIsProject && depth == 1) || parent == "projects" ||
                    (depth <= 5 && FileManager.default.fileExists(atPath: url.appending(path: ".git").path))
                if separate, rows.count < 512 {
                    let name = relative(url)
                    owners[depth] = name
                    rows[name] = FolderMeasurement(diskID: disk.diskID, relativePath: name, date: started)
                } else {
                    owners[depth] = owner
                    if separate { failed.withLock { $0 = true } }
                }
            } else if values.isRegularFile == true {
                guard let bytes = values.totalFileAllocatedSize ?? values.fileAllocatedSize else {
                    failed.withLock { $0 = true }
                    return true
                }
                rows[owner]?.bytes += Int64(bytes)
                if let date = values.creationDate {
                    if date > started.addingTimeInterval(-7 * 86400) { rows[owner]?.recentBytes? += Int64(bytes) }
                } else { rows[owner]?.recentBytes = nil }
            }
            return true
        }
    }
}
