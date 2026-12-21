import Foundation

/// Where browsers keep data they download or compute again by themselves. Never lists
/// history, cookies, passwords, extensions or site databases.
nonisolated enum BrowserCacheLocations {
    /// Folders under `~/Library/Caches` that belong to a browser.
    static let cacheFolders = [
        "Google/Chrome", "Google/Chrome Beta", "Google/Chrome Dev", "Google/Chrome Canary", "Google/Chrome for Testing",
        "com.google.Chrome", "com.apple.Safari", "Firefox", "Mozilla", "BraveSoftware", "com.brave.Browser",
        "company.thebrowser.Browser", "Arc", "com.microsoft.edgemac", "Microsoft Edge", "Microsoft Edge Beta",
        "Microsoft Edge Dev", "Microsoft Edge Canary", "Chromium", "Vivaldi", "com.vivaldi.Vivaldi",
        "com.operasoftware.Opera", "com.operasoftware.OperaGX", "Comet", "ai.perplexity.comet",
        "com.duckduckgo.macos.browser", "zen", "com.kagi.kagimacOS"
    ]

    private static let safariContainerCache = "Library/Containers/com.apple.Safari/Data/Library/Caches/com.apple.Safari"

    /// Chromium profile folders' parents under `~/Library/Application Support`.
    private static let chromiumRoots: [(name: String, path: String)] = [
        ("Google Chrome", "Google/Chrome"), ("Chrome Beta", "Google/Chrome Beta"),
        ("Chrome Dev", "Google/Chrome Dev"), ("Chrome Canary", "Google/Chrome Canary"),
        ("Brave", "BraveSoftware/Brave-Browser"), ("Microsoft Edge", "Microsoft Edge"),
        ("Edge Beta", "Microsoft Edge Beta"), ("Edge Dev", "Microsoft Edge Dev"),
        ("Edge Canary", "Microsoft Edge Canary"), ("Chromium", "Chromium"), ("Vivaldi", "Vivaldi"),
        ("Arc", "Arc/User Data"), ("Opera", "com.operasoftware.Opera"), ("Comet", "Comet")
    ]
    private static let sharedCaches = [
        "GrShaderCache", "ShaderCache", "GraphiteDawnCache", "component_crx_cache", "extensions_crx_cache"
    ]
    private static let profileCaches = [
        "Cache", "Code Cache", "GPUCache", "DawnCache", "DawnGraphiteCache", "DawnWebGPUCache", "Service Worker/CacheStorage"
    ]

    /// Existing or not, the folders that hold each Chromium browser's profiles.
    static func chromiumFolders(home: URL) -> [URL] {
        chromiumRoots.map { home.appendingPathComponent("Library/Application Support/" + $0.path) }
    }

    /// Every candidate with the name to list it under, whether or not it exists.
    static func candidates(home: URL) -> [(url: URL, name: String)] {
        let caches = home.appendingPathComponent("Library/Caches")
        var result = cacheFolders.map { path in
            let url = caches.appendingPathComponent(path)
            return (url: url, name: url.lastPathComponent)
        }
        result.append((home.appendingPathComponent(safariContainerCache), "Safari"))
        let support = home.appendingPathComponent("Library/Application Support")
        for browser in chromiumRoots {
            let root = support.appendingPathComponent(browser.path)
            result += sharedCaches.map { (root.appendingPathComponent($0), "\(browser.name) · \($0)") }
            let children = (try? FileManager.default.contentsOfDirectory(
                at: root, includingPropertiesForKeys: [.isSymbolicLinkKey], options: .skipsHiddenFiles
            )) ?? []
            // Opera keeps its only profile in the root itself.
            for profile in [root] + children where isProfile(profile) {
                let label = profile == root ? browser.name : "\(browser.name) · \(profile.lastPathComponent)"
                result += profileCaches.map { (profile.appendingPathComponent($0), "\(label) · \($0)") }
            }
        }
        return result
    }

    private static func isProfile(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == false
            && FileManager.default.fileExists(atPath: url.appendingPathComponent("Preferences").path)
    }

    private static let appNames: Set<String> = [
        "Google Chrome", "Google Chrome Beta", "Google Chrome Dev", "Google Chrome Canary", "Safari", "Firefox",
        "Brave Browser", "Arc", "Microsoft Edge", "Microsoft Edge Beta", "Microsoft Edge Dev", "Microsoft Edge Canary",
        "Chromium", "Vivaldi", "Opera", "Opera GX", "Comet", "DuckDuckGo", "Zen", "Orion"
    ]

    /// Names of the browsers among `processes`, ignoring their helper processes.
    static func running(in processes: [SystemProcessInfo]) -> [String] {
        let names = processes.compactMap { process -> String? in
            guard let bundle = process.executablePath.range(of: ".app/Contents/MacOS/") else { return nil }
            let name = process.executablePath[..<bundle.lowerBound].split(separator: "/").last.map(String.init)
            return name.flatMap { appNames.contains($0) ? $0 : nil }
        }
        return Set(names).sorted()
    }
}
