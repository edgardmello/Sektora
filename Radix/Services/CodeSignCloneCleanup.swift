import Darwin
import Foundation

/// Chromium browsers (Chrome, Chrome Beta/Canary, Brave, Edge…) copy their own
/// app bundle into the per-user temporary area on every launch or update, so
/// the running process keeps a valid code signature while the app on disk is
/// replaced. The copies live in `<DARWIN_USER_DIR>/X/<bundle id>.code_sign_clone/
/// code_sign_clone.XXXXXX` and are often never removed, each one costing a full
/// browser bundle.
nonisolated struct CodeSignClone: Equatable, Sendable {
    let url: URL
    /// The `<bundle id>.code_sign_clone` folder that owns this clone.
    let ownerFolder: URL
    let createdAt: Date?
    let allocatedSize: Int64
    /// Space removing the clone frees; nil unless requested when scanning.
    let reclaim: ItemReclaim?

    /// Bundle identifier of the browser that created the clone.
    var browserBundleID: String {
        String(ownerFolder.lastPathComponent.dropLast(CodeSignCloneScanner.ownerSuffix.count))
    }
}

/// Why a clone must not be removed right now.
nonisolated enum CodeSignCloneBlock: Equatable, Sendable {
    /// A running process executes from inside the clone.
    case inUse
    /// The process list could not be read, so use cannot be ruled out.
    case processListUnavailable
    /// Younger than the minimum age while its browser runs (or during an
    /// unattended run, which always requires the minimum age).
    case tooRecent
}

