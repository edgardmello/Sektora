import Darwin
import Foundation

/// Only fixed argument lists are executable. Never pass a scanned name to a shell.
nonisolated enum CacheCleanup: Sendable, Equatable {
    case uv, uvPrune, npm, npx, brew, docker, orbStack

    var tool: String {
        switch self {
        case .uv, .uvPrune: "uv"
        case .npm, .npx: "npm"
        case .brew: "brew"
        case .docker, .orbStack: "docker"
        }
    }

    var arguments: [String] {
        switch self {
        case .uv: ["cache", "clean"]
        case .uvPrune: ["cache", "prune"]
        case .npm: ["cache", "clean", "--force"]
        case .npx: ["cache", "npx", "rm", "--force"]
        case .brew: ["cleanup", "--prune=all"]
        case .docker, .orbStack: ["builder", "prune", "--force"]
        }
    }

    /// uv deletes caches of a million files and can take many minutes; the user can cancel it.
    var timeout: Duration? {
        switch self {
        case .uv, .uvPrune: nil
        case .npm, .npx, .brew, .docker, .orbStack: .seconds(300)
        }
    }

    /// Whether another process holds the lock this command would wait for. Every running
    /// `uv run`/`uvx` (often an MCP server) keeps a shared lock on the uv cache.
    func isCacheLocked(at cache: URL) -> Bool {
        guard self == .uv || self == .uvPrune else { return false }
        let descriptor = open(cache.appendingPathComponent(".lock").path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        return flock(descriptor, LOCK_EX | LOCK_NB) != 0 && errno == EWOULDBLOCK
    }

    var display: String { ([tool] + arguments).joined(separator: " ") }

    static func searchDirectories(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        path: String = ProcessInfo.processInfo.environment["PATH"] ?? ""
    ) -> [String] {
        func versionBins(_ relative: String) -> [String] {
            let root = home.appendingPathComponent(relative)
            let versions = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
            return versions.sorted { $0.compare($1, options: .numeric) == .orderedDescending }
                .map { root.appendingPathComponent($0 + "/bin").path }
        }
        var directories = ["/opt/homebrew/bin", "/usr/local/bin", home.path + "/.local/bin"]
        directories += versionBins(".nvm/versions/node")
        directories += versionBins(".local/share/mise/installs/node")
        directories += [home.path + "/.local/share/mise/shims", home.path + "/.local/share/mise/bin",
                        home.path + "/.volta/bin",
                        "/Applications/Docker.app/Contents/Resources/bin",
                        "/Applications/OrbStack.app/Contents/MacOS/xbin",
                        "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        let inherited = path.split(separator: ":").filter { $0.hasPrefix("/") }.map(String.init)
        directories.insert(contentsOf: inherited, at: 0)
        var seen = Set<String>()
        return directories.filter { seen.insert($0).inserted && FileManager.default.fileExists(atPath: $0) }
    }

    // Inspect the installed CLI's usage declaration without executing it during a scan.
    static func supportsNpxRemoval(_ npm: URL) -> Bool {
        let root = npm.resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent()
        let source = root.appendingPathComponent("lib/commands/cache.js")
        guard let text = try? String(contentsOf: source, encoding: .utf8) else { return false }
        return text.contains("npx rm")
    }

    func executable(in directories: [String] = Self.searchDirectories()) -> URL? {
        for directory in directories {
            let url = URL(fileURLWithPath: directory).appendingPathComponent(tool)
            if FileManager.default.isExecutableFile(atPath: url.path),
               (try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true {
                return self != .npx || Self.supportsNpxRemoval(url) ? url : nil
            }
        }
        return nil
    }

    func environment(for url: URL, executable: URL? = nil) -> [String: String] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var directories = Self.searchDirectories()
        if let executable { directories.insert(executable.deletingLastPathComponent().path, at: 0) }
        var env = ["HOME": home, "PATH": directories.joined(separator: ":")]
        switch self {
        case .uv, .uvPrune: env["UV_CACHE_DIR"] = url.path
        case .npm, .npx: env["npm_config_cache"] = url.deletingLastPathComponent().path
        case .brew:
            env["HOMEBREW_CACHE"] = url.path
            env["HOMEBREW_NO_AUTOREMOVE"] = "1"
        // Ignore any active remote Docker context.
        case .docker: env["DOCKER_HOST"] = "unix://\(home)/.docker/run/docker.sock"
        case .orbStack: env["DOCKER_HOST"] = "unix://\(home)/.orbstack/run/docker.sock"
        }
        return env
    }
}

nonisolated struct CacheCleanupExecutor: Sendable {
    enum Result: Equatable, Sendable {
        case completed(gain: Int64?)
        case unavailable, failed, cancelled, timedOut
        /// Other processes are using the cache, so the tool would only wait for them.
        case inUse
    }

    var resolve: @Sendable (CacheCleanup) -> URL? = { $0.executable() }
    var freeBytes: @Sendable (URL) -> Int64? = { volumeFreeBytes(at: $0) }
    var run: @Sendable (URL, [String], [String: String], Duration?) async throws -> Int32 = {
        try await runProcess($0, $1, $2, timeout: $3)
    }
    var isCacheLocked: @Sendable (CacheCleanup, URL) -> Bool = { $0.isCacheLocked(at: $1) }

    enum ProcessError: Error { case timeout }

    static func volumeFreeBytes(at url: URL) -> Int64? {
        let attributes = try? FileManager.default.attributesOfFileSystem(forPath: url.path)
        return (attributes?[.systemFreeSize] as? NSNumber)?.int64Value
    }

    static func runProcess(
        _ executable: URL, _ arguments: [String], _ environment: [String: String],
        timeout: Duration?
    ) async throws -> Int32 {
        try Task.checkCancellation()
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        process.currentDirectoryURL = URL(fileURLWithPath: "/")
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        let deadline = timeout.map { ContinuousClock.now + $0 }
        do {
            while process.isRunning {
                if let deadline, ContinuousClock.now >= deadline { throw ProcessError.timeout }
                try await Task.sleep(for: .milliseconds(100))
            }
        } catch {
            if process.isRunning {
                process.terminate()
                // The caller may already be cancelled. Give SIGTERM a short grace period.
                for _ in 0..<10 where process.isRunning { usleep(50_000) }
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                process.waitUntilExit()
            }
            throw error
        }
        return process.terminationStatus
    }

    /// Runs `command`, one of the item's cleanup commands; its main one by default.
    func execute(_ item: CleanItem, command: CacheCleanup? = nil) async -> Result {
        let liveURL = URL(fileURLWithPath: item.url.path)
        guard let command = command ?? item.cleanupCommand, item.cleanupCommands.contains(command), let executable = resolve(command),
              TrashSafetyPolicy.blockReason(for: liveURL.resolvingSymlinksInPath()) == nil,
              (try? liveURL.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == false
        else { return .unavailable }
        guard !isCacheLocked(command, liveURL) else { return .inUse }
        // The tool may remove the entire cache directory. Measure its parent on the same volume.
        let parent = item.url.deletingLastPathComponent()
        let before = freeBytes(parent)
        let status: Int32
        do {
            try Task.checkCancellation()
            status = try await run(executable, command.arguments, command.environment(for: item.url, executable: executable), command.timeout)
        } catch is CancellationError {
            return .cancelled
        } catch ProcessError.timeout {
            return .timedOut
        } catch {
            return .failed
        }
        let after = freeBytes(parent)
        guard status == 0 else { return .failed }
        guard let before, let after else { return .completed(gain: nil) }
        return .completed(gain: max(0, after - before))
    }
}
