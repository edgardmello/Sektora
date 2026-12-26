import Darwin
import Foundation

/// A capability for one action at one destination. Only a verified inventory can
/// issue it. The executable, its inputs and the destination are checked again
/// after confirmation. No router, version probe or package script runs on scan.
nonisolated struct NativeCachePreview: Equatable, Sendable {
    fileprivate(set) var command: CacheCleanup
    let target: URL
    let volume: String
    fileprivate let volumeID: String
    fileprivate let tree: CleanupPreview
    fileprivate let identity: CacheIdentity
    fileprivate let tool: NativeCacheTool
    fileprivate let environment: [String: String]
    var executable: URL { tool.executable }
    var arguments: [String] { tool.prefix + command.arguments }
    var destination: [String: String] {
        environment.filter { ["UV_CACHE_DIR", "npm_config_cache", "DOCKER_HOST", "HOMEBREW_CACHE"].contains($0.key) }
    }

    /// Builds the other, separately confirmed choice without rescanning the cache.
    func forCommand(_ requested: CacheCleanup) -> Self? {
        guard command == requested || ([.uv, .uvPrune].contains(command) && [.uv, .uvPrune].contains(requested))
        else { return nil }
        var result = self
        result.command = requested
        return result
    }
}

/// A second, constant-cost identity check closes the window opened by
/// probing activity, Git and the executable after the tree comparison.
nonisolated private struct CacheIdentity: Equatable, Sendable {
    let parent: FileIdentity
    let item: FileIdentity
    let changed: Date?

    init?(_ url: URL) {
        var p = stat(), s = stat()
        let flags = AT_SYMLINK_NOFOLLOW | AT_SYMLINK_NOFOLLOW_ANY
        guard let path = CleanupPreview.safePath(url),
              fstatat(AT_FDCWD, (path as NSString).deletingLastPathComponent, &p, flags) == 0,
              fstatat(AT_FDCWD, path, &s, flags) == 0, s.st_mode & S_IFMT == S_IFDIR, s.st_dev == p.st_dev
        else { return nil }
        parent = FileIdentity(fileSystemStatus: p)
        item = FileIdentity(fileSystemStatus: s)
        changed = FileIdentity.birthTime(from: s.st_ctimespec)
    }
}

