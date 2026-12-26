import Foundation

/// The confirmation carries the original, immutable scan evidence, never a
/// fresh lookup of whatever happens to occupy the selected URL now.
nonisolated enum ToolTrashRequest: Sendable {
    case clean(CleanItem)
    case ai(AIUsageLocation)
    case large(LargeFileEntry)

    var url: URL {
        switch self {
        case .clean(let item): item.url
        case .ai(let item): item.url
        case .large(let item): item.url
        }
    }

    var preview: CleanupPreview? {
        switch self {
        case .clean(let item): item.preview
        case .ai(let item): item.preview
        case .large(let item): item.preview
        }
    }

    func permitted(home: URL, policy: TrashSafetyPolicy, processes: [SystemProcessInfo]) -> Bool {
        guard !processes.isEmpty, !policy.blocksSystemRoot(at: url) else { return false }
        switch self {
        case .ai(let location):
            guard AIToolCatalog.tool(id: location.toolID)?.locations.contains(where: {
                $0.category == .caches && home.appendingPathComponent($0.path).path == url.path
            }) == true, !BuildArtifactScanner.hasRepositoryAncestor(url) else { return false }
            return AIUsageCleanup.canMoveNow(location) { processes }
        case .clean(let item):
            guard item.canTrash else { return false }
            if item.category.isBuildCategory {
                return BuildArtifactScanner.canMoveNow(item, processes: processes)
            }
            if item.category == .browserCaches {
                return BrowserCacheLocations.running(in: processes).isEmpty &&
                    BrowserCacheLocations.candidates(home: home).contains { $0.url.path == url.path } &&
                    !BuildArtifactScanner.hasRepositoryAncestor(url)
            }
        case .large: break
        }
        return policy.blockReason(for: url) == nil && !BuildArtifactScanner.hasRepositoryAncestor(url)
    }
}

nonisolated struct ToolTrashExecutor: Sendable {
    var home = FileManager.default.homeDirectoryForCurrentUser
    var processes: @Sendable () -> [SystemProcessInfo] = SystemProcessList.allProcesses
    var isIdle: @Sendable (URL) -> Bool = CleanupPreview.isIdle
    var move: @Sendable (URL) throws -> Void = { url in
        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
    }

    var roots: @Sendable () -> [URL] = { CleanDevRootsStore().load() }
    var volumeID: @Sendable (URL) -> String? = CleanupPreview.volumeID
    var freeBytes: @Sendable (URL) -> Int64? = CacheCleanupExecutor.volumeFreeBytes

    struct Observation: Sendable {
        let parent: URL
        let volume: String
        let change: Int64?
    }

    struct Report: Sendable {
        enum Block: String, Sendable {
            case individualReview, projectScope, missingOrDuplicate, previewOrActivity, policyOrProcess, entryOrVolume
        }
        var observations: [Observation] = []
        var moved: [URL] = []
        var blocked: [URL] = []
        var reasons: [Block: Int] = [:]
        var failed: [URL] = []
        var interrupted = 0

        mutating func block(_ url: URL, _ reason: Block) {
            // A failed probe caused by cancellation did not decide eligibility.
            guard !Task.isCancelled else { return }
            blocked.append(url)
            reasons[reason, default: 0] += 1
        }
    }

    @concurrent func execute(
        _ requests: [ToolTrashRequest], isReadOnly: @Sendable () async -> Bool
    ) async -> Report {
        let policy = TrashSafetyPolicy.liveForMutation(homeDirectory: home)
        var report = Report()
        if requests.count > 1, requests.contains(where: {
            if case .clean(let item) = $0 { return item.requiresSeparateReview }
            return false
        }) {
            report.blocked = requests.map(\.url)
            report.reasons[.individualReview] = requests.count
            return report
        }
        var seen = Set<String>()
        var before: [String: (URL, Int64?)] = [:]
        var completed = Set<String>()
        for request in requests {
            let url = request.url
            guard !Task.isCancelled, !(await isReadOnly()) else { break }
            if case .clean(let item) = request, item.category.isBuildCategory {
                guard let project = item.projectRoot, roots().contains(where: {
                    let root = CleanupSafety.canonical($0)
                    let path = CleanupSafety.canonical(project)
                    return (root == path || path.hasPrefix(root + "/")) && ArtifactGitProbe.verifiedPath($0) != nil
                }) else {
                    report.block(url, .projectScope)
                    continue
                }
            }
            let parent = url.deletingLastPathComponent()
            guard let preview = request.preview, seen.insert(CleanupSafety.canonical(url)).inserted else {
                report.block(url, .missingOrDuplicate)
                continue
            }
            guard let id = volumeID(parent), preview.validate(url, isIdle: isIdle, volumeID: volumeID) else {
                report.block(url, .previewOrActivity)
                continue
            }
            guard request.permitted(home: home, policy: policy, processes: processes()) else {
                report.block(url, .policyOrProcess)
                continue
            }
            guard !Task.isCancelled, !(await isReadOnly()) else { break }
            guard volumeID(parent) == id else {
                report.block(url, .entryOrVolume)
                continue
            }
            if before[id] == nil { before[id] = (parent, freeBytes(parent)) }
            guard preview.sameEntry(at: url, volumeID: volumeID) else {
                report.block(url, .entryOrVolume)
                continue
            }
            guard !Task.isCancelled else { break }
            do {
                try move(url)
                completed.insert(id)
                report.moved.append(url)
            } catch {
                report.failed.append(url)
            }
        }
        report.interrupted = requests.count - report.moved.count - report.blocked.count - report.failed.count
        for id in completed.sorted() {
            guard let (parent, start) = before[id] else { continue }
            let end = volumeID(parent) == id ? freeBytes(parent) : nil
            let delta = start.flatMap { value in end.map { $0 - value } }
            let name = (try? parent.resourceValues(forKeys: [.volumeNameKey]))?.volumeName ?? id
            report.observations.append(Observation(parent: parent, volume: name, change: delta))
        }
        return report
    }
}
