import Foundation

/// Finds regenerable build output and installed dependencies inside user-defined
/// developer roots. A directory is only offered when a project marker nearby
/// validates it (e.g. `target` requires `Cargo.toml` or `pom.xml`), which avoids
/// false positives from ambiguous names like `build`, `dist` or `target`.
/// Nothing here deletes; every candidate is later moved to the Trash by the user.
nonisolated enum BuildArtifactScanner {
    nonisolated enum Kind: Sendable {
        case output       // regenerable build output → safe
        case dependency   // installed deps/environment → review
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
        // Regenerable build output (safe).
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
        "cmake", "ninja", "make", "go",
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
        progress: (@Sendable (Int) -> Void)? = nil
    ) async throws -> Result {
        var output: [CleanItem] = []
        var dependencies: [CleanItem] = []
        var reclaims: [URL: ItemReclaim] = [:]
        var examined = 0
        var seen: Set<String> = []  // case-insensitive path dedup (APFS)

        for root in exclusions.allowedRoots(CleanDevRoots.normalized(roots.map(\.path))) {
            try Task.checkCancellation()
            guard fileManager.fileExists(atPath: root.path) else { continue }
            walk(
                root, depth: 0, project: nil, maxDepth: maxDepth,
                fileManager: fileManager, exclusions: exclusions, seen: &seen,
                output: &output, dependencies: &dependencies, reclaims: &reclaims, examined: &examined
            )
            progress?(examined)
        }

        // Git-tracked output may be a committed/published artifact → review.
        var tracked: [CleanItem] = []
        var safeOutput: [CleanItem] = []
        for item in output {
            try Task.checkCancellation()
            if let projectRoot = item.projectRoot, isGitTracked(item.url, projectRoot: projectRoot) {
                tracked.append(CleanItem(
                    url: item.url, name: item.name, allocatedSize: item.allocatedSize,
                    modifiedAt: item.modifiedAt, category: .trackedBuildOutput,
                    projectRoot: item.projectRoot, detail: item.detail
                ))
            } else {
                safeOutput.append(item)
            }
        }

        let sorter: (CleanItem, CleanItem) -> Bool = { lhs, rhs in
            let lp = lhs.projectRoot?.path ?? "", rp = rhs.projectRoot?.path ?? ""
            if lp != rp { return lp.localizedStandardCompare(rp) == .orderedAscending }
            return lhs.allocatedSize > rhs.allocatedSize
        }
        return Result(
            output: safeOutput.sorted(by: sorter),
            dependencies: dependencies.sorted(by: sorter),
            trackedOutput: tracked.sorted(by: sorter),
            runningTools: runningBuildTools(processes: processes),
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
        let ownMarkers = markers(in: directory, fileManager: fileManager)
        let context = ownMarkers.isEmpty ? project : (root: directory, markers: ownMarkers)

        guard let children = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey],
            options: []
        ) else { return }

        for child in children {
            if Task.isCancelled { return }
            let name = child.lastPathComponent
            if name == ".git" { continue }
            let values = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            if values?.isSymbolicLink == true { continue }
            guard values?.isDirectory == true, !exclusions.contains(child) else { continue }

            if let context, let rule = rule(forName: name, markers: context.markers) {
                let key = child.path.lowercased()
                guard !seen.contains(key) else { continue }
                seen.insert(key)
                examined += 1
                var tally: ReclaimTally? = ReclaimTally()
                let measurement = (try? DirectorySizeMeasurer.measure(child, tally: &tally))
                    ?? DirectorySizeMeasurer.Measurement(allocatedSize: 0, fileCount: 0)
                reclaims[child] = tally?.finish()
                let modified = (try? child.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                let item = CleanItem(
                    url: child, name: name, allocatedSize: measurement.allocatedSize,
                    modifiedAt: modified, category: rule.kind == .output ? .buildArtifacts : .dependencies,
                    projectRoot: context.root, detail: rule.label
                )
                if rule.kind == .output { output.append(item) } else { dependencies.append(item) }
                continue  // prune: never descend into a recorded build/deps dir
            }

            walk(
                child, depth: depth + 1, project: context, maxDepth: maxDepth,
                fileManager: fileManager, exclusions: exclusions, seen: &seen,
                output: &output, dependencies: &dependencies, reclaims: &reclaims, examined: &examined
            )
        }
    }

    /// True when the directory contains git-tracked files (a committed artifact).
    /// Ignored or non-repo directories return false. Runs `git ls-files` scoped
    /// to the project root so it never touches unrelated repositories.
    nonisolated static func isGitTracked(_ url: URL, projectRoot: URL) -> Bool {
        let rootPath = projectRoot.standardizedFileURL.path
        let targetPath = url.standardizedFileURL.path
        guard targetPath.hasPrefix(rootPath + "/") else { return false }
        let relative = String(targetPath.dropFirst(rootPath.count + 1))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", rootPath, "ls-files", "--", relative]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return false }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return false }
        return !data.isEmpty
    }
}
