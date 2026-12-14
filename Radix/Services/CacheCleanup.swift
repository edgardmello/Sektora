import Foundation

/// Only fixed argument lists are executable. Never pass a scanned name to a shell.
nonisolated enum CacheCleanup: Sendable, Equatable {
    case uv, npm, npx, brew, docker, orbStack

    var tool: String {
        switch self {
        case .uv: "uv"
        case .npm, .npx: "npm"
        case .brew: "brew"
        case .docker, .orbStack: "docker"
        }
    }

    var arguments: [String] {
        switch self {
        case .uv: ["cache", "prune"]
        case .npm: ["cache", "clean", "--force"]
        case .npx: ["cache", "npx", "rm", "--force"]
        case .brew: ["cleanup", "--prune=all"]
        case .docker, .orbStack: ["builder", "prune", "--force"]
        }
    }

    var display: String { ([tool] + arguments).joined(separator: " ") }

    private static let directories = [
        "/opt/homebrew/bin", "/usr/local/bin",
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin").path,
        "/Applications/Docker.app/Contents/Resources/bin",
        "/Applications/OrbStack.app/Contents/MacOS/xbin",
        "/usr/bin", "/bin", "/usr/sbin", "/sbin"
    ]

    func executable(in directories: [String] = Self.directories) -> URL? {
        for directory in directories {
            let url = URL(fileURLWithPath: directory).appendingPathComponent(tool)
            if FileManager.default.isExecutableFile(atPath: url.path),
               (try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true {
                return url
            }
        }
        return nil
    }

    func environment(for url: URL) -> [String: String] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var env = ["HOME": home, "PATH": Self.directories.joined(separator: ":")]
        switch self {
        case .uv: env["UV_CACHE_DIR"] = url.path
        case .npm, .npx: env["npm_config_cache"] = url.deletingLastPathComponent().path
        case .brew: env["HOMEBREW_CACHE"] = url.path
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
        case unavailable, failed
    }

    var resolve: @Sendable (CacheCleanup) -> URL? = { $0.executable() }
    var freeBytes: @Sendable (URL) -> Int64? = { url in
        let attributes = try? FileManager.default.attributesOfFileSystem(forPath: url.path)
        return (attributes?[.systemFreeSize] as? NSNumber)?.int64Value
    }
    var run: @Sendable (URL, [String], [String: String]) throws -> Int32 = { executable, arguments, environment in
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        process.currentDirectoryURL = URL(fileURLWithPath: "/")
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }

    func execute(_ item: CleanItem) -> Result {
        let liveURL = URL(fileURLWithPath: item.url.path)
        guard let command = item.cleanupCommand, let executable = resolve(command),
              TrashSafetyPolicy.blockReason(for: liveURL.resolvingSymlinksInPath()) == nil,
              (try? liveURL.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == false
        else { return .unavailable }
        // The tool may remove the entire cache directory. Measure its parent on the same volume.
        let parent = item.url.deletingLastPathComponent()
        let before = freeBytes(parent)
        let status = try? run(executable, command.arguments, command.environment(for: item.url))
        let after = freeBytes(parent)
        guard status == 0 else { return .failed }
        guard let before, let after else { return .completed(gain: nil) }
        return .completed(gain: max(0, after - before))
    }
}
