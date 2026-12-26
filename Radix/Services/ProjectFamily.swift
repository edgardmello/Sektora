import Foundation

/// A family of working trees that share a normalized remote (or a single
/// remote-less tree). Copies may have different folder names and aliases.
nonisolated struct ProjectFamily: Identifiable, Equatable, Sendable {
    let remoteNormalized: String?
    let displayName: String
    let aliases: [String]
    let copies: [GitRepositoryFacts]
    /// User-marked primary, or the suggested candidate when none is marked.
    let primaryPath: URL?
    let primaryIsUserMarked: Bool

    nonisolated var id: String { remoteNormalized ?? copies.first.map(ProjectGrouping.localKey) ?? "local:" }
    nonisolated var primary: GitRepositoryFacts? {
        copies.first { $0.path == primaryPath }
    }
    nonisolated var independentCloneCount: Int { copies.filter { $0.isIndependentClone }.count }
    nonisolated var worktreeCount: Int { copies.filter { $0.kind == .worktree }.count }
    nonisolated var submoduleCount: Int { copies.filter { $0.kind == .submodule }.count }
    nonisolated var toolManagedCount: Int { copies.filter { $0.toolOwner != .none }.count }
    nonisolated var brokenWorktrees: [GitRepositoryFacts] { copies.filter { $0.isBrokenWorktree } }
    nonisolated var totalAllocated: Int64 { copies.reduce(0) { $0 + ($1.size?.totalAllocated ?? 0) } }
}

nonisolated enum ProjectGrouping {
    /// A verified common Git directory groups local worktrees even without a
    /// remote. Keep the legacy key for independent clones and user marks.
    static func localKey(_ fact: GitRepositoryFacts) -> String {
        if let common = fact.commonDir, fact.kind == .worktree, common.lastPathComponent == ".git" {
            let root = common.deletingLastPathComponent()
            return "local:" + (CleanupPreview.safePath(root) ?? root.path)
        }
        return "local:" + (CleanupPreview.safePath(fact.path) ?? fact.path.path)
    }
    nonisolated static func families(
        from facts: [GitRepositoryFacts],
        userPrimaryMarks: [String: URL] = [:]
    ) -> [ProjectFamily] {
        var byRemote: [String: [GitRepositoryFacts]] = [:]
        var remoteless: [String: [GitRepositoryFacts]] = [:]
        for fact in facts {
            if let remote = fact.remoteNormalized {
                byRemote[remote, default: []].append(fact)
            } else {
                remoteless[localKey(fact), default: []].append(fact)
            }
        }

        var families: [ProjectFamily] = []
        for (remote, copies) in byRemote {
            families.append(makeFamily(remote: remote, copies: copies, userPrimaryMarks: userPrimaryMarks))
        }
        for copies in remoteless.values {
            families.append(makeFamily(remote: nil, copies: copies, userPrimaryMarks: userPrimaryMarks))
        }
        // Larger families first, then by name for stability.
        return families.sorted { lhs, rhs in
            if lhs.copies.count != rhs.copies.count { return lhs.copies.count > rhs.copies.count }
            return lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
        }
    }

    private nonisolated static func makeFamily(
        remote: String?, copies: [GitRepositoryFacts], userPrimaryMarks: [String: URL]
    ) -> ProjectFamily {
        let key = remote ?? localKey(copies[0])
        let marked = userPrimaryMarks[key]
        let suggested = suggestPrimary(in: copies)
        let primaryPath = marked.flatMap { mark in copies.contains { $0.path == mark } ? mark : nil } ?? suggested
        let isMarked = marked != nil && primaryPath == marked

        let names = Array(Set(copies.map { $0.name })).sorted()
        let displayName: String
        if let common = copies.first?.commonDir, common.lastPathComponent == ".git",
           copies.allSatisfy({ $0.kind == .worktree }) {
            displayName = common.deletingLastPathComponent().lastPathComponent
        } else if let primary = copies.first(where: { $0.path == primaryPath }) {
            displayName = primary.name
        } else if let remote {
            displayName = remote.split(separator: "/").last.map(String.init) ?? remote
        } else {
            displayName = names.first ?? "Projeto"
        }
        let ordered = copies.sorted { lhs, rhs in
            lhs.path.path.localizedStandardCompare(rhs.path.path) == .orderedAscending
        }
        return ProjectFamily(
            remoteNormalized: remote, displayName: displayName, aliases: names,
            copies: ordered, primaryPath: primaryPath, primaryIsUserMarked: isMarked
        )
    }

    /// Suggests a natural primary: an independent, non-tool-managed clone,
    /// preferring a main/master branch, then larger size, then recent commit.
    nonisolated static func suggestPrimary(in copies: [GitRepositoryFacts]) -> URL? {
        let candidates = copies.filter { $0.isIndependentClone }
        let pool = candidates.isEmpty ? copies.filter { $0.kind == .clone } : candidates
        guard !pool.isEmpty else { return copies.first?.path }
        let ranked = pool.sorted { lhs, rhs in
            let lhsMain = isMainBranch(lhs.branch), rhsMain = isMainBranch(rhs.branch)
            if lhsMain != rhsMain { return lhsMain }
            let lhsSize = lhs.size?.totalAllocated ?? 0, rhsSize = rhs.size?.totalAllocated ?? 0
            if lhsSize != rhsSize { return lhsSize > rhsSize }
            let lhsDate = lhs.lastCommitDate ?? .distantPast, rhsDate = rhs.lastCommitDate ?? .distantPast
            if lhsDate != rhsDate { return lhsDate > rhsDate }
            return lhs.path.path.localizedStandardCompare(rhs.path.path) == .orderedAscending
        }
        return ranked.first?.path
    }

    private nonisolated static func isMainBranch(_ branch: String?) -> Bool {
        guard let branch else { return false }
        return branch == "main" || branch == "master"
    }
}
