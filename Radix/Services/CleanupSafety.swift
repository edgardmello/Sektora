import Foundation

/// A category or a displayed byte count cannot grant permission. The scan
/// supplies evidence for narrowly scoped exceptions to the manual path rules.
nonisolated enum CleanupDecision: Equatable, Sendable {
    case protectedData, unknown, review, trash, native, permanent

    var canTrash: Bool { self == .review || self == .trash }
    var canBulkSelect: Bool { self == .trash }
}

nonisolated enum CleanupSafety {
    private static let reserved: Set<String> = [
        ".cache", ".npm", ".hermes", ".gemini", ".codex", ".claude", ".ollama", ".lmstudio",
        ".msty", ".cursor", ".docker", ".orbstack", ".git", ".ssh", ".aws", ".gnupg",
        "orca-caches", "orca-local-fallback", "vm_bundles", "claude-code-vm", "chat-scratch",
        "macos install data", ".adobetemp", ".trash", ".trashes", "sourcepackages", "checkouts",
        "repositories", "codex-runtimes", "casa3d-barra", "models", "sessions", "memories",
        "attachments", "credentials", "credentials.json", "auth.json", "tokens.json", "id_rsa", "id_ed25519", ".netrc", ".npmrc", ".env", "config.json",
        "data.img.raw", "docker.raw", "docker.qcow2", "sessiondata.img", "rootfs.img"
    ]
    private static let storage: Set<String> = [
        "db", "db-wal", "db-shm", "sqlite3-wal", "sqlite3-shm", "sqlite", "sqlite3", "sqlite-wal", "sqlite-shm", "gguf", "safetensors", "vmdk",
        "qcow2", "vdi", "keychain-db", "pem", "p12"
    ]
    private static let protectedPaths = [
        "/library/caches/", "/library/application support/", "/library/containers/com.docker.docker/",
        "/library/group containers/huaq24hbr6.dev.orbstack/", "/library/developer/xcode/",
        "/library/pnpm/", "/library/mail/", "/orca/",
        "/.bun/install/cache/", "/.cargo/registry/", "/.yarn/berry/", "/.m2/repository/", "/go/pkg/mod/"
    ]

    static func canonical(_ url: URL) -> String {
        var path = url.standardizedFileURL.path.lowercased()
        let prefix = "/system/volumes/data"
        if path.hasPrefix(prefix + "/") { path.removeFirst(prefix.count) }
        if path.hasPrefix("/var/") || path.hasPrefix("/tmp/") { path = "/private" + path }
        return path
    }

    static func reservedName(_ name: String) -> Bool {
        reserved.contains(name) || name.hasSuffix(".app") || name.hasSuffix(".xcarchive")
    }

    /// Check each entry during traversal, without disqualifying a specifically
    /// authorized subtree just because its parent is mixed.
    static func protectedContent(_ url: URL) -> Bool {
        let name = url.lastPathComponent.lowercased()
        return reservedName(name) || storage.contains(url.pathExtension.lowercased())
            || BuildArtifactScanner.isArtifactDirectoryName(name)
            || name == "application support" || name == "com.docker.docker"
            || name == "huaq24hbr6.dev.orbstack" || name == "orca"
            || (name == "caches" && url.deletingLastPathComponent().lastPathComponent.lowercased() == "library")
    }

    /// Orca developer roots can be inspected for isolated build artifacts, but
    /// a custom root never turns application state into developer output.
    static func blocksProject(_ url: URL) -> Bool {
        guard url.isFileURL, !url.pathComponents.contains("..") else { return true }
        let path = canonical(url) + "/"
        return protectedPaths.contains { !$0.hasPrefix("/orca/") && path.contains($0) }
            || path.split(separator: "/").contains { reservedName(String($0)) }
    }

    private static let tempPath = canonical(FileManager.default.temporaryDirectory)

    static func blocksManual(_ url: URL) -> Bool {
        guard url.isFileURL, !url.pathComponents.contains("..") else { return true }
        let path = canonical(url)
        if ["/private/tmp", "/private/var", "/private/var/tmp", "/private/var/folders"].contains(path)
            || path.hasSuffix("/library") || path.hasSuffix("/library/containers")
            || path.hasSuffix("/library/group containers") || path.hasSuffix("/orca")
            || path.hasSuffix("/library/developer") || path.hasSuffix("/t") && path.contains("/var/folders/")
            || path == tempPath { return true }
        let directory = path + "/"
        if protectedPaths.contains(where: directory.contains) { return true }
        // Users may manually uninstall an app. Its internals are never cleanup targets.
        if !path.hasSuffix(".app") && protectedContent(url) { return true }
        return path.split(separator: "/").dropLast().contains {
            let name = String($0)
            return reservedName(name) || BuildArtifactScanner.isArtifactDirectoryName(name)
        }
    }

    static func decision(for item: CleanItem) -> CleanupDecision {
        switch item.category {
        case .trackedBuildOutput: return .protectedData
        case .dependencies, .buildArtifacts:
            guard item.projectRoot != nil, item.artifactBlock == nil else { return .unknown }
            return item.category == .dependencies || item.artifactReviewOnly ? .review : .trash
        case .browserCaches:
            return item.url.path.contains("/Library/Application Support/") ? .review : .trash
        case .dockerData: return .protectedData
        case .packageCaches: return item.cleanupCommand == nil ? .unknown : .native
        case .browserCodeSignClones: return item.codeSignBlock == nil ? .permanent : .protectedData
        case .trash: return .permanent
        case .localSnapshots: return .protectedData
        case .userCaches, .xdgCaches, .xcodeDerivedData, .systemLogs: return .unknown
        case .iosBackups, .mailAttachments, .appLeftovers, .xcodeArchives: return .protectedData
        case .oldDownloads, .duplicateDownloads, .largeOldFiles, .duplicateFiles:
            return item.protectedPersonalPath ? .protectedData : .review
        }
    }
}
