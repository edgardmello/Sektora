import Darwin
import Foundation

nonisolated enum ArtifactBlock: String, Sendable {
    case tracked, unknown, outsideRepository, untracked, submodule, unverifiedContents, active
}

/// A failed query is never evidence of absence. Reads the index once per
/// working tree during discovery and again from scratch at execution.
nonisolated struct ArtifactGitProbe: Sendable {
    enum State: Equatable, Sendable {
        case tracked, ignored(reviewOnly: Bool), untracked, outsideRepository, submodule, unknown

        var block: ArtifactBlock? {
            switch self {
            case .tracked: .tracked
            case .ignored: nil
            case .untracked: .untracked
            case .outsideRepository: .outsideRepository
            case .submodule: .submodule
            case .unknown: .unknown
            }
        }
    }

    typealias Query = @Sendable (URL, [String]) -> Data?
    private var snapshots: [String: Snapshot] = [:]
    private let query: Query

    init(query: @escaping Query = ReadOnlyGit.run) {
        self.query = query
    }

    // Foundation may report /var where Git returns /private/var, even for
    // the same entry. Only permit these two known Darwin redirects.
    static func verifiedPath(_ url: URL) -> String? {
        let path = url.path
        guard url.isFileURL, !url.pathComponents.contains(".."), !url.pathComponents.contains("."),
              let real = realpath(path, nil) else { return nil }
        defer { free(real) }
        let resolved = String(cString: real)
        let expected = path.hasPrefix("/var/") || path.hasPrefix("/tmp/") ? "/private" + path : path
        return expected == resolved ? resolved : nil
    }

    /// Includes invalid .git entries and denied access, so manual removal can
    /// never bypass the check by switching to an alternate scanner.
    static func repository(above directory: URL) throws -> URL? {
        var parent = directory
        while true {
            var info = stat()
            if lstat(parent.appendingPathComponent(".git").path, &info) == 0 {
                return parent
            }
            guard errno == ENOENT else { throw CocoaError(.fileReadUnknown) }
            if parent.path == "/" { return nil }
            parent.deleteLastPathComponent()
        }
    }

    mutating func state(_ url: URL, project: URL) -> State {
        guard let path = Self.verifiedPath(url), let projectPath = Self.verifiedPath(project),
              path.hasPrefix(projectPath + "/") else { return .unknown }
        do {
            guard let root = try Self.repository(above: URL(filePath: projectPath, directoryHint: .isDirectory))
            else { return .outsideRepository }
            guard try Self.repository(above: URL(filePath: path, directoryHint: .isDirectory))?.path == root.path else { return .unknown }
            let snapshot = snapshots[root.path] ?? Snapshot(root: root, query: query)
            snapshots[root.path] = snapshot
            return snapshot.state(relative: String(path.dropFirst(root.path.count + 1)))
        } catch {
            return .unknown
        }
    }

    private struct Snapshot: Sendable {
        var tracked: Set<String> = []
        var ignored: Set<String> = []
        var reviewOnly = false
        var fallback: State = .unknown

        init(root: URL, query: Query) {
            let entry = root.appendingPathComponent(".git")
            var info = stat()
            guard ArtifactGitProbe.verifiedPath(entry) != nil, lstat(entry.path, &info) == 0,
                  info.st_mode & S_IFMT == S_IFDIR || (info.st_mode & S_IFMT == S_IFREG && info.st_size <= 4096),
                  let gitEntry = GitRepositoryReader.entry(in: root) else { return }
            let gitDir: URL
            switch gitEntry {
            case .directory(let path):
                gitDir = path
            case .file(let target):
                gitDir = GitRepositoryReader.resolveTarget(target, relativeTo: root)
                let kind = GitRepositoryReader.classify(gitEntry, resolvedGitDir: gitDir)
                if kind == .submodule {
                    fallback = .submodule
                    return
                }
                let link = gitDir.appendingPathComponent("gitdir")
                guard kind == .worktree, ArtifactGitProbe.verifiedPath(link) != nil,
                      lstat(link.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= 4096,
                      let backlink = try? String(contentsOf: link, encoding: .utf8),
                      ArtifactGitProbe.verifiedPath(GitRepositoryReader.resolveTarget(
                        backlink.trimmingCharacters(in: .newlines), relativeTo: gitDir
                      )) == entry.path else { return }
            }
            var lock = stat()
            guard lstat(gitDir.appendingPathComponent("index.lock").path, &lock) < 0, errno == ENOENT,
                  let top = query(root, ["rev-parse", "--show-toplevel"]),
                  String(data: top, encoding: .utf8) == root.path + "\n",
                  let index = query(root, ["ls-files", "-z", "--cached", "--"]),
                  let indexPaths = Self.paths(index) else { return }
            // Include staged removals too. An unborn HEAD allows detecting
            // tracked paths above, but never certifies a cleanup.
            tracked = Set(indexPaths.map { $0.lowercased() })
            guard let tree = query(root, ["ls-tree", "-rz", "--name-only", "HEAD", "--"]),
                  let headPaths = Self.paths(tree) else { return }
            tracked.formUnion(headPaths.map { $0.lowercased() })
            if tracked.contains(".gitmodules") || FileManager.default.fileExists(atPath: root.appendingPathComponent(".gitmodules").path) {
                // Never recurse into a submodule's repository-local config.
                reviewOnly = true
            }
            guard let status = ReadOnlyGit.status(root, query: query),
                  let records = Self.paths(status) else { return }
            for record in records {
                guard record.count > 3, record.dropFirst(2).first == " " else { return }
                if record.hasPrefix("!! ") {
                    let path = String(record.dropFirst(3))
                    ignored.insert(path.hasSuffix("/") ? String(path.dropLast()) : path)
                } else {
                    reviewOnly = true
                }
            }
            fallback = .untracked
        }

        private static func paths(_ data: Data) -> [String]? {
            guard data.isEmpty || data.last == 0, let text = String(data: data, encoding: .utf8) else { return nil }
            return text.split(separator: "\0").map(String.init)
        }

        func state(relative: String) -> State {
            let key = relative.lowercased()
            if tracked.contains(where: { $0 == key || $0.hasPrefix(key + "/") || key.hasPrefix($0 + "/") }) {
                return .tracked
            }
            guard fallback == .untracked,
                  ignored.contains(where: { relative == $0 || relative.hasPrefix($0 + "/") })
            else { return fallback }
            let otherIgnored = ignored.contains { relative != $0 && !relative.hasPrefix($0 + "/") }
            return .ignored(reviewOnly: reviewOnly || otherIgnored)
        }
    }
}

/// Only local, non-interactive Git queries. No shell, remote fetch, hooks,
/// fsmonitor, optional index refresh or inherited repository selection.
nonisolated enum ReadOnlyGit {
    static func status(_ root: URL, query: ArtifactGitProbe.Query = run) -> Data? {
        // git status can run clean filters. Refuse repository-local filters
        // instead of trusting configuration from a discovered repository.
        guard let config = query(root, ["config", "--name-only", "--list", "-z"]),
              let keys = String(data: config, encoding: .utf8),
              !keys.lowercased().split(separator: "\0").contains(where: { $0.hasPrefix("filter.") })
        else { return nil }
        return query(root, ["status", "--porcelain=v1", "--no-renames", "-z", "--ignored=matching",
                            "--untracked-files=normal", "--ignore-submodules=all", "--"])
    }

    static func run(_ root: URL, arguments: [String]) -> Data? {
        guard !Task.isCancelled else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["--literal-pathspecs", "--no-optional-locks", "-c", "core.fsmonitor=false",
                             "-c", "core.hooksPath=/dev/null", "-c", "core.untrackedCache=false",
                             "-C", root.path] + arguments
        process.environment = [
            "LC_ALL": "C", "PATH": "/usr/bin:/bin", "HOME": "/var/empty",
            "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_ALLOW_PROTOCOL": "",
            "GIT_TERMINAL_PROMPT": "0", "GIT_NO_LAZY_FETCH": "1"
        ]
        let output = Pipe(), errors = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = errors
        let fd = output.fileHandleForReading.fileDescriptor
        let errorFD = errors.fileHandleForReading.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0, fcntl(errorFD, F_SETFL, O_NONBLOCK) == 0 else { return nil }
        do { try process.run() } catch { return nil }
        defer { if process.isRunning { process.terminate() } }
        let deadline = ContinuousClock.now + .seconds(5)
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 32 * 1024)
        while !Task.isCancelled && .now < deadline {
            // Treat all stderr (including "could not open directory") as
            // incomplete coverage, even when Git exits successfully.
            let error = read(errorFD, &buffer, 1)
            guard error == 0 || (error < 0 && errno == EAGAIN) else { return nil }
            let count = read(fd, &buffer, buffer.count)
            if count > 0 {
                guard result.count + count <= 16 * 1024 * 1024 else { return nil }
                result.append(contentsOf: buffer.prefix(count))
            } else if count == 0 && error == 0 && !process.isRunning {
                return process.terminationReason == .exit && process.terminationStatus == 0 ? result : nil
            } else if count == 0 || errno == EAGAIN {
                usleep(2_000)
            } else { return nil }
        }
        return nil
    }
}
