import Foundation
import Testing

@testable import RadixCore

struct ProjectsTests {
    private let fm = FileManager.default

    private func tempDir() throws -> URL {
        let url = fm.temporaryDirectory.appendingPathComponent("projects-tests-\(UUID().uuidString)")
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Discovery canonicalizes paths (e.g. /var → /private/var); compare canonically.
    private func canon(_ url: URL) -> String { url.resolvingSymlinksInPath().path }

    private func facts(
        _ path: String,
        kind: GitCopyKind = .clone,
        toolOwner: GitToolOwner = .none,
        remote: String? = "github.com/user/repo",
        head: String? = "abc123",
        branch: String? = "main",
        status: GitStatusCounts? = GitStatusCounts(),
        unique: Int? = 0,
        size: ProjectSizeBreakdown? = ProjectSizeBreakdown(
            totalAllocated: 100, sources: 100, builds: 0, dependencies: 0, data: 0, isComplete: true
        ),
        linkExists: Bool = true,
        accessError: String? = nil
    ) -> GitRepositoryFacts {
        GitRepositoryFacts(
            path: URL(fileURLWithPath: path), kind: kind, toolOwner: toolOwner,
            headCommit: head, branch: branch, isDetached: false,
            remoteRaw: remote, remoteNormalized: GitRemoteNormalizer.normalize(remote),
            gitDir: nil, commonDir: nil,
            worktreeLinkTarget: kind == .worktree ? URL(fileURLWithPath: "/missing/\(path)") : nil,
            worktreeLinkExists: linkExists,
            status: status, uniqueCommitCount: unique, lastCommitDate: nil,
            size: size, accessError: accessError
        )
    }

    // MARK: - Remote normalization (aliases / protocols / credentials)

    @Test
    func remoteNormalizationCollapsesAliasesAndProtocols() {
        let expected = "github.com/user/repo"
        #expect(GitRemoteNormalizer.normalize("git@github.com:User/Repo.git") == expected)
        #expect(GitRemoteNormalizer.normalize("https://github.com/User/Repo") == expected)
        #expect(GitRemoteNormalizer.normalize("ssh://git@github.com/User/Repo.git") == expected)
        #expect(GitRemoteNormalizer.normalize("https://www.github.com/User/Repo/") == expected)
        #expect(GitRemoteNormalizer.normalize("https://user:secret-token@github.com/User/Repo.git") == expected)
        #expect(GitRemoteNormalizer.normalize("git@ssh.github.com:User/Repo.git") == expected)
    }

    @Test
    func localOnlyRemoteIsNotGrouped() {
        #expect(GitRemoteNormalizer.normalize("/Volumes/edgard/some/local/path") == nil)
        #expect(GitRemoteNormalizer.normalize(nil) == nil)
        #expect(GitRemoteNormalizer.normalize("   ") == nil)
    }

    // MARK: - Grouping

    @Test
    func copiesWithDifferentNamesAndAliasesGroupByRemote() {
        let a = facts("/dev/MAAT", remote: "git@github.com:User/MAAT.git")
        let b = facts("/backups/maat-old", remote: "https://www.github.com/User/MAAT")
        let families = ProjectGrouping.families(from: [a, b])
        #expect(families.count == 1)
        #expect(families[0].copies.count == 2)
        #expect(families[0].aliases == ["MAAT", "maat-old"])
        #expect(families[0].remoteNormalized == "github.com/user/maat")
    }

    @Test
    func remotelessRepositoriesAreNotMergedByName() {
        let a = facts("/dev/notes", remote: nil)
        let b = facts("/backups/notes", remote: nil)
        let families = ProjectGrouping.families(from: [a, b])
        #expect(families.count == 2)
    }

    @Test
    func primarySuggestionPrefersLargerIndependentCloneAndUserMarkWins() {
        let clean = facts("/dev/repo", size: ProjectSizeBreakdown(totalAllocated: 900, sources: 900, builds: 0, dependencies: 0, data: 0, isComplete: true))
        let dirty = facts("/backups/repo", status: GitStatusCounts(modified: 3), size: ProjectSizeBreakdown(totalAllocated: 500, sources: 500, builds: 0, dependencies: 0, data: 0, isComplete: true))
        var family = ProjectGrouping.families(from: [dirty, clean])[0]
        #expect(family.primaryPath == clean.path)
        #expect(family.primaryIsUserMarked == false)

        let marked = ProjectGrouping.families(from: [dirty, clean], userPrimaryMarks: [family.id: dirty.path])[0]
        #expect(marked.primaryPath == dirty.path)
        #expect(marked.primaryIsUserMarked == true)
        family = marked
        #expect(family.primary?.path == dirty.path)
    }

    // MARK: - Removal evaluator (inspection-only, never "redundant")

    @Test
    func maatBackupsAreNeverFullyRedundant() {
        let primary = facts("/dev/MAAT", head: "main1", size: ProjectSizeBreakdown(totalAllocated: 3580, sources: 3580, builds: 0, dependencies: 0, data: 0, isComplete: true))
        // Internal backup: four commits outside the primary's branches/tags.
        let internalBackup = facts("/backups/MAAT-internal", head: "main1", unique: 4)
        // External backup: local code changes + exclusive SQLite/documents.
        let externalBackup = facts(
            "/Volumes/edgard/MAAT-external", head: "main1",
            status: GitStatusCounts(modified: 2, untracked: 1), unique: 0,
            size: ProjectSizeBreakdown(totalAllocated: 33, sources: 20, builds: 0, dependencies: 0, data: 13, isComplete: true)
        )
        let family = ProjectGrouping.families(from: [primary, internalBackup, externalBackup])[0]
        let candidates = ProjectRemovalEvaluator.candidates(for: family)
        #expect(candidates.count == 2)
        for candidate in candidates {
            #expect(candidate.verdict == .keep)
            #expect(!candidate.blockers.isEmpty)
        }
        // Neither is presented as completely redundant / safe to remove.
        #expect(!candidates.contains { $0.verdict == .reviewOnly })
    }

    @Test
    func worktreesAndSubmodulesAreProtected() {
        let primary = facts("/dev/repo")
        let worktree = facts("/dev/repo/.claude/worktrees/x", kind: .worktree)
        let submodule = facts("/dev/repo/vendor/lib", kind: .submodule)
        for copy in [worktree, submodule] {
            let candidate = ProjectRemovalEvaluator.evaluate(copy: copy, primary: primary)
            #expect(candidate.verdict == .protected)
            #expect(!candidate.blockers.isEmpty)
        }
    }

    @Test
    func toolManagedCopiesAreProtected() {
        let primary = facts("/dev/repo")
        let managed = facts("/Users/x/.claude/plugins/marketplaces/repo", toolOwner: .claude)
        let candidate = ProjectRemovalEvaluator.evaluate(copy: managed, primary: primary)
        #expect(candidate.verdict == .protected)
    }

    @Test
    func sameHeadCleanCloneStillRequiresVerification() {
        let primary = facts("/dev/repo", head: "same")
        let clone = facts("/backups/repo", head: "same", unique: 0)
        let candidate = ProjectRemovalEvaluator.evaluate(copy: clone, primary: primary)
        // Same commit does not prove equality: never a clean "safe" verdict.
        #expect(candidate.verdict == .reviewOnly)
        #expect(candidate.pendingChecks.contains { $0.localizedCaseInsensitiveContains("hash") })
        #expect(candidate.evidence.contains { $0.localizedCaseInsensitiveContains("does not prove") })
    }

    @Test
    func brokenWorktreeExplainsMissingPath() {
        let primary = facts("/dev/repo")
        let broken = facts("/dev/repo-wt", kind: .worktree, linkExists: false, accessError: "Broken Git reference: the path /missing/repo-wt does not exist.")
        #expect(broken.isBrokenWorktree)
        let candidate = ProjectRemovalEvaluator.evaluate(copy: broken, primary: primary)
        #expect(candidate.verdict == .protected)
    }

    // MARK: - Filesystem classification & broken references

    @Test
    func gitEntryClassificationFromDisk() throws {
        let root = try tempDir()
        defer { try? fm.removeItem(at: root) }

        // Independent clone: .git directory.
        let clone = root.appendingPathComponent("clone")
        try fm.createDirectory(at: clone.appendingPathComponent(".git"), withIntermediateDirectories: true)
        #expect(GitRepositoryReader.classify(.directory(clone.appendingPathComponent(".git")), resolvedGitDir: nil) == .clone)

        // Worktree: .git file -> <common>/worktrees/<name>.
        let wtTarget = root.appendingPathComponent("main/.git/worktrees/feature")
        let wtKind = GitRepositoryReader.classify(.file(target: wtTarget.path), resolvedGitDir: wtTarget)
        #expect(wtKind == .worktree)

        // Submodule: .git file -> <super>/.git/modules/<name>.
        let subTarget = root.appendingPathComponent("super/.git/modules/lib")
        let subKind = GitRepositoryReader.classify(.file(target: subTarget.path), resolvedGitDir: subTarget)
        #expect(subKind == .submodule)
    }

    @Test
    func scannerDetectsBrokenWorktreeReference() async throws {
        let root = try tempDir()
        defer { try? fm.removeItem(at: root) }
        let wt = root.appendingPathComponent("dangling-worktree")
        try fm.createDirectory(at: wt, withIntermediateDirectories: true)
        let missing = root.appendingPathComponent("gone/.git/worktrees/dangling")
        try "gitdir: \(missing.path)\n".write(to: wt.appendingPathComponent(".git"), atomically: true, encoding: .utf8)

        let result = try await GitRepositoryScanner.discover(roots: [root], measureSizes: false)
        let fact = try #require(result.facts.first { canon($0.path) == canon(wt) })
        #expect(fact.kind == .worktree)
        #expect(fact.worktreeLinkExists == false)
        #expect(fact.isBrokenWorktree)
        #expect(fact.accessError?.contains(missing.path) == true)
    }

    // MARK: - Discovery (pruning, coverage, cancellation)

    @Test
    func discoveryFindsReposAndPrunesDependencies() async throws {
        let root = try tempDir()
        defer { try? fm.removeItem(at: root) }
        let repo = root.appendingPathComponent("myrepo")
        try fm.createDirectory(at: repo.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try "[remote \"origin\"]\n\turl = git@github.com:User/MyRepo.git\n".write(to: repo.appendingPathComponent(".git/config"), atomically: true, encoding: .utf8)
        // A fake repo inside node_modules must be pruned.
        let dep = repo.appendingPathComponent("node_modules/dep")
        try fm.createDirectory(at: dep.appendingPathComponent(".git"), withIntermediateDirectories: true)

        let result = try await GitRepositoryScanner.discover(roots: [root], measureSizes: false)
        #expect(result.facts.contains { canon($0.path) == canon(repo) })
        #expect(!result.facts.contains { canon($0.path) == canon(dep) })
        #expect(result.facts.first { canon($0.path) == canon(repo) }?.remoteNormalized == "github.com/user/myrepo")
    }

    @Test
    func disconnectedRootIsReportedAsCoverage() async throws {
        let missing = fm.temporaryDirectory.appendingPathComponent("does-not-exist-\(UUID().uuidString)")
        let result = try await GitRepositoryScanner.discover(roots: [missing], measureSizes: false)
        #expect(result.facts.isEmpty)
        #expect(result.coverageIssues.contains { $0.contains(missing.path) })
    }

    @Test
    func discoveryIsCancellable() async throws {
        let root = try tempDir()
        defer { try? fm.removeItem(at: root) }
        let task = Task { try await GitRepositoryScanner.discover(roots: [root], measureSizes: false) }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    // MARK: - Size breakdown & build-backup detection

    @Test
    func sizeBreakdownSeparatesSourcesBuildsDepsData() throws {
        let root = try tempDir()
        defer { try? fm.removeItem(at: root) }
        // Manifests validate the regenerable directories (marker-gated, like Clean).
        try writeFile(root.appendingPathComponent("package.json"), bytes: 50)
        try writeFile(root.appendingPathComponent("Cargo.toml"), bytes: 50)
        try writeFile(root.appendingPathComponent("src/main.swift"), bytes: 1000)
        try writeFile(root.appendingPathComponent("README.md"), bytes: 500)
        try writeFile(root.appendingPathComponent("node_modules/pkg/index.js"), bytes: 2000)
        try writeFile(root.appendingPathComponent("target/debug/bin"), bytes: 4000)
        try writeFile(root.appendingPathComponent("data/db.sqlite"), bytes: 800)

        let breakdown = ProjectSizeBreakdownMeasurer.measure(root)
        #expect(breakdown.dependencies > 0)
        #expect(breakdown.builds > 0)
        #expect(breakdown.data > 0)
        #expect(breakdown.sources > 0)
        #expect(breakdown.hasPreservableData)
        #expect(breakdown.totalAllocated == breakdown.sources + breakdown.builds + breakdown.dependencies + breakdown.data)
    }

    @Test
    func pureBuildDirectoryIsBackupCandidateButLiveProjectIsNot() throws {
        let root = try tempDir()
        defer { try? fm.removeItem(at: root) }
        // Pure build backup: only a `target` directory.
        let backup = root.appendingPathComponent("lap-target-backup")
        try writeFile(backup.appendingPathComponent("target/debug/bin"), bytes: 4000)
        #expect(BuildBackupDetector.detect(in: backup) != nil)

        // Live project with sources: not a backup.
        let live = root.appendingPathComponent("lap")
        try writeFile(live.appendingPathComponent("src/main.rs"), bytes: 100)
        try writeFile(live.appendingPathComponent("target/debug/bin"), bytes: 4000)
        #expect(BuildBackupDetector.detect(in: live) == nil)

        // Project with a manifest: not a backup.
        let manifest = root.appendingPathComponent("withmanifest")
        try writeFile(manifest.appendingPathComponent("Cargo.toml"), bytes: 50)
        try writeFile(manifest.appendingPathComponent("target/debug/bin"), bytes: 4000)
        #expect(BuildBackupDetector.detect(in: manifest) == nil)
    }

    private func writeFile(_ url: URL, bytes: Int) throws {
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x41, count: bytes).write(to: url)
    }
}

extension ProjectsTests {
    @Test func orcaSuggestionsAndInspectionPreserveExistingRoots() async throws {
        let home = try tempDir()
        defer { try? fm.removeItem(at: home) }
        let orca = home.appendingPathComponent("orca")
        #expect(!CleanDevRoots.suggestedRoots(home: home).contains { $0.path == orca.path })
        let direct = orca.appendingPathComponent("video-review")
        try writeFile(direct.appendingPathComponent("media/reference.mov"), bytes: 4096)
        let repo = orca.appendingPathComponent("projects/example")
        try writeFile(repo.appendingPathComponent(".git/HEAD"), bytes: 40)
        let workspace = orca.appendingPathComponent("workspaces/example/branch-a")
        try writeFile(workspace.appendingPathComponent("original.txt"), bytes: 4000)
        try writeFile(orca.appendingPathComponent("App.app/Contents/Fake/.git/HEAD"), bytes: 40)
        #expect(CleanDevRoots.suggestedRoots(home: home).contains { $0.path == orca.path })
        let result = try await GitRepositoryScanner.discover(roots: [orca, direct, repo])
        #expect(result.facts.count == 3)
        #expect(result.facts.allSatisfy { $0.toolOwner == .orca })
        #expect(result.facts.first { canon($0.path) == canon(direct) }?.size?.data ?? 0 > 0)
        #expect(result.facts.first { canon($0.path) == canon(workspace) }?.status == nil)
    }
}

extension ProjectsTests {
    @Test @MainActor func explicitOrcaOptInPreservesSettingsWrittenAfterModelCreation() async throws {
        let home = try tempDir()
        defer { try? fm.removeItem(at: home) }
        let suite = "projects-test-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = CleanDevRootsStore(defaults: defaults)
        let model = ProjectsModel(devRootsStore: store, primaryStore: ProjectsPrimaryStore(defaults: defaults))
        let orca = home.appendingPathComponent("orca")
        try fm.createDirectory(at: orca, withIntermediateDirectories: true)
        await model.syncRoots(home: home)
        #expect(store.load().isEmpty)
        let other = home.appendingPathComponent("Developer")
        store.save([other])
        model.addRoot(try #require(model.suggestedOrca))
        model.addRoot(orca)
        #expect(store.load().map(\.path) == [other.standardizedFileURL.path, orca.standardizedFileURL.path])
    }

    @Test func sharedGitDirectoryGroupsLocalWorktreesWithoutCountingNestedBytesTwice() async throws {
        let home = try tempDir()
        defer { try? fm.removeItem(at: home) }
        let primary = home.appendingPathComponent("orca/projects/repo")
        let workspace = home.appendingPathComponent("orca/workspaces/repo/topic")
        let meta = primary.appendingPathComponent(".git/worktrees/topic")
        let nested = workspace.appendingPathComponent("embedded")
        try fm.createDirectory(at: meta, withIntermediateDirectories: true)
        try fm.createDirectory(at: nested.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try Data("gitdir: \(meta.path)\n".utf8).write(to: workspace.appendingPathComponent(".git"))
        try Data((workspace.appendingPathComponent(".git").path + "\n").utf8).write(to: meta.appendingPathComponent("gitdir"))
        try Data("../..\n".utf8).write(to: meta.appendingPathComponent("commondir"))
        try Data("ref: refs/heads/topic\n".utf8).write(to: meta.appendingPathComponent("HEAD"))
        try writeFile(nested.appendingPathComponent("archive.bin"), bytes: 100_000)
        try writeFile(workspace.appendingPathComponent("test"), bytes: 8192)
        let process = SystemProcessInfo(pid: 1234, name: "fixture", executablePath: workspace.path + "/test")
        let result = try await GitRepositoryScanner.discover(roots: [home], processes: [process])
        let copy = try #require(result.facts.first { $0.kind == .worktree })
        #expect(copy.worktreeLinkExists)
        #expect(copy.observedActivity)
        #expect(copy.volumeName != nil)
        #expect(copy.size?.lastModified != nil)
        #expect(copy.branch == "topic")
        #expect((copy.size?.totalAllocated ?? 0) < 100_000)
        #expect(ProjectGrouping.families(from: result.facts).map { $0.copies.count } == [2, 1])
        #expect(GitRepositoryReader.parseStatus("?? name\n!! fake\0 M changed\0") == GitStatusCounts(modified: 1, untracked: 1))
        #expect(GitRepositoryReader.parseStatus(" M partial") == nil)
    }
}
