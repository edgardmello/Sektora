import Foundation

/// Normalizes a Git remote URL into a stable family key so that copies with
/// different folder names, aliases, protocols or embedded credentials still
/// group together. Credentials are stripped and never returned. A remote that
/// cannot be normalized (empty, or a bare local path) yields `nil`, which the
/// grouping treats as "no shared remote" rather than merging unrelated repos.
nonisolated enum GitRemoteNormalizer {
    /// Host aliases that denote the same service.
    private static let hostAliases: [String: String] = [
        "www.github.com": "github.com",
        "ssh.github.com": "github.com",
        "www.gitlab.com": "gitlab.com",
        "www.bitbucket.org": "bitbucket.org",
    ]

    nonisolated static func normalize(_ raw: String?) -> String? {
        guard var text = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
            return nil
        }

        // SCP-style shorthand: [user@]host:owner/repo  →  host/owner/repo
        if !text.contains("://"), let scp = scpForm(text) {
            text = scp
        }

        // Strip any scheme.
        for scheme in ["git+ssh://", "ssh://", "https://", "http://", "git://"] {
            if text.hasPrefix(scheme) {
                text = String(text.dropFirst(scheme.count))
                break
            }
        }

        // Strip credentials (user:password@ or user@) preceding the host.
        if let at = text.firstIndex(of: "@") {
            let before = text[text.startIndex..<at]
            if !before.contains("/") {
                text = String(text[text.index(after: at)...])
            }
        }

        // A bare local path is not a shared remote family.
        if text.hasPrefix("/") || text.hasPrefix("~") || text.hasPrefix("file://") {
            return nil
        }

        // Split host from path; drop an explicit port on the host.
        guard let slash = text.firstIndex(of: "/") else { return nil }
        var host = String(text[text.startIndex..<slash]).lowercased()
        var path = String(text[text.index(after: slash)...])
        if let colon = host.firstIndex(of: ":") {
            host = String(host[host.startIndex..<colon])
        }
        host = hostAliases[host] ?? host

        // Trim trailing slashes and a trailing `.git`.
        while path.hasSuffix("/") { path.removeLast() }
        if path.hasSuffix(".git") { path = String(path.dropLast(4)) }
        path = path.lowercased()

        guard !host.isEmpty, !path.isEmpty, path.contains("/") else { return nil }
        return "\(host)/\(path)"
    }

    /// Detects `[user@]host:path` (no scheme, colon before the first slash).
    private nonisolated static func scpForm(_ text: String) -> String? {
        guard let colon = text.firstIndex(of: ":") else { return nil }
        let head = text[text.startIndex..<colon]
        // The host part must not already contain a slash (that would be a URL path).
        guard !head.contains("/"), !head.isEmpty else { return nil }
        let tail = text[text.index(after: colon)...]
        guard !tail.isEmpty else { return nil }
        let host = head.contains("@") ? String(head[head.index(after: head.firstIndex(of: "@")!)...]) : String(head)
        return "\(host)/\(tail)"
    }
}
