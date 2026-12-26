import Darwin
import Foundation

/// A project marker identifies a directory to inspect. Only an independent
/// content check plus a complete Git check can authorize a specific artifact.
nonisolated enum BuildArtifactScanner {
    nonisolated enum Kind: Sendable {
        case output
        case dependency
    }

    nonisolated struct Rule: Sendable {
        let name: String?
        let prefix: String?
        let kind: Kind
        let markers: Set<String>
        let label: String

        func matches(_ directoryName: String) -> Bool {
            if let name { return directoryName == name }
            if let prefix { return directoryName.hasPrefix(prefix) }
            return false
        }
    }

    /// Marker files that identify a project root and validate nearby build dirs.
    nonisolated static let markerFiles: [String] = [
        "Cargo.toml", "Package.swift", "package.json", "pom.xml",
        "build.gradle", "build.gradle.kts", "settings.gradle", "settings.gradle.kts",
        "go.mod", "CMakeLists.txt", "pyproject.toml", "setup.py", "requirements.txt",
        "Podfile", "Gemfile",
    ]

    nonisolated static let rules: [Rule] = [
        // Possible build output. Broad directories remain inspection-only.
        Rule(name: "target", prefix: nil, kind: .output, markers: ["Cargo.toml", "pom.xml"], label: "Rust/Maven target"),
        Rule(name: ".build", prefix: nil, kind: .output, markers: ["Package.swift"], label: "SwiftPM build"),
        Rule(name: "dist", prefix: nil, kind: .output, markers: ["package.json", "pyproject.toml", "setup.py", "build.gradle", "build.gradle.kts", "pom.xml", "CMakeLists.txt"], label: "dist"),
        Rule(name: "build", prefix: nil, kind: .output, markers: ["package.json", "pyproject.toml", "setup.py", "build.gradle", "build.gradle.kts", "pom.xml", "CMakeLists.txt", "Package.swift"], label: "build"),
        Rule(name: "out", prefix: nil, kind: .output, markers: ["package.json", "build.gradle", "build.gradle.kts", "CMakeLists.txt"], label: "out"),
        Rule(name: ".next", prefix: nil, kind: .output, markers: ["package.json"], label: "Next.js"),
        Rule(name: ".nuxt", prefix: nil, kind: .output, markers: ["package.json"], label: "Nuxt"),
        Rule(name: ".output", prefix: nil, kind: .output, markers: ["package.json"], label: "Nuxt output"),
        Rule(name: ".svelte-kit", prefix: nil, kind: .output, markers: ["package.json"], label: "SvelteKit"),
        Rule(name: ".astro", prefix: nil, kind: .output, markers: ["package.json"], label: "Astro"),
        Rule(name: ".docusaurus", prefix: nil, kind: .output, markers: ["package.json"], label: "Docusaurus"),
        Rule(name: ".turbo", prefix: nil, kind: .output, markers: ["package.json"], label: "Turborepo cache"),
        Rule(name: ".parcel-cache", prefix: nil, kind: .output, markers: ["package.json"], label: "Parcel cache"),
        Rule(name: "coverage", prefix: nil, kind: .output, markers: ["package.json", "pyproject.toml", "setup.py", "Cargo.toml", "pom.xml", "build.gradle", "Package.swift", "go.mod", "Gemfile"], label: "coverage"),
        Rule(name: "__pycache__", prefix: nil, kind: .output, markers: ["pyproject.toml", "setup.py", "requirements.txt"], label: "Python bytecode"),
        Rule(name: ".pytest_cache", prefix: nil, kind: .output, markers: ["pyproject.toml", "setup.py", "requirements.txt"], label: "pytest cache"),
        Rule(name: ".mypy_cache", prefix: nil, kind: .output, markers: ["pyproject.toml", "setup.py", "requirements.txt"], label: "mypy cache"),
        Rule(name: ".ruff_cache", prefix: nil, kind: .output, markers: ["pyproject.toml", "setup.py", "requirements.txt"], label: "ruff cache"),
        Rule(name: ".gradle", prefix: nil, kind: .output, markers: ["build.gradle", "build.gradle.kts", "settings.gradle", "settings.gradle.kts"], label: "Gradle state"),
        Rule(name: nil, prefix: "cmake-build-", kind: .output, markers: ["CMakeLists.txt"], label: "CMake build"),
        // Installed dependencies / environments (review).
        Rule(name: "node_modules", prefix: nil, kind: .dependency, markers: ["package.json"], label: "node_modules"),
        Rule(name: ".venv", prefix: nil, kind: .dependency, markers: ["pyproject.toml", "setup.py", "requirements.txt"], label: "Python venv"),
        Rule(name: "venv", prefix: nil, kind: .dependency, markers: ["pyproject.toml", "setup.py", "requirements.txt"], label: "Python venv"),
        Rule(name: "Pods", prefix: nil, kind: .dependency, markers: ["Podfile"], label: "CocoaPods"),
        Rule(name: "vendor", prefix: nil, kind: .dependency, markers: ["go.mod", "Gemfile"], label: "vendor"),
    ]

    /// Build tools whose running processes warrant a warning before cleaning.
    nonisolated static let buildToolNames: Set<String> = [
        "cargo", "rustc", "xcodebuild", "swift", "swiftc", "gradle", "mvn",
        "cmake", "ninja", "make", "go", "swift-build", "swift-frontend", "swift-driver",
        "swiftpm", "swift-package", "xcbuild", "xcode", "xcbuildservice", "swift-test",
    ]

    nonisolated struct Result: Sendable {
        let output: [CleanItem]
        let dependencies: [CleanItem]
        let trackedOutput: [CleanItem]
        let runningTools: [String]
        /// Space each item frees, keyed by item URL.
        let reclaims: [URL: ItemReclaim]
    }

    /// Pure classification used by the walk and by tests: returns the matching
    /// rule only when the project markers validate the directory name.
    nonisolated static func rule(forName name: String, markers: Set<String>) -> Rule? {
        rules.first { $0.matches(name) && !$0.markers.isDisjoint(with: markers) }
    }

    /// True when a directory name matches any build/dependency rule. Used to
    /// prune regenerable trees from other scans (e.g. large-old-files) so they
    /// are neither traversed twice nor double-counted. Marker-independent on
    /// purpose: a folder named `target` or `node_modules` is never a place to
    /// surface individual personal files.
    nonisolated static func isArtifactDirectoryName(_ name: String) -> Bool {
        rules.contains { $0.matches(name) }
    }

    nonisolated static func markers(in directory: URL, fileManager: FileManager = .default) -> Set<String> {
        var present: Set<String> = []
        for marker in markerFiles
        where fileManager.fileExists(atPath: directory.appendingPathComponent(marker).path) {
            present.insert(marker)
        }
        return present
    }

    nonisolated static func runningBuildTools(processes: [SystemProcessInfo]? = nil) -> [String] {
        let list = processes ?? SystemProcessList.allProcesses()
        var found: Set<String> = []
        for process in list {
            let name = (process.name as NSString).lastPathComponent.lowercased()
            if buildToolNames.contains(name) { found.insert(name) }
        }
        return found.sorted()
    }

    nonisolated static func scan(
        roots: [URL],
        processes: [SystemProcessInfo]? = nil,
        fileManager: FileManager = .default,
        maxDepth: Int = 10,
        exclusions: CleanScanExclusions = .virtualMachines(),
        gitProbe: ArtifactGitProbe = ArtifactGitProbe(),
        progress: (@Sendable (Int) -> Void)? = nil
    ) async throws -> Result {
        var output: [CleanItem] = []
        var dependencies: [CleanItem] = []
        var reclaims: [URL: ItemReclaim] = [:]
        var examined = 0
        var seen: Set<String> = []  // case-insensitive path dedup (APFS)

        let validRoots = CleanDevRoots.normalized(roots.map(\.path)).filter {
            ArtifactGitProbe.verifiedPath($0) != nil && !excludedPath($0)
        }
        for root in exclusions.allowedRoots(validRoots) {
            try Task.checkCancellation()
            guard fileManager.fileExists(atPath: root.path) else { continue }
            walk(
                root, depth: 0, project: nil, maxDepth: maxDepth,
                fileManager: fileManager, exclusions: exclusions, seen: &seen,
                output: &output, dependencies: &dependencies, reclaims: &reclaims, examined: &examined
            )
            progress?(examined)
        }

        var blocked: [CleanItem] = []
        var safeOutput: [CleanItem] = []
        var reviewDependencies: [CleanItem] = []
        let live = processes ?? SystemProcessList.allProcesses()
        let runningTools = runningBuildTools(processes: live)
        var git = gitProbe
        for var item in output + dependencies {
            try Task.checkCancellation()
            var reason: ArtifactBlock? = item.verificationFailed ? .unknown : validate(&item, git: &git, processes: live)
            if reason == nil {
                item.preview = CleanupPreview.capture(item.url)
                if item.preview == nil { reason = .unknown }
            }
            if let reason {
                var diagnostic = CleanItem(
                    url: item.url, name: item.name, allocatedSize: item.allocatedSize,
                    modifiedAt: item.modifiedAt, category: .trackedBuildOutput,
                    projectRoot: item.projectRoot, detail: item.detail
                )
                diagnostic.artifactBlock = reason
                blocked.append(diagnostic)
                reclaims.removeValue(forKey: item.url)
            } else if item.category == .dependencies {
                reviewDependencies.append(item)
            } else {
                safeOutput.append(item)
            }
        }
        try Task.checkCancellation()

        let sorter: (CleanItem, CleanItem) -> Bool = { lhs, rhs in
            let lp = lhs.projectRoot?.path ?? "", rp = rhs.projectRoot?.path ?? ""
            if lp != rp { return lp.localizedStandardCompare(rp) == .orderedAscending }
            return lhs.allocatedSize > rhs.allocatedSize
        }
        return Result(
            output: safeOutput.sorted(by: sorter),
            dependencies: reviewDependencies.sorted(by: sorter),
            trackedOutput: blocked.sorted(by: sorter),
            runningTools: runningTools,
            reclaims: reclaims
        )
    }

    private nonisolated static func walk(
        _ directory: URL,
        depth: Int,
        project: (root: URL, markers: Set<String>)?,
        maxDepth: Int,
        fileManager: FileManager,
        exclusions: CleanScanExclusions,
        seen: inout Set<String>,
        output: inout [CleanItem],
        dependencies: inout [CleanItem],
        reclaims: inout [URL: ItemReclaim],
        examined: inout Int
    ) {
        guard depth <= maxDepth, !Task.isCancelled else { return }
        guard let children = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey],
            options: []
        ) else { return }

        var ownMarkers = Set(children.map(\.lastPathComponent)).intersection(markerFiles)
        if !ownMarkers.contains("Package.swift"), children.contains(where: { $0.pathExtension == "xcodeproj" }),
           ArtifactContents.hasSwiftProject(directory) { ownMarkers.insert("Package.swift") }
        let context = ownMarkers.isEmpty ? project : (root: directory, markers: ownMarkers)
        for child in children {
            if Task.isCancelled { return }
            let name = child.lastPathComponent
            if excludedComponent(name) { continue }
            let values = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values?.isSymbolicLink == false else { continue }
            guard values?.isDirectory == true, !exclusions.contains(child) else { continue }

            if let context, let rule = rule(forName: name, markers: context.markers) {
                guard seen.insert(CleanupSafety.canonical(child)).inserted else { continue }
                let slices = name == ".build" && context.root == directory
                    ? ArtifactContents.slices(in: directory) : []
                for candidate in slices.isEmpty ? [child] : slices {
                    guard !Task.isCancelled else { return }
                    examined += 1
                    var tally = ReclaimTally()
                    var allocated: Int64 = 0
                    var complete = true
                    do {
                        try CleanTreeWalker.walk(candidate, tick: { try Task.checkCancellation() },
                                                 onIncomplete: { complete = false }) { file in
                            allocated += file.allocatedSize
                            tally.addFile(file)
                        }
                    } catch { return }
                    if complete { reclaims[candidate] = tally.finish() }
                    let modified = (try? candidate.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                    var item = CleanItem(
                        url: candidate, name: candidate.lastPathComponent, allocatedSize: allocated,
                        modifiedAt: modified, category: rule.kind == .output ? .buildArtifacts : .dependencies,
                        projectRoot: context.root, detail: slices.isEmpty ? rule.label : candidate.lastPathComponent
                    )
                    item.verificationFailed = !complete
                    if rule.kind == .output { output.append(item) } else { dependencies.append(item) }
                }
                continue  // prune: never descend into a recorded build/deps dir
            }

            walk(
                child, depth: depth + 1, project: context, maxDepth: maxDepth,
                fileManager: fileManager, exclusions: exclusions, seen: &seen,
                output: &output, dependencies: &dependencies, reclaims: &reclaims, examined: &examined
            )
        }
    }

    private static func excludedComponent(_ component: String) -> Bool {
        let name = component.lowercased()
        return CleanupSafety.reservedName(name) || name == "products" || name == "application support"
    }

    private static func excludedPath(_ url: URL) -> Bool {
        CleanupSafety.blocksProject(url) ||
            url.pathComponents.contains { excludedComponent($0) || isArtifactDirectoryName($0) }
    }

    static func hasRepositoryAncestor(_ url: URL) -> Bool {
        var info = stat()
        let directory = lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
            ? url : url.deletingLastPathComponent()
        do { return try ArtifactGitProbe.repository(above: directory) != nil }
        catch { return true }
    }

    static func canMoveNow(
        _ item: CleanItem, processes: [SystemProcessInfo] = SystemProcessList.allProcesses()
    ) -> Bool {
        guard item.artifactBlock == nil else { return false }
        var latest = item
        var git = ArtifactGitProbe()
        return validate(&latest, git: &git, processes: processes) == nil
            && latest.artifactReviewOnly == item.artifactReviewOnly
    }

    private static func validate(
        _ item: inout CleanItem, git: inout ArtifactGitProbe, processes: [SystemProcessInfo]
    ) -> ArtifactBlock? {
        guard let project = item.projectRoot, !excludedPath(project), !CleanupSafety.blocksProject(item.url),
              item.category == .buildArtifacts || item.category == .dependencies else { return .unknown }
        let state = git.state(item.url, project: project)
        guard case .ignored(let reviewOnly) = state else { return state.block ?? .unknown }
        let python = item.url.lastPathComponent == "__pycache__"
        let dependency = item.category == .dependencies
        if dependency {
            guard ArtifactContents.verifiedNpmCopy(item.url, project: project) else { return .unverifiedContents }
        } else if python {
            guard rule(forName: "__pycache__", markers: markers(in: project)) != nil,
                  bytecodeOnly(item.url) else { return .unverifiedContents }
        } else {
            guard ArtifactContents.isGeneratedSwiftCache(item.url, project: project) else { return .unverifiedContents }
        }
        guard !processes.isEmpty, runningBuildTools(processes: processes).isEmpty,
              !processes.contains(where: { process in
                  let name = (process.name as NSString).lastPathComponent.lowercased()
                  return (python && name.hasPrefix("python"))
                      || (dependency && ["node", "npm", "npx", "pnpm", "yarn", "bun"].contains(name))
                      || process.executablePath.hasPrefix(item.url.path + "/")
              }) else { return .active }
        item.artifactReviewOnly = reviewOnly || dependency
        return nil
    }

    /// Preserve orphaned bytecode, custom files and links. Each cached module
    /// needs a sibling source file and a CPython bytecode header.
    private static func bytecodeOnly(_ url: URL) -> Bool {
        guard let children = try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil),
              !children.isEmpty else { return false }
        return children.allSatisfy { child in
            guard !Task.isCancelled,
                  let match = child.lastPathComponent.wholeMatch(of: /^([A-Za-z_][A-Za-z_0-9]*)\.cpython-[0-9]{2,3}(?:\.opt-[12])?\.pyc$/)
            else { return false }
            let source = url.deletingLastPathComponent().appendingPathComponent(String(match.1) + ".py")
            var info = stat()
            guard lstat(source.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return false }
            let fd = open(child.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
            guard fd >= 0 else { return false }
            defer { close(fd) }
            var header = [UInt8](repeating: 0, count: 16)
            return fstat(fd, &info) == 0 && info.st_mode & S_IFMT == S_IFREG && info.st_size > 16
                && read(fd, &header, 16) == 16 && header[2] == 13 && header[3] == 10
        }
    }
}
