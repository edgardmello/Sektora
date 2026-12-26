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
        guard let lock = CleanupPreview.safePath(cache.appendingPathComponent(".lock")) else { return true }
        let descriptor = open(lock, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { return true }
        defer { close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0, status.st_mode & S_IFMT == S_IFREG,
              status.st_nlink == 1 else { return true }
        return flock(descriptor, LOCK_EX | LOCK_NB) != 0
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
        guard let data = ArtifactContents.readFile(source), let text = String(data: data, encoding: .utf8) else { return false }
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

    func environment(
        for url: URL, home homeURL: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> [String: String] {
        let home = homeURL.path
        var env = ["HOME": home, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        switch self {
        case .uv, .uvPrune:
            env["UV_CACHE_DIR"] = url.path
            env["UV_NO_CONFIG"] = "1"
            env["UV_LOCK_TIMEOUT"] = "1"
        case .npm, .npx:
            env["HOME"] = "/var/empty"
            env["npm_config_cache"] = url.deletingLastPathComponent().path
            env["npm_config_userconfig"] = "/dev/null"
            env["npm_config_globalconfig"] = "/var/empty/global-npmrc"
            env["npm_config_logs_max"] = "0"
            env["npm_config_logs_dir"] = "/var/empty"
            env["npm_config_ignore_scripts"] = "true"
            env["npm_config_offline"] = "true"
            env["npm_config_update_notifier"] = "false"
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

    // Do not even select a shell shim from the parent process' PATH.
    var resolve: @Sendable (CacheCleanup) -> URL? = {
        $0.executable(in: ["/opt/homebrew/bin", "/usr/local/bin"])
    }
    var freeBytes: @Sendable (URL) -> Int64? = { volumeFreeBytes(at: $0) }
    var run: @Sendable (URL, [String], [String: String], Duration?) async throws -> Int32 = {
        try await runProcess($0, $1, $2, timeout: $3)
    }
    var isCacheLocked: @Sendable (CacheCleanup, URL) -> Bool = { $0.isCacheLocked(at: $1) }

    var home: URL = FileManager.default.homeDirectoryForCurrentUser
    var devRoots: @Sendable () -> [URL] = { CleanDevRootsStore().load() }
    var processes: @Sendable () -> [SystemProcessInfo] = SystemProcessList.allProcesses
    var prefixes = [URL(filePath: "/opt/homebrew"), URL(filePath: "/usr/local")]
    var volumeID: @Sendable (URL) -> String? = { volumeIdentifier($0) }
    var isIdle: @Sendable (URL) -> Bool = { CleanupPreview.isIdle($0) }
    var policy: TrashSafetyPolicy?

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
        process.currentDirectoryURL = URL(fileURLWithPath: environment["npm_config_cache"] == nil ? "/" : "/var/empty")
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
}
