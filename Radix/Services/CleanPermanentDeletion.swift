import Darwin
import Foundation

/// The user's Trash folders: one in the home folder and one per other local disk.
nonisolated enum TrashFolders {
    static func live(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [URL] {
        let volumes = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: [.volumeIsLocalKey, .volumeIsReadOnlyKey], options: .skipHiddenVolumes
        ) ?? []
        let others = volumes.filter { volume in
            let values = try? volume.resourceValues(forKeys: [.volumeIsLocalKey, .volumeIsReadOnlyKey])
            return volume.path != "/" && values?.volumeIsLocal == true && values?.volumeIsReadOnly == false
        }
        return [home.appendingPathComponent(".Trash")]
            + others.map { $0.appendingPathComponent(".Trashes/\(getuid())") }
    }
}

/// Local Time Machine snapshots, identified by their creation date.
nonisolated enum LocalSnapshots {
    private static let tmutil = URL(fileURLWithPath: "/usr/bin/tmutil")

    /// `YYYY-MM-DD-HHMMSS`, the only argument ever passed to `deletelocalsnapshots`.
    static func isDate(_ text: String) -> Bool {
        text.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}-[0-9]{6}/) != nil
    }

    static func date(from text: String) -> Date? {
        guard isDate(text) else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        return formatter.date(from: text)
    }

    static func parse(_ output: String) -> [String] {
        output.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter(isDate)
    }

    static func liveDates() -> [String] {
        let process = Process()
        process.executableURL = tmutil
        process.arguments = ["listlocalsnapshotdates"]
        let pipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return [] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return process.terminationStatus == 0 ? parse(String(decoding: data, as: UTF8.self)) : []
    }

    // A date is not a volume-scoped identity. Never pass it to a deletion command.
}

/// Outcome of one confirmed permanent deletion.
nonisolated struct PermanentDeletionReport: Equatable, Sendable {
    var removed: [URL] = []
    var failed: [URL] = []
    var estimatedBytes: Int64 = 0
    var freeBefore: Int64?
    var freeAfter: Int64?

    var freedBytes: Int64? {
        guard let freeBefore, let freeAfter else { return nil }
        return freeAfter - freeBefore
    }
}

/// Permanently removes one individually reviewed Trash entry.
nonisolated struct PermanentDeleter: Sendable {
    var trashFolders: @Sendable () -> [URL] = { TrashFolders.live() }
    var freeBytes: @Sendable (URL) -> Int64? = { CacheCleanupExecutor.volumeFreeBytes(at: $0) }
    var remove: @Sendable (URL) throws -> Void = { try FileManager.default.removeItem(at: $0) }

    /// Space is measured on the first item's disk when every item is on it.
    @concurrent func delete(_ items: [CleanItem], isReadOnly: @Sendable () async -> Bool = { false }) async -> PermanentDeletionReport {
        var report = PermanentDeletionReport()
        let folders = trashFolders()
        let parents = Set(items.map { $0.url.deletingLastPathComponent() })
        let measured = parents.count == 1 ? parents.first : nil
        let volume = measured.flatMap(CleanupPreview.volumeID)
        report.freeBefore = measured.flatMap(freeBytes)
        let policy = TrashSafetyPolicy.liveForMutation()
        guard items.filter({ $0.category == .trash }).count <= 1 else {
            report.failed = items.map(\.url)
            return report
        }
        for item in items {
            guard !Task.isCancelled, !(await isReadOnly()), item.decision == .permanent else {
                report.failed.append(item.url)
                continue
            }
            let deleted: Bool
            switch item.category {
            case .trash:
                guard Self.isTrashItem(item.url, folders: folders)
                    && !policy.blocksSystemRoot(at: item.url)
                    && !CleanupSafety.protectedContent(item.url)
                    && !BuildArtifactScanner.hasRepositoryAncestor(item.url)
                    && item.preview?.validate(item.url) == true,
                      !Task.isCancelled, !(await isReadOnly()), item.preview?.sameEntry(at: item.url) == true else {
                    report.failed.append(item.url)
                    continue
                }
                deleted = (try? remove(item.url)) != nil
            default:
                deleted = false
            }
            if deleted { report.removed.append(item.url) } else { report.failed.append(item.url) }
        }
        if let volume, measured.flatMap(CleanupPreview.volumeID) == volume { report.freeAfter = measured.flatMap(freeBytes) }
        return report
    }

    /// Whether `url` is exactly `<Trash folder>/<name>` and that folder is a real directory.
    static func isTrashItem(_ url: URL, folders: [URL]) -> Bool {
        let path = url.path
        let name = url.lastPathComponent
        guard path.hasPrefix("/"), !url.pathComponents.contains(".."), !name.isEmpty, name != "/", name != "." else { return false }
        return folders.contains { folder in
            var info = stat()
            return path == folder.path + "/" + name
                && lstat(folder.path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
        }
    }
}
