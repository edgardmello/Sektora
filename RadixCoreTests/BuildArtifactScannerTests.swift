import Foundation
import Testing

@testable import RadixCore

@Suite
struct BuildArtifactScannerTests {
    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("radix-build-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func write(_ bytes: Int, to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x41, count: bytes).write(to: url)
    }

    private func marker(_ name: String, in project: URL) throws {
        try write(16, to: project.appendingPathComponent(name))
    }

    private func details(_ items: [CleanItem]) -> [String] {
        items.map { $0.detail ?? "" }.sorted()
    }

    private func projects(_ items: [CleanItem]) -> [String] {
        items.map { $0.projectRoot?.lastPathComponent ?? "" }.sorted()
    }

    @Test
    func rustTargetRequiresCargoMarkerAndIsInspectionOnly() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let project = root.appendingPathComponent("crate")
        try marker("Cargo.toml", in: project)
        try write(8_192, to: project.appendingPathComponent("target/debug/app"))

        let scan = try await BuildArtifactScanner.scan(roots: [root])
        #expect(scan.output.isEmpty)
        let item = try #require(scan.trackedOutput.first)
        #expect(item.name == "target")
        #expect(item.detail == "Rust/Maven target")
        #expect(item.artifactBlock == .outsideRepository)
        #expect(item.projectRoot?.lastPathComponent == "crate")
        #expect(item.allocatedSize >= 8_192)
        #expect(scan.dependencies.isEmpty)
    }

    @Test
    func targetWithoutMarkerIsIgnored() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try write(8_192, to: root.appendingPathComponent("loose/target/debug/app"))

        let scan = try await BuildArtifactScanner.scan(roots: [root])
        #expect(scan.output.isEmpty)
        #expect(scan.dependencies.isEmpty)
    }

    @Test
    func unverifiedDependenciesAreOnlyForInspection() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let js = root.appendingPathComponent("web")
        try marker("package.json", in: js)
        try write(4_096, to: js.appendingPathComponent("node_modules/pkg/index.js"))
        try write(4_096, to: js.appendingPathComponent("dist/bundle.js"))

        let py = root.appendingPathComponent("service")
        try marker("pyproject.toml", in: py)
        try write(4_096, to: py.appendingPathComponent(".venv/lib/site.py"))

        let scan = try await BuildArtifactScanner.scan(roots: [root])
        #expect(scan.dependencies.isEmpty)
        #expect(scan.output.isEmpty)
        #expect(details(scan.trackedOutput) == ["Python venv", "dist", "node_modules"])
        #expect(scan.trackedOutput.allSatisfy { $0.artifactBlock == .outsideRepository })
        #expect(CleanCategoryID.dependencies.risk == .review)
        #expect(CleanCategoryID.buildArtifacts.risk == .safe)
    }

    @Test
    func goVendorRequiresGoModAndPodsRequirePodfile() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let go = root.appendingPathComponent("gosvc")
        try marker("go.mod", in: go)
        try write(2_048, to: go.appendingPathComponent("vendor/lib/x.go"))
        // A vendor folder without a validating marker must not match.
        try write(2_048, to: root.appendingPathComponent("phpapp/vendor/lib/x.php"))

        let ios = root.appendingPathComponent("iosapp")
        try marker("Podfile", in: ios)
        try write(2_048, to: ios.appendingPathComponent("Pods/AFNetworking/x.m"))

        let scan = try await BuildArtifactScanner.scan(roots: [root])
        #expect(details(scan.trackedOutput) == ["CocoaPods", "vendor"])
        #expect(projects(scan.trackedOutput) == ["gosvc", "iosapp"])
    }

    @Test
    func containerRootDiscoversChildProjects() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let a = root.appendingPathComponent("projA")
        try marker("Cargo.toml", in: a)
        try write(2_048, to: a.appendingPathComponent("target/x"))
        let b = root.appendingPathComponent("projB")
        try marker("Package.swift", in: b)
        try write(2_048, to: b.appendingPathComponent(".build/x"))

        let scan = try await BuildArtifactScanner.scan(roots: [root])
        #expect(details(scan.trackedOutput) == ["Rust/Maven target", "SwiftPM build"])
        #expect(projects(scan.trackedOutput) == ["projA", "projB"])
    }

    @Test
    func cmakeBuildPrefixMatches() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let project = root.appendingPathComponent("cpp")
        try marker("CMakeLists.txt", in: project)
        try write(2_048, to: project.appendingPathComponent("cmake-build-debug/obj.o"))

        let scan = try await BuildArtifactScanner.scan(roots: [root])
        #expect(details(scan.trackedOutput) == ["CMake build"])
    }

    @Test
    func symlinkedArtifactIsNotFollowed() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let project = root.appendingPathComponent("crate")
        try marker("Cargo.toml", in: project)
        let real = root.appendingPathComponent("elsewhere")
        try write(2_048, to: real.appendingPathComponent("x"))
        try FileManager.default.createSymbolicLink(
            at: project.appendingPathComponent("target"), withDestinationURL: real)

        let scan = try await BuildArtifactScanner.scan(roots: [root])
        #expect(scan.output.isEmpty)
    }

    @Test
    func gitTrackedOutputMovesToInspection() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let project = root.appendingPathComponent("crate")
        try marker("Cargo.toml", in: project)
        try write(2_048, to: project.appendingPathComponent("target/committed.o"))
        try runGit(["init", "-q"], in: project)
        try runGit(["add", "target/committed.o"], in: project)

        let scan = try await BuildArtifactScanner.scan(roots: [root])
        #expect(scan.output.isEmpty)
        #expect(scan.trackedOutput.count == 1)
        #expect(scan.trackedOutput[0].category == .trackedBuildOutput)
        #expect(scan.trackedOutput.first?.artifactBlock == .tracked)
    }

    @Test
    func runningBuildToolsAreDetectedFromInjectedProcesses() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let project = root.appendingPathComponent("crate")
        try marker("Cargo.toml", in: project)
        try write(2_048, to: project.appendingPathComponent("target/x"))

        let busy = [SystemProcessInfo(pid: 1, name: "cargo", executablePath: "/usr/bin/cargo")]
        let idle = [SystemProcessInfo(pid: 2, name: "Finder", executablePath: "/System/Finder")]
        #expect(try await BuildArtifactScanner.scan(roots: [root], processes: busy).runningTools == ["cargo"])
        #expect(try await BuildArtifactScanner.scan(roots: [root], processes: idle).runningTools.isEmpty)
    }

    @Test
    func cleanScannerIntegratesBuildCategories() async throws {
        let home = try makeRoot()
        defer { try? FileManager.default.removeItem(at: home) }
        let project = home.appendingPathComponent("crate")
        try marker("Cargo.toml", in: project)
        try write(4_096, to: project.appendingPathComponent("target/x"))

        let result = try await CleanScanner.scan(home: home, devRoots: [home])
        let build = result.categories.first { $0.id == .trackedBuildOutput }
        #expect(build?.items.count == 1)
        #expect(build?.items.first?.artifactBlock == .outsideRepository)
    }

    @Test
    func blockedArtifactsCannotReachCleanup() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let tracked = root.appendingPathComponent("demo[*]")
        try marker("package.json", in: tracked)
        try marker("package-lock.json", in: tracked)
        try write(1, to: tracked.appendingPathComponent("node_modules/pkg/index.js"))
        try runGit(["init", "-q"], in: tracked)
        try runGit(["add", "node_modules"], in: tracked)
        let broken = root.appendingPathComponent("dangling")
        try marker("Package.swift", in: broken)
        try write(1, to: broken.appendingPathComponent(".build/cache"))
        try Data("gitdir: ../missing/worktrees/fixture".utf8).write(to: broken.appendingPathComponent(".git"))
        let nested = root.appendingPathComponent("nested")
        try marker("Package.swift", in: nested)
        try write(1, to: nested.appendingPathComponent(".build/checkouts/app/.git/HEAD"))
        try runGit(["init", "-q"], in: nested)
        let embedded = root.appendingPathComponent("Fixture.app/Contents/Resources")
        try marker("package.json", in: embedded)
        try write(1, to: embedded.appendingPathComponent("node_modules/runtime/index.js"))

        let scan = try await BuildArtifactScanner.scan(roots: [root, embedded], processes: [])
        #expect(scan.output.isEmpty)
        #expect(scan.dependencies.isEmpty)
        #expect(scan.reclaims.isEmpty)
        #expect(Set(projects(scan.trackedOutput)) == ["demo[*]", "dangling", "nested"])
    }

    @Test
    func directExecutorRejectsTrackedDependencyWithFreshIdentity() async throws {
        let root = try makeRoot().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let dependency = root.appendingPathComponent("node_modules", isDirectory: true)
        try marker("package.json", in: root)
        try marker("package-lock.json", in: root)
        try write(32, to: dependency.appendingPathComponent("pkg/index.js"))
        try runGit(["init", "-q"], in: root)
        var forged = CleanItem(url: dependency, name: "node_modules", allocatedSize: 32,
                               modifiedAt: nil, category: .dependencies, projectRoot: root)
        forged.preview = CleanupPreview.capture(dependency)
        try #require(forged.preview != nil)
        try runGit(["add", "node_modules"], in: root)
        let executor = ToolTrashExecutor(
            home: root, processes: { [idle] in idle }, isIdle: { _ in true },
            move: { _ in Issue.record("Versioned dependency reached the trash operation") }, roots: { [root] }
        )
        let result = await executor.execute([.clean(forged)], isReadOnly: { false })
        #expect(result.moved.isEmpty)
        #expect(result.blocked == [dependency])
    }

    private var idle: [SystemProcessInfo] {
        [SystemProcessInfo(pid: 1, name: "Finder", executablePath: "/System/Finder")]
    }

    private func cacheFixture() throws -> URL {
        let root = try makeRoot().resolvingSymlinksInPath()
        try marker("pyproject.toml", in: root)
        try marker("module.py", in: root)
        try Data("__pycache__/\n".utf8).write(to: root.appendingPathComponent(".gitignore"))
        try runGit(["init", "-q"], in: root)
        try runGit(["add", "."], in: root)
        try runGit(["-c", "user.name=Test", "-c", "user.email=test@example.test", "commit", "-qm", "fixture"], in: root)
        let cache = root.appendingPathComponent("__pycache__", isDirectory: true)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        try Data([0xcb, 0x0d, 13, 10] + [UInt8](repeating: 0, count: 32))
            .write(to: cache.appendingPathComponent("module.cpython-312.pyc"))
        return root
    }

    @Test
    func gitUnavailableOrIncompleteBlocksEvenBytecode() async throws {
        let root = try cacheFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        for command in ["rev-parse", "ls-files", "ls-tree", "config", "status"] {
            let scan = try await BuildArtifactScanner.scan(roots: [root], processes: idle, gitProbe: ArtifactGitProbe { root, args in
                args.first == command ? nil : ReadOnlyGit.run(root, arguments: args)
            })
            #expect(scan.output.isEmpty)
            #expect(scan.trackedOutput.first?.artifactBlock == .unknown)
            #expect(scan.reclaims.isEmpty)
        }
    }

    @Test
    func ignoredAloneIsNotProofAndLocalEditsRequireReview() async throws {
        let root = try cacheFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let scan = try await BuildArtifactScanner.scan(roots: [root], processes: idle)
        let item = try #require(scan.output.first)
        #expect(!item.artifactReviewOnly)
        #expect(BuildArtifactScanner.canMoveNow(item, processes: idle))
        #expect(!BuildArtifactScanner.canMoveNow(item, processes: []))
        #expect(!BuildArtifactScanner.canMoveNow(item, processes: [
            SystemProcessInfo(pid: 5, name: "python3", executablePath: "/bin/python3")
        ]))
        try write(42, to: root.appendingPathComponent("module.py"))
        #expect(!BuildArtifactScanner.canMoveNow(item, processes: idle))
        let dirty = try await BuildArtifactScanner.scan(roots: [root], processes: idle)
        #expect(dirty.output.first?.artifactReviewOnly == true)
        try write(5, to: item.url.appendingPathComponent("unique.json"))
        let mixed = try await BuildArtifactScanner.scan(roots: [root], processes: idle)
        #expect(mixed.trackedOutput.first?.artifactBlock == .unverifiedContents)
        try runGit(["add", "-f", "__pycache__"], in: root)
        let tracked = try await BuildArtifactScanner.scan(roots: [root], processes: idle)
        #expect(tracked.trackedOutput.first?.artifactBlock == .tracked)
    }

    @Test
    func untrackedAndSubmoduleAreBlocked() async throws {
        let root = try cacheFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try write(42, to: root.appendingPathComponent("dist/file.js"))
        let scan = try await BuildArtifactScanner.scan(roots: [root], processes: idle)
        #expect(scan.trackedOutput.first?.artifactBlock == .untracked)
        let sub = root.appendingPathComponent("component")
        try marker("Package.swift", in: sub)
        try write(42, to: sub.appendingPathComponent(".build/cache"))
        try Data("gitdir: ../.git/modules/component".utf8).write(to: sub.appendingPathComponent(".git"))
        let isolated = try await BuildArtifactScanner.scan(roots: [sub], processes: idle)
        #expect(isolated.trackedOutput.first?.artifactBlock == .submodule)
        #expect(BuildArtifactScanner.hasRepositoryAncestor(sub))
    }

    private func runGit(_ args: [String], in directory: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = args
        process.currentDirectoryURL = directory
        process.environment = ["GIT_CONFIG_NOSYSTEM": "1", "HOME": directory.path]
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
    }
}

@Suite
struct CleanDevRootsTests {
    @Test
    func normalizationExpandsTildeDedupesAndDropsRoot() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let input = ["~/Dev", "\(home)/Dev", "/", "~/Projects", " ~/Dev "]
        let normalized = CleanDevRoots.normalized(input).map(\.path)
        #expect(normalized.count == 2)
        #expect(normalized.contains("\(home)/Dev"))
        #expect(normalized.contains("\(home)/Projects"))
        #expect(!normalized.contains("/"))
    }

    @Test
    func emptyAndWhitespacePathsAreDropped() {
        #expect(CleanDevRoots.normalized(["", "   ", "\n"]).isEmpty)
    }
}