/// Only native installations with known behavior. Never inspect a command by
/// launching the first entry in PATH. Leave ambiguous installations read-only.
nonisolated private struct NativeCacheTool: Equatable, Sendable {
    let executable: URL
    let prefix: [String]
    private let inputs: [Stamp]

    private struct Stamp: Equatable, Sendable {
        let identity: FileIdentity
        let changeSeconds: Int
        let changeNanos: Int

        init?(_ url: URL) {
            var status = stat()
            guard lstat(url.path, &status) == 0, status.st_mode & S_IFMT == S_IFREG,
                  [0, getuid()].contains(status.st_uid), status.st_mode & 0o022 == 0
            else { return nil }
            identity = FileIdentity(fileSystemStatus: status)
            changeSeconds = status.st_ctimespec.tv_sec
            changeNanos = status.st_ctimespec.tv_nsec
        }
    }

    init?(_ command: CacheCleanup, candidate: URL, prefixes: [URL]) {
        let binary = candidate.resolvingSymlinksInPath()
        let root = binary.deletingLastPathComponent().deletingLastPathComponent()
        switch command {
        case .uv, .uvPrune:
            // Keep this range in sync with the cache layout understood by UvCachePrune.
            guard root.lastPathComponent.wholeMatch(of: /0\.13\.[0-9]+(_[0-9]+)?/) != nil,
                  prefixes.contains(where: {
                      $0.appendingPathComponent("Cellar/uv/\(root.lastPathComponent)/bin/uv").path == binary.path
                  }),
                  Self.isNative(binary),
                  let stamp = Stamp(binary),
                  let receipt = Stamp(root.appendingPathComponent("INSTALL_RECEIPT.json"))
            else { return nil }
            executable = binary
            prefix = []
            inputs = [stamp, receipt]
        case .npm, .npx:
            // Pin Node itself and pass the resolved npm entry point as argv[1].
            // A PATH shim or arbitrary JS file is not an npm installation.
            guard let base = prefixes.first(where: { binary.path.hasPrefix($0.path + "/") }) else { return nil }
            let node = base.appendingPathComponent("bin/node").resolvingSymlinksInPath()
            let install = node.deletingLastPathComponent().deletingLastPathComponent()
            let package = root.appendingPathComponent("package.json")
            let source = root.appendingPathComponent("lib/commands/cache.js")
            let config = root.appendingPathComponent("node_modules/@npmcli/config/lib/definitions/definitions.js")
            let files = [node, install.appendingPathComponent("INSTALL_RECEIPT.json"), binary, package, source, config]
            let stamps = files.compactMap(Stamp.init)
            guard node.path == install.appendingPathComponent("bin/node").path,
                  install.deletingLastPathComponent().path == base.appendingPathComponent("Cellar/node").path,
                  install.lastPathComponent.wholeMatch(of: /(22|24|25|26)\.[0-9]+\.[0-9]+(_[0-9]+)?/) != nil,
                  [base, install, install.appendingPathComponent("libexec")].contains(where: {
                      $0.appendingPathComponent("lib/node_modules/npm/bin/npm-cli.js").path == binary.path
                  }), stamps.count == files.count, Self.isNative(node),
                  let manifest = Self.json(package), manifest["name"] as? String == "npm",
                  let version = manifest["version"] as? String,
                  version.wholeMatch(of: /11\.[0-9]+\.[0-9]+/) != nil,
                  let entry = Self.source(binary)?.trimmingCharacters(in: .newlines),
                  entry == "#!/usr/bin/env node\nrequire('../lib/cli.js')(process)",
                  let commands = Self.source(source), let mapping = Self.source(config)
            else { return nil }
            if command == .npx {
                guard commands.contains("npx rm"), commands.contains("fs.rm(npxCache,"),
                      mapping.contains("flatOptions.npxCache = join(obj.cache, '_npx')") else { return nil }
            } else {
                guard commands.contains("this.npm.flatOptions.cache"), commands.contains("fs.rm(cachePath,"),
                      mapping.contains("flatOptions.cache = join(obj.cache, '_cacache')") else { return nil }
            }
            executable = node
            prefix = [binary.path]
            inputs = stamps
        case .brew, .docker, .orbStack:
            // A VM path does not identify a builder, and brew cleanup reaches
            // installed formulae outside the selected cache. No generic fallback.
            return nil
        }
    }

    private static func isNative(_ file: URL) -> Bool {
        FileManager.default.isExecutableFile(atPath: file.path) &&
            ArtifactContents.readFile(file, limit: 4, prefix: true) == Data([0xcf, 0xfa, 0xed, 0xfe])
    }

    private static func source(_ url: URL) -> String? {
        ArtifactContents.readFile(url).flatMap { String(data: $0, encoding: .utf8) }
    }

    private static func json(_ url: URL) -> [String: Any]? {
        guard let data = ArtifactContents.readFile(url) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    static func recognizesNodeCache(_ root: URL, command: CacheCleanup) -> Bool {
        // npm expands environment references in configuration path values.
        guard !root.path.contains("$"), !root.path.contains("\n"), !root.path.contains("\r"),
              ArtifactContents.isDirectory(root),
              let entries = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil),
              !entries.isEmpty else { return false }
        if command == .npm {
            guard entries.contains(where: { $0.lastPathComponent == "content-v2" }) else { return false }
            return entries.allSatisfy { child in
                switch child.lastPathComponent {
                case "content-v2", "index-v5": return ArtifactContents.isDirectory(child)
                case "tmp":
                    return ArtifactContents.isDirectory(child)
                        && (try? FileManager.default.contentsOfDirectory(atPath: child.path))?.isEmpty == true
                case "_lastverified": return Stamp(child) != nil
                default: return false
                }
            }
        }
        return entries.allSatisfy { entry in
            guard !Task.isCancelled, entry.lastPathComponent.wholeMatch(of: /[a-f0-9]{16}/) != nil,
                  ArtifactContents.isDirectory(entry),
                  let names = try? FileManager.default.contentsOfDirectory(atPath: entry.path),
                  Set(names) == ["package.json", "package-lock.json", "node_modules"],
                  ArtifactContents.isDirectory(entry.appendingPathComponent("node_modules")),
                  Stamp(entry.appendingPathComponent("package-lock.json")) != nil,
                  let manifest = json(entry.appendingPathComponent("package.json")),
                  let npx = manifest["_npx"] as? [String: Any],
                  let packages = npx["packages"] as? [String], !packages.isEmpty
            else { return false }
            return true
        }
    }
}

extension CacheCleanupExecutor {
    nonisolated static func volumeIdentifier(_ url: URL) -> String? {
        guard let values = try? URL(filePath: url.path).resourceValues(forKeys: [
            .volumeUUIDStringKey, .volumeIsLocalKey, .volumeIsReadOnlyKey
        ]), values.volumeIsLocal == true, values.volumeIsReadOnly == false else { return nil }
        return values.volumeUUIDString
    }

