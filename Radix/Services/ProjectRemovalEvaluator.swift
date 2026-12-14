import Foundation

/// Inspection-only verdict. There is deliberately NO "safe to remove" case in
/// this first version: same name, remote or commit never proves file equality,
/// and databases, documents, configuration, credentials and uncommitted work
/// must be preserved. The most permissive verdict is `reviewOnly`, which always
/// carries pending checks.
nonisolated enum RemovalVerdict: String, Sendable {
    case protected   // worktree / submodule / tool-managed: never disposable
    case keep        // exclusive commits, local work or preservable data
    case reviewOnly  // needs verification before any future removal flow
}

nonisolated struct RemovalCandidate: Identifiable, Equatable, Sendable {
    let copy: GitRepositoryFacts
    let verdict: RemovalVerdict
    let evidence: [String]
    let blockers: [String]
    let pendingChecks: [String]
    nonisolated var id: URL { copy.path }
}

nonisolated enum ProjectRemovalEvaluator {
    nonisolated static func candidates(for family: ProjectFamily) -> [RemovalCandidate] {
        guard let primary = family.primary else { return [] }
        return family.copies
            .filter { $0.path != primary.path }
            .map { evaluate(copy: $0, primary: primary) }
    }

    nonisolated static func evaluate(
        copy: GitRepositoryFacts, primary: GitRepositoryFacts
    ) -> RemovalCandidate {
        // Worktrees and submodules share storage with a parent: never disposable.
        if copy.kind == .worktree || copy.kind == .submodule {
            let kindLabel = copy.kind == .worktree ? String(localized: "worktree") : String(localized: "submodule")
            return RemovalCandidate(
                copy: copy, verdict: .protected,
                evidence: [String(localized: "\(kindLabel) shares Git storage with a parent repository.")],
                blockers: [String(localized: "Not an independent clone — preserve its differences and repository link before any cleanup.")],
                pendingChecks: [String(localized: "Review the task/branch this worktree serves; close it only after integration or conscious discard.")]
            )
        }
        // Tool-managed copies are not consolidated manually.
        if copy.toolOwner != .none {
            return RemovalCandidate(
                copy: copy, verdict: .protected,
                evidence: [String(localized: "Copy managed by \(copy.toolOwner.label).")],
                blockers: [String(localized: "Managed by a tool — do not consolidate manually just because the remote matches.")],
                pendingChecks: [String(localized: "Let the owning tool decide when this copy is no longer needed.")]
            )
        }

        var evidence: [String] = []
        var blockers: [String] = []
        var pending: [String] = []
        var verdict: RemovalVerdict = .reviewOnly

        if let unique = copy.uniqueCommitCount {
            if unique > 0 {
                evidence.append(String(localized: "\(unique) commit(s) outside the primary's branches and tags."))
                blockers.append(String(localized: "Exclusive history not present in the primary."))
                verdict = .keep
            }
        } else {
            pending.append(String(localized: "Verify commits exclusive to this copy (not reachable from the primary)."))
        }

        if let status = copy.status {
            if status.conflicts > 0 {
                evidence.append(String(localized: "\(status.conflicts) Git conflict(s)."))
                blockers.append(String(localized: "Resolve Git conflicts before any consolidation."))
                verdict = .keep
            }
            if status.hasLocalWork {
                evidence.append(String(localized: "\(status.trackedChanges + status.untracked) local/untracked change(s)."))
                blockers.append(String(localized: "Uncommitted work would be lost."))
                verdict = .keep
            }
            if status.hasRelevantIgnored {
                evidence.append(String(localized: "\(status.ignored) relevant ignored file(s)."))
                pending.append(String(localized: "Inspect ignored databases, documents and configuration."))
                verdict = .keep
            }
        } else {
            pending.append(String(localized: "Git status not obtained for this copy."))
        }

        if copy.size?.hasPreservableData == true {
            evidence.append(String(localized: "Contains preservable data (databases/documents/uploads/models)."))
            blockers.append(String(localized: "Exclusive data is not protected by a Git push."))
            verdict = .keep
        }

        if let head = copy.headCommit {
            if head == primary.headCommit {
                evidence.append(String(localized: "Same HEAD as the primary — this does not prove the files are equal."))
            } else {
                evidence.append(String(localized: "Different commit from the primary."))
            }
        }

        // Never assume redundancy: equality and ignored/data verification remain
        // pending. Full content hashes are applied only when actually needed.
        pending.append(String(localized: "Compare file equality with full hashes (only when needed)."))
        pending.append(String(localized: "Verify exclusive branches/tags and ignored data before considering removal."))

        return RemovalCandidate(
            copy: copy, verdict: verdict, evidence: evidence,
            blockers: blockers, pendingChecks: pending
        )
    }
}