nonisolated enum CodeSignCloneScanner {
    nonisolated static let ownerSuffix = ".code_sign_clone"
    nonisolated static let minimumAge: TimeInterval = 24 * 60 * 60

    private nonisolated static let clonePrefix = "code_sign_clone."

    /// `<bundle id>.code_sign_clone`, bundle id made of ASCII letters, digits, `.` and `-`.
    nonisolated static func isOwnerName(_ name: String) -> Bool {
        guard name.hasSuffix(ownerSuffix) else { return false }
        let id = name.dropLast(ownerSuffix.count)
        guard let first = id.first, first.isASCII, first.isLetter || first.isNumber else { return false }
        return id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") }
    }

    /// `code_sign_clone.XXXXXX`, the `mkdtemp` shape Chromium uses.
    nonisolated static func isCloneName(_ name: String) -> Bool {
        guard name.hasPrefix(clonePrefix) else { return false }
        let suffix = name.dropFirst(clonePrefix.count)
        return suffix.count == 6 && suffix.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
    }

    /// `/private/var/folders/<a>/<b>/X`.
    private nonisolated static func isUserRootPath(_ path: String) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        return parts.count == 7 && parts[0].isEmpty && parts[1] == "private" && parts[2] == "var"
            && parts[3] == "folders" && !parts[4].isEmpty && !parts[5].isEmpty && parts[6] == "X"
            && !parts[4].hasPrefix(".") && !parts[5].hasPrefix(".")
    }

    /// The resolved `…/X` folder next to this user's `DARWIN_USER_TEMP_DIR`,
    /// or nil when it does not have the expected shape.
    nonisolated static func userRoot() -> URL? {
        let length = confstr(_CS_DARWIN_USER_TEMP_DIR, nil, 0)
        guard length > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: length)
        guard confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, length) > 0 else { return nil }
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        let temp = URL(fileURLWithPath: String(decoding: bytes, as: UTF8.self), isDirectory: true)
        let root = temp.deletingLastPathComponent().appendingPathComponent("X", isDirectory: true)
        guard let resolved = canonicalPath(root), isUserRootPath(resolved) else { return nil }
        return URL(fileURLWithPath: resolved, isDirectory: true)
    }

    /// Every clone under `root`, newest first. Never follows symlinks.
    /// Without `measuringSize`, `allocatedSize` is 0; `estimatingReclaim` also
    /// probes each file's shared storage.
    nonisolated static func clones(
        in root: URL, measuringSize: Bool = true, estimatingReclaim: Bool = false
    ) -> [CodeSignClone] {
        directories(in: root, matching: isOwnerName)
            .flatMap { owner in directories(in: owner, matching: isCloneName) }
            .compactMap {
                validatedClone(at: $0, root: root, measuringSize: measuringSize, estimatingReclaim: estimatingReclaim)
            }
            .sorted { ($0.createdAt ?? .distantPast) > ($1.createdAt ?? .distantPast) }
    }

    static func verifiedCopy(_ clone: CodeSignClone, root: URL) -> Bool {
        guard root.path == userRoot()?.path, !BuildArtifactScanner.hasRepositoryAncestor(clone.url),
              let entries = try? FileManager.default.contentsOfDirectory(at: clone.url, includingPropertiesForKeys: nil),
              entries.count == 1, let app = entries.first,
              app.lastPathComponent.hasSuffix(".app.bundle") || app.lastPathComponent.hasSuffix(".app"),
              isRealDirectory(app) else { return false }
        let info = app.appendingPathComponent("Contents/Info.plist")
        guard ArtifactGitProbe.verifiedPath(info) != nil, let data = try? Data(contentsOf: info),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              plist["CFBundleIdentifier"] as? String == clone.browserBundleID,
              let binary = plist["CFBundleExecutable"] as? String, !binary.contains("/") else { return false }
        let executable = app.appendingPathComponent("Contents/MacOS/").appendingPathComponent(binary)
        return ArtifactGitProbe.verifiedPath(executable) != nil && FileManager.default.isExecutableFile(atPath: executable.path)
    }

    /// Re-reads a clone from disk, or nil unless `url` is exactly
    /// `<root>/<owner>.code_sign_clone/code_sign_clone.XXXXXX`, is a real
    /// directory (not a symlink) and its parent resolves inside `root`.
    /// Without `measuringSize`, `allocatedSize` is 0. `reclaim` is set only when
    /// both `measuringSize` and `estimatingReclaim` are true.
    nonisolated static func validatedClone(
        at candidate: URL, root: URL, measuringSize: Bool = true, estimatingReclaim: Bool = false
    ) -> CodeSignClone? {
        // One spelling per clone: no trailing slash from directory enumeration.
        let path = candidate.path
        let url = URL(fileURLWithPath: path, isDirectory: false)
        guard !path.isEmpty, path.hasPrefix("/"), !url.pathComponents.contains(".."),
              isCloneName(url.lastPathComponent)
        else { return nil }
        let owner = url.deletingLastPathComponent()
        guard isOwnerName(owner.lastPathComponent),
              let ownerParent = canonicalPath(owner.deletingLastPathComponent()),
              ownerParent == canonicalPath(root),
              isRealDirectory(owner), isRealDirectory(url)
        else { return nil }
        let created = (try? url.resourceValues(forKeys: [.creationDateKey]))?.creationDate
        var tally: ReclaimTally? = measuringSize && estimatingReclaim ? ReclaimTally() : nil
        let size = measuringSize ? allocatedSize(of: url, tally: &tally) : 0
        return CodeSignClone(
            url: url, ownerFolder: owner, createdAt: created, allocatedSize: size, reclaim: tally?.finish()
        )
    }

    /// Whether the clone may be removed. `processes` must be a fresh list.
    nonisolated static func blockReason(
        for clone: CodeSignClone,
        processes: [SystemProcessInfo],
        now: Date = Date(),
        requireMinimumAge: Bool = false
    ) -> CodeSignCloneBlock? {
        guard !processes.isEmpty else { return .processListUnavailable }
        let executables = processes.map { normalized($0.executablePath) }
        if executables.contains(where: { isInside($0, clone.url) }) { return .inUse }
        let browserRunning = executables.contains { isInside($0, clone.ownerFolder) }
        let age = clone.createdAt.map { now.timeIntervalSince($0) } ?? 0
        if (browserRunning || requireMinimumAge) && age < minimumAge { return .tooRecent }
        return nil
    }

    // MARK: Helpers

    private nonisolated static func directories(in parent: URL, matching accepts: (String) -> Bool) -> [URL] {
        let children = (try? FileManager.default.contentsOfDirectory(
            at: parent, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]
        )) ?? []
        return children.filter { accepts($0.lastPathComponent) && isRealDirectory($0) }
    }

    private nonisolated static func isRealDirectory(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
    }

    private nonisolated static func allocatedSize(of url: URL, tally: inout ReclaimTally?) -> Int64 {
        var total: Int64 = 0
        CleanTreeWalker.walk(url, tick: {}) { file in
            total += file.allocatedSize
            tally?.addFile(file)
        }
        return total
    }

    /// `realpath(3)`: unlike `resolvingSymlinksInPath()`, keeps `/private`.
    private nonisolated static func canonicalPath(_ url: URL) -> String? {
        guard let resolved = realpath(url.path, nil) else { return nil }
        defer { free(resolved) }
        return String(decoding: UnsafeRawBufferPointer(start: resolved, count: strlen(resolved)), as: UTF8.self)
    }

    /// `/var` is a symlink to `/private/var`; compare in the resolved form.
    private nonisolated static func normalized(_ path: String) -> String {
        path.hasPrefix("/var/") ? "/private" + path : path
    }

    private nonisolated static func isInside(_ path: String, _ directory: URL) -> Bool {
        path.hasPrefix(normalized(directory.path) + "/")
    }
}

