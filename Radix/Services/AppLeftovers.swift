import AppKit
import Foundation

/// Finds data in `~/Library` named after the bundle identifier of an app that is no
/// longer installed. Prefers missing a leftover over listing data still in use: only
/// reverse-DNS names count, any installed app of the same vendor keeps the folder, and
/// recently changed data is kept because a command-line tool or agent may own it.
nonisolated struct AppLeftovers: Sendable {
    static let minimumAge: TimeInterval = 30 * 24 * 60 * 60

    /// Caches and logs have their own categories; preferences are too small to matter.
    /// Group containers are left out: their names need not match any app's identifier.
    static let folders = [
        "Application Support", "Containers", "WebKit", "HTTPStorages", "Saved Application State"
    ]

    /// Lowercased identifiers of the installed apps.
    let installedIDs: Set<String>
    private let installedVendors: Set<String>
    private let isRegistered: @Sendable (String) -> Bool

    init(installedIDs: Set<String>, isRegistered: @escaping @Sendable (String) -> Bool = { _ in false }) {
        self.installedIDs = Set(installedIDs.map { $0.lowercased() })
        self.installedVendors = Set(installedIDs.compactMap(Self.vendor))
        self.isRegistered = isRegistered
    }

    /// The apps in the usual folders of every mounted disk, plus any app Launch Services
    /// knows elsewhere. Nil when no app could be read: everything would look uninstalled.
    static func live(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> AppLeftovers? {
        let volumes = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: .skipHiddenVolumes) ?? []
        let roots = ["/Applications", "/System/Applications", "/Library/Application Support"].map { URL(fileURLWithPath: $0) }
            + [home.appendingPathComponent("Applications")]
            + volumes.map { $0.appendingPathComponent("Applications") }
        var ids: Set<String> = []
        for root in roots { collectIDs(in: root, depth: 3, into: &ids) }
        guard !ids.isEmpty else { return nil }
        return AppLeftovers(installedIDs: ids) { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) != nil }
    }

    /// The bundle identifier `name` stands for when its app is gone, otherwise nil.
    func uninstalledID(forFolderNamed name: String) -> String? {
        guard let id = Self.bundleID(from: name) else { return nil }
        let lowered = id.lowercased()
        // "is.workflow" is Apple's Shortcuts.
        guard !lowered.contains("com.apple."), !lowered.hasPrefix("is.workflow."), !lowered.hasPrefix("com.edgardmello."),
              let vendor = Self.vendor(of: id), !installedVendors.contains(vendor)
        else { return nil }
        // A helper or extension identifier extends its app's: check each parent too.
        var parts = id.split(separator: ".")
        while parts.count >= 2 {
            let candidate = parts.joined(separator: ".")
            if installedIDs.contains(candidate.lowercased()) || isRegistered(candidate) { return nil }
            parts.removeLast()
        }
        return id
    }

    /// "ABCDE12345.com.vendor.app" and "com.vendor.app.savedState" both stand for "com.vendor.app". Nil for anything not shaped like an identifier.
    static func bundleID(from name: String) -> String? {
        var name = Substring(name)
        for suffix in [".savedState", ".binarycookies"] where name.hasSuffix(suffix) { name = name.dropLast(suffix.count) }
        var parts = name.split(separator: ".", omittingEmptySubsequences: false)
        if let team = parts.first, team.count == 10, team.allSatisfy({ $0.isASCII && ($0.isUppercase || $0.isNumber) }) {
            parts.removeFirst()
        }
        guard parts.count >= 3, let top = parts.first, top.count >= 2, top.allSatisfy({ $0.isASCII && $0.isLowercase }),
              parts.allSatisfy({ part in
                  !part.isEmpty && part.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
              })
        else { return nil }
        return parts.joined(separator: ".")
    }

    private static func vendor(of id: String) -> String? {
        let parts = id.lowercased().split(separator: ".")
        return parts.count >= 2 ? parts.prefix(2).joined(separator: ".") : nil
    }

    private static func collectIDs(in directory: URL, depth: Int, into ids: inout Set<String>) {
        let children = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: .skipsHiddenFiles
        )) ?? []
        for child in children {
            if child.pathExtension == "app" {
                if let id = Bundle(url: child)?.bundleIdentifier { ids.insert(id) }
            } else if depth > 1, let values = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                      values.isDirectory == true, values.isSymbolicLink != true {
                collectIDs(in: child, depth: depth - 1, into: &ids)
            }
        }
    }
}
