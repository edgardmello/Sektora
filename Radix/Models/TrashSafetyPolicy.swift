import Foundation
import os

nonisolated enum TrashSafetyBlockReason: Equatable, Sendable {
    case protectedRoot(path: String)

    nonisolated var path: String {
        switch self {
        case .protectedRoot(let path):
            return path
        }
    }
}

nonisolated struct TrashSafetyPolicy: Sendable {
    nonisolated struct FirmlinkEntry: Equatable, Sendable {
        let visiblePath: String
        let dataRelativePath: String

        nonisolated init(visiblePath: String, dataRelativePath: String) {
            self.visiblePath = visiblePath
            self.dataRelativePath = dataRelativePath
        }
    }

    private nonisolated static let staticProtectedRootPaths = [
        "/",
        "/Applications",
        "/Library",
        "/System",
        "/System/Volumes",
        "/System/Volumes/Data",
        "/Users",
        "/Volumes",
        "/bin",
        "/dev",
        "/etc",
        "/private",
        "/sbin",
        "/tmp",
        "/usr",
        "/var"
    ]

    private nonisolated static let fallbackFirmlinkEntries = [
        FirmlinkEntry(visiblePath: "/AppleInternal", dataRelativePath: "AppleInternal"),
        FirmlinkEntry(visiblePath: "/Applications", dataRelativePath: "Applications"),
        FirmlinkEntry(visiblePath: "/Library", dataRelativePath: "Library"),
        FirmlinkEntry(visiblePath: "/System/Library/Caches", dataRelativePath: "System/Library/Caches"),
        FirmlinkEntry(visiblePath: "/System/Library/Assets", dataRelativePath: "System/Library/Assets"),
        FirmlinkEntry(visiblePath: "/System/Library/PreinstalledAssets", dataRelativePath: "System/Library/PreinstalledAssets"),
        FirmlinkEntry(visiblePath: "/System/Library/AssetsV2", dataRelativePath: "System/Library/AssetsV2"),
        FirmlinkEntry(visiblePath: "/System/Library/PreinstalledAssetsV2", dataRelativePath: "System/Library/PreinstalledAssetsV2"),
        FirmlinkEntry(visiblePath: "/System/Library/CoreServices/CoreTypes.bundle/Contents/Library", dataRelativePath: "System/Library/CoreServices/CoreTypes.bundle/Contents/Library"),
        FirmlinkEntry(visiblePath: "/System/Library/Speech", dataRelativePath: "System/Library/Speech"),
        FirmlinkEntry(visiblePath: "/Users", dataRelativePath: "Users"),
        FirmlinkEntry(visiblePath: "/Volumes", dataRelativePath: "Volumes"),
        FirmlinkEntry(visiblePath: "/cores", dataRelativePath: "cores"),
        FirmlinkEntry(visiblePath: "/opt", dataRelativePath: "opt"),
        FirmlinkEntry(visiblePath: "/pkg", dataRelativePath: "pkg"),
        FirmlinkEntry(visiblePath: "/private", dataRelativePath: "private"),
        FirmlinkEntry(visiblePath: "/usr/local", dataRelativePath: "usr/local"),
        FirmlinkEntry(visiblePath: "/usr/libexec/cups", dataRelativePath: "usr/libexec/cups"),
        FirmlinkEntry(visiblePath: "/usr/share/snmp", dataRelativePath: "usr/share/snmp")
    ]

    private nonisolated static let defaultFirmlinkFileURL = URL(fileURLWithPath: "/usr/share/firmlinks")
    private nonisolated static let defaultFirmlinkEntries = entriesFromFirmlinkFile(at: defaultFirmlinkFileURL)

    private nonisolated static let defaultFirmlinkRootPaths = Set(
        defaultFirmlinkEntries.map { standardizedPath(forPath: $0.visiblePath) }
    )
    private nonisolated static let firmlinkRootNames = Set(defaultFirmlinkEntries.map {
        URL(filePath: $0.visiblePath).lastPathComponent
    })
    private nonisolated static let startupVolumePathPairs = defaultFirmlinkEntries.compactMap { entry in
        dataVolumePath(forRelativePath: entry.dataRelativePath).map { (visible: entry.visiblePath, data: $0) }
    }

    private let protectedRootPaths: Set<String>
    private let modelPaths: Set<String>

    // The synchronous UI policy consumes only an in-memory copy. Mutation
    // workers read the current settings and resolve aliases before acting.
    private static let additionalModelRoots = OSAllocatedUnfairLock(initialState: [URL]())
    private static let launchRoots = OSAllocatedUnfairLock(initialState: (expires: ContinuousClock.now, urls: [URL]()))

    private static var isolated: Bool {
        let process = ProcessInfo.processInfo
        #if DEBUG
        if process.environment["SEKTORA_FIXTURE"] == "1" { return true }
        #endif
        #if SWIFT_PACKAGE
        return true
        #else
        return process.arguments.first?.contains(".xctest/") == true || process.environment["XCTestConfigurationFilePath"] != nil
        #endif
    }

    private static func environmentRoots(_ environment: [String: String]) -> [URL] {
        AIUsageOverrides.overrideKeys.compactMap {
            AIUsageOverrides.directory(fromEnvironmentKey: $0, environment: environment)
        }
    }

    private static func modelLocations(home: URL) -> [URL] {
        guard !isolated, home == FileManager.default.homeDirectoryForCurrentUser else { return [] }
        return UserDefaultsAIUsageCustomPathsStore().load()
            + environmentRoots(ProcessInfo.processInfo.environment)
            + additionalModelRoots.withLock { $0 }
    }

    /// Called once per batch on the mutation worker. Keep both process and
    /// GUI overrides when they differ. Avoid subprocesses per file in a pile.
    static func liveForMutation(
        homeDirectory home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> TrashSafetyPolicy {
        let currentHome = home == FileManager.default.homeDirectoryForCurrentUser
        if currentHome && isolated { return TrashSafetyPolicy(homeDirectory: home, protectedLocations: []) }
        var roots: [URL] = []
        if currentHome {
            roots = UserDefaultsAIUsageCustomPathsStore().load() + environmentRoots(ProcessInfo.processInfo.environment)
            let cached = launchRoots.withLock { $0 }
            if cached.expires > ContinuousClock.now {
                roots += cached.urls
            } else {
                let urls = environmentRoots(AIUsageOverrides.liveEnvironment())
                launchRoots.withLock { $0 = (ContinuousClock.now + .seconds(2), urls) }
                roots += urls
            }
        }
        if let configured = AIUsageConfigOverrides.modelsDirectory(toolID: "lmstudio", home: home) {
            roots.append(configured)
        }
        let protected = includingResolvedAliases(roots)
        if currentHome { additionalModelRoots.withLock { $0 = protected } }
        return TrashSafetyPolicy(homeDirectory: home, protectedLocations: protected)
    }

    /// Resolve only to deny access to another name for a protected item.
    /// Resolved paths never become additional scan or mutation targets.
    static func includingResolvedAliases(_ roots: [URL]) -> [URL] {
        let unique = Set(roots)
        return Array(unique.union(unique.map { $0.resolvingSymlinksInPath() }))
    }

    func overlapsModels(_ url: URL) -> Bool {
        guard !modelPaths.isEmpty else { return false }
        let path = CleanupSafety.canonical(url)
        return modelPaths.contains { $0 == "/" || path == $0 || path.hasPrefix($0 + "/") || $0.hasPrefix(path + "/") }
    }

    nonisolated init(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        mountedVolumeURLs: [URL]? = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: nil,
            options: []
        ),
        firmlinkFileURL: URL = TrashSafetyPolicy.defaultFirmlinkFileURL,
        protectedLocations: [URL]? = nil
    ) {
        self.init(
            homeDirectory: homeDirectory,
            mountedVolumeURLs: mountedVolumeURLs,
            firmlinkEntries: firmlinkFileURL == Self.defaultFirmlinkFileURL
                ? Self.defaultFirmlinkEntries
                : Self.entriesFromFirmlinkFile(at: firmlinkFileURL),
            protectedLocations: protectedLocations
        )
    }

    nonisolated init(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        mountedVolumeURLs: [URL]? = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: nil,
            options: []
        ),
        firmlinkEntries: [FirmlinkEntry],
        protectedLocations: [URL]? = nil
    ) {
        var paths = Set(Self.staticProtectedRootPaths.map(Self.standardizedPath(forPath:)))

        let homePath = Self.standardizedPath(for: homeDirectory)
        paths.insert(homePath)
        if let dataHomePath = Self.dataVolumePath(forAbsolutePath: homePath) {
            paths.insert(dataHomePath)
        }

        for volumeURL in mountedVolumeURLs ?? [] {
            paths.insert(Self.standardizedPath(for: volumeURL))
        }

        for entry in firmlinkEntries {
            paths.insert(Self.standardizedPath(forPath: entry.visiblePath))
            if let dataPath = Self.dataVolumePath(forRelativePath: entry.dataRelativePath) {
                paths.insert(dataPath)
            }
        }

        modelPaths = Set((protectedLocations ?? Self.modelLocations(home: homeDirectory)).map(CleanupSafety.canonical))
        self.protectedRootPaths = paths
    }

    nonisolated static func live() -> TrashSafetyPolicy {
        TrashSafetyPolicy()
    }

    /// Whether `url` is an OS-declared boundary from the sealed startup volume
    /// into its writable Data volume. Bulk enumeration reports the sealed-side
    /// identity for these entries while opening them resolves to the Data-side
    /// identity, so scanners cannot compare those identities directly.
    nonisolated static func isStartupVolumeFirmlinkRoot(_ url: URL) -> Bool {
        defaultFirmlinkRootPaths.contains(standardizedPath(for: url))
    }

    /// Bulk enumeration already has the name. Most directories need no path normalization.
    nonisolated static func isStartupVolumeFirmlinkRoot(_ url: URL, named name: String) -> Bool {
        firmlinkRootNames.contains(name) && isStartupVolumeFirmlinkRoot(url)
    }

    nonisolated static func alternateStartupVolumePath(for path: String) -> String? {
        for (visible, data) in startupVolumePathPairs {
            if path == visible || path.hasPrefix(visible + "/") {
                return data + path.dropFirst(visible.count)
            }
            if path == data || path.hasPrefix(data + "/") {
                return visible + path.dropFirst(data.count)
            }
        }
        return nil
    }

    nonisolated static func blockReason(for url: URL) -> TrashSafetyBlockReason? {
        live().blockReason(for: url)
    }

    nonisolated func blocksSystemRoot(at url: URL) -> Bool {
        let path = Self.standardizedPath(for: url)
        return overlapsModels(url) || protectedRootPaths.contains(path) || protectedRootPaths.contains { $0.hasPrefix(path + "/") }
    }

    nonisolated func blockReason(for url: URL) -> TrashSafetyBlockReason? {
        let path = Self.standardizedPath(for: url)
        guard overlapsModels(url) || protectedRootPaths.contains(path) || CleanupSafety.blocksManual(url) else { return nil }
        return .protectedRoot(path: path)
    }

    nonisolated func blocksPermanentDeletion(at url: URL, isDirectory: Bool) -> Bool {
        let path = Self.standardizedPath(for: url)
        return overlapsModels(url) || protectedRootPaths.contains(path) || CleanupSafety.blocksManual(url) ||
            (isDirectory && protectedRootPaths.contains { $0.hasPrefix(path + "/") })
    }

    nonisolated static func parseFirmlinkEntries(_ contents: String) -> [FirmlinkEntry] {
        contents
            .split(whereSeparator: \.isNewline)
            .compactMap { line -> FirmlinkEntry? in
                let trimmedLine = line.trimmingCharacters(in: .whitespaces)
                guard !trimmedLine.isEmpty, !trimmedLine.hasPrefix("#") else { return nil }

                let parts = trimmedLine
                    .split(whereSeparator: { $0 == " " || $0 == "\t" })
                    .map(String.init)

                guard let visiblePath = parts.first else { return nil }
                let dataRelativePath = parts.dropFirst().first ?? String(visiblePath.drop { $0 == "/" })
                guard !dataRelativePath.isEmpty else { return nil }

                return FirmlinkEntry(
                    visiblePath: visiblePath,
                    dataRelativePath: dataRelativePath
                )
            }
    }

    private nonisolated static func entriesFromFirmlinkFile(at url: URL) -> [FirmlinkEntry] {
        guard let contents = try? String(contentsOf: url, encoding: .utf8) else {
            return fallbackFirmlinkEntries
        }

        let entries = parseFirmlinkEntries(contents)
        return entries.isEmpty ? fallbackFirmlinkEntries : entries
    }

    private nonisolated static func dataVolumePath(forAbsolutePath path: String) -> String? {
        dataVolumePath(forRelativePath: String(path.drop { $0 == "/" }))
    }

    private nonisolated static func dataVolumePath(forRelativePath path: String) -> String? {
        let trimmedPath = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !trimmedPath.isEmpty else { return nil }
        return standardizedPath(forPath: "/System/Volumes/Data/" + trimmedPath)
    }

    private nonisolated static func standardizedPath(for url: URL) -> String {
        url.standardizedFileURL.path
    }

    private nonisolated static func standardizedPath(forPath path: String) -> String {
        URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.path
    }
}