    nonisolated func preview(_ item: CleanItem, command: CacheCleanup) -> NativeCachePreview? {
        let target = item.url
        guard let identity = CacheIdentity(target), let tool = validatedTool(item, command: command),
              let id = volumeID(target), volumeID(target.deletingLastPathComponent()) == id,
              let name = try? target.resourceValues(forKeys: [.volumeNameKey]).volumeName,
              !isCacheLocked(command, target), isIdle(target), noActiveProcess(command, target),
              let tree = CleanupPreview.nativeCache(target, command: command, volumeID: volumeID),
              CacheIdentity(target) == identity
        else { return nil }
        let env = command.environment(for: target, home: home)
        return NativeCachePreview(command: command, target: target, volume: name, volumeID: id,
                                  tree: tree, identity: identity, tool: tool, environment: env)
    }

    private nonisolated func validatedTool(_ item: CleanItem, command: CacheCleanup) -> NativeCacheTool? {
        guard !Task.isCancelled, item.category == .packageCaches, item.decision == .native,
              item.cleanupCommands.contains(command),
              !(policy ?? TrashSafetyPolicy.liveForMutation(homeDirectory: home)).blocksSystemRoot(at: item.url),
              let path = ArtifactGitProbe.verifiedPath(item.url),
              ManagedCacheLocations.targets(home: home, roots: devRoots()).contains(where: {
                  $0.command == item.cleanupCommand && CleanupPreview.safePath($0.url) == path
              }),
              !BuildArtifactScanner.hasRepositoryAncestor(item.url), let resolved = resolve(command)
        else { return nil }
        switch command {
        case .uv, .uvPrune:
            guard UvCachePrune.isRecognizedCache(item.url) else { return nil }
        case .npm, .npx:
            guard NativeCacheTool.recognizesNodeCache(item.url, command: command) else { return nil }
        case .brew, .docker, .orbStack:
            return nil
        }
        return NativeCacheTool(command, candidate: resolved, prefixes: prefixes)
    }

    private nonisolated func noActiveProcess(_ command: CacheCleanup, _ target: URL) -> Bool {
        let list = processes()
        guard !list.isEmpty else { return false }
        let prefix = CleanupSafety.canonical(target) + "/"
        return !list.contains { process in
            if command == .npm || command == .npx {
                let name = process.name.lowercased()
                if name == "npm" || name.hasPrefix("npm ") || name == "npx" { return true }
            }
            guard !process.executablePath.isEmpty else { return false }
            let url = URL(filePath: process.executablePath, directoryHint: .notDirectory)
            return CleanupSafety.canonical(url).hasPrefix(prefix)
        }
    }

    nonisolated func execute(
        _ item: CleanItem, command: CacheCleanup? = nil, preview: NativeCachePreview? = nil,
        isReadOnly: @Sendable () async -> Bool = { false }
    ) async -> Result {
        if Task.isCancelled { return .cancelled }
        guard let preview, let command = command ?? item.cleanupCommand,
              command == preview.command, item.url == preview.target, !(await isReadOnly())
        else { return .unavailable }
        let parent = item.url.deletingLastPathComponent()
        guard ArtifactGitProbe.verifiedPath(item.url) != nil, volumeID(item.url) == preview.volumeID,
              volumeID(parent) == preview.volumeID
        else { return .unavailable }
        guard !isCacheLocked(command, item.url), isIdle(item.url)
        else { return Task.isCancelled ? .cancelled : .inUse }
        let before = freeBytes(parent)
        guard preview.tree.validate(item.url, isIdle: { _ in true }, volumeID: volumeID),
              volumeID(item.url) == preview.volumeID, validatedTool(item, command: command) == preview.tool
        else { return Task.isCancelled ? .cancelled : .unavailable }
        guard noActiveProcess(command, item.url), !isCacheLocked(command, item.url) else { return .inUse }
        guard !(await isReadOnly()), volumeID(item.url) == preview.volumeID,
              CacheIdentity(item.url) == preview.identity else { return .unavailable }
        do {
            try Task.checkCancellation()
            let status = try await run(preview.executable, preview.arguments, preview.environment, command.timeout)
            guard status == 0 else { return .failed }
        } catch is CancellationError {
            return .cancelled
        } catch ProcessError.timeout {
            return .timedOut
        } catch {
            return .failed
        }
        guard volumeID(parent) == preview.volumeID, let before, let after = freeBytes(parent)
        else { return .completed(gain: nil) }
        return .completed(gain: after - before)
    }
}