/// Outcome of one removal run.
nonisolated struct CodeSignClonePruneReport: Equatable, Sendable {
    nonisolated struct Skipped: Equatable, Sendable {
        let url: URL
        let reason: CodeSignCloneBlock
    }

    var removed: [URL] = []
    /// Estimated space the removed clones freed, not counting blocks they shared.
    var removedBytes: Int64 = 0
    var skipped: [Skipped] = []
    var failed: [URL] = []
    var freeBefore: Int64?
    var freeAfter: Int64?

    var freedBytes: Int64? {
        guard let freeBefore, let freeAfter else { return nil }
        return freeAfter - freeBefore
    }
}

/// Permanently removes clones. Removal is permanent on purpose: moving a
/// regenerable browser copy to the Trash would free nothing.
nonisolated struct CodeSignCloneRemover: Sendable {
    var processes: @Sendable () -> [SystemProcessInfo] = { SystemProcessList.allProcesses() }
    // Not `URLResourceValues`: a URL caches them, so "after" would repeat "before".
    var freeBytes: @Sendable (URL) -> Int64? = { CacheCleanupExecutor.volumeFreeBytes(at: $0) }
    var remove: @Sendable (URL) throws -> Void = { try FileManager.default.removeItem(at: $0) }
    var now: @Sendable () -> Date = { Date() }

    var verifiedCopy: @Sendable (CodeSignClone, URL) -> Bool = CodeSignCloneScanner.verifiedCopy

    /// Revalidates every clone from disk and rechecks running processes
    /// immediately before removing it.
    func prune(_ urls: [URL], root: URL, requireMinimumAge: Bool, previews: [URL: CleanupPreview] = [:],
               isReadOnly: @Sendable () async -> Bool = { false }) async -> CodeSignClonePruneReport {
        var report = CodeSignClonePruneReport()
        let volume = CleanupPreview.volumeID(root)
        report.freeBefore = freeBytes(root)
        let policy = TrashSafetyPolicy.liveForMutation()
        for url in urls {
            guard !Task.isCancelled, let clone = CodeSignCloneScanner.validatedClone(at: url, root: root, estimatingReclaim: true),
                  verifiedCopy(clone, root), !policy.blocksPermanentDeletion(at: clone.url, isDirectory: true)
            else {
                report.failed.append(url)
                continue
            }
            guard let preview = previews[url], preview.validate(url), !Task.isCancelled else {
                report.failed.append(url)
                continue
            }
            if let reason = CodeSignCloneScanner.blockReason(
                for: clone, processes: processes(), now: now(), requireMinimumAge: requireMinimumAge
            ) {
                report.skipped.append(.init(url: clone.url, reason: reason))
                continue
            }
            guard !Task.isCancelled, !(await isReadOnly()), preview.sameEntry(at: url) else {
                report.failed.append(url)
                continue
            }
            do {
                try remove(clone.url)
                report.removed.append(clone.url)
                // Read after earlier removals, so blocks shared only with them count here.
                report.removedBytes += clone.reclaim?.exclusiveBytes ?? 0
            } catch {
                report.failed.append(clone.url)
            }
        }
        if let volume, CleanupPreview.volumeID(root) == volume { report.freeAfter = freeBytes(root) }
        return report
    }

    /// Every clone under `root` that is currently removable. Sizes are
    /// measured once, by `prune`.
    func pruneEligible(root: URL, requireMinimumAge: Bool, isReadOnly: @Sendable () async -> Bool = { false }) async -> CodeSignClonePruneReport {
        let live = processes()
        let eligible = CodeSignCloneScanner.clones(in: root, measuringSize: false).filter {
            CodeSignCloneScanner.blockReason(for: $0, processes: live, now: now(), requireMinimumAge: requireMinimumAge) == nil
        }
        let previews = Dictionary(uniqueKeysWithValues: eligible.compactMap { clone in
            CleanupPreview.browserClone(clone.url).map { (clone.url, $0) }
        })
        return await prune(eligible.map(\.url), root: root, requireMinimumAge: requireMinimumAge, previews: previews, isReadOnly: isReadOnly)
    }
}

/// Weekly cadence for the opt-in unattended clone cleanup.
nonisolated enum CodeSignCloneSchedule {
    nonisolated static let interval: TimeInterval = 7 * 24 * 60 * 60

    nonisolated static func isDue(lastRun: Date?, now: Date) -> Bool {
        guard let lastRun else { return true }
        return now.timeIntervalSince(lastRun) >= interval || lastRun > now
    }
}
