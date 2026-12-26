import Darwin
import Foundation
import os
import Testing
@testable import RadixCore

struct CleanNewCategoriesTests {
    private func makeHome() throws -> URL {
        let home = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("radix-clean-new-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        return home
    }

    private func write(_ bytes: Int, to url: URL, modifiedAt: Date? = nil) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data((0..<bytes).map { _ in UInt8.random(in: 0...255) }).write(to: url)
        if let modifiedAt {
            try FileManager.default.setAttributes([.modificationDate: modifiedAt], ofItemAtPath: url.path)
        }
    }

    private func names(_ scan: CleanScanResult, _ id: CleanCategoryID) -> [String] {
        (scan.categories.first { $0.id == id }?.items ?? []).map(\.name).sorted()
    }

    private func tempLog(_ home: URL) -> CleanupActivityLog {
        CleanupActivityLog(fileURL: home.appendingPathComponent("log/cleanup.log"))
    }

    // MARK: uv

    @Test
    func uvPruneCoversOldBucketsEnvironmentsAndUnlinkedArchives() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let cache = home.appendingPathComponent("uv")
        for path in [
            "wheels-v3/old/f", "wheels-v7/pypi/six/meta", ".tmpAAA/f", "environments-v2/env/f",
            "archive-v0/USED/f", "archive-v0/ENVONLY/f", "archive-v0/ORPHAN/f", "simple-v27/pypi/f"
        ] { try write(4096, to: cache.appendingPathComponent(path)) }
        try FileManager.default.createSymbolicLink(
            atPath: cache.path + "/wheels-v7/pypi/six/1.0", withDestinationPath: "../../../archive-v0/USED")
        try FileManager.default.createSymbolicLink(
            atPath: cache.path + "/environments-v2/env/link", withDestinationPath: "../../archive-v0/ENVONLY")

        #expect(Set(UvCachePrune.prunedDirectories(in: cache).map(\.lastPathComponent))
            == ["wheels-v3", ".tmpAAA", "env", "ENVONLY", "ORPHAN"])
        // APFS can withhold sharing metadata. Unknown private bytes must
        // then stay unknown, even though the candidate list is complete.
        var expected = ReclaimTally()
        for path in ["wheels-v3/old/f", ".tmpAAA/f", "environments-v2/env/f", "archive-v0/ENVONLY/f", "archive-v0/ORPHAN/f"] {
            let file = cache.appendingPathComponent(path)
            let values = try file.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey])
            expected.addFile(at: file, allocatedSize: values.allocatedFileSize)
        }
        let estimate = expected.finish()
        let freed = UvCachePrune.freedBytes(in: cache, tick: {})
        #expect(freed == (estimate.isPartial ? nil : estimate.exclusiveBytes))
    }

    @Test
    func uvCleanupDoesNotStartWhileAnotherProcessHoldsTheCache() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let fixture = try NativeCacheFixture(home: home)
        let cache = fixture.cache
        let item = CleanItem(url: cache, name: "uv", allocatedSize: 4096, modifiedAt: nil, category: .packageCaches, cleanupCommand: .uv)
        let ran = OSAllocatedUnfairLock(initialState: [[String]]())
        var executor = fixture.executor()
        executor.run = { _, arguments, _, _ in ran.withLock { $0.append(arguments) }; return 0 }
        let clean = try #require(executor.preview(item, command: .uv))
        let prune = try #require(clean.forCommand(.uvPrune))
        let holder = open(cache.path + "/.lock", O_RDWR)
        #expect(flock(holder, LOCK_SH) == 0)
        #expect(await executor.execute(item, preview: clean) == .inUse)
        #expect(await executor.execute(item, command: .uvPrune, preview: prune) == .inUse)
        close(holder)
        _ = await executor.execute(item, command: .uvPrune, preview: prune)
        _ = await executor.execute(item, preview: clean)
        #expect(await executor.execute(item, command: .npm, preview: clean) == .unavailable)
        #expect(ran.withLock { $0 } == [["cache", "prune"], ["cache", "clean"]])
        #expect(CacheCleanup.uv.timeout == nil)
        #expect(CacheCleanup.npm.timeout == .seconds(300))
    }

    // MARK: Categories

    @Test
    func listsTrashOfEveryDiskMailAttachmentsAndSnapshots() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let otherTrash = home.appendingPathComponent("disk/.Trashes/501")
        try write(4096, to: home.appendingPathComponent(".Trash/a.bin"))
        try write(4096, to: home.appendingPathComponent(".Trash/.DS_Store"))
        try write(4096, to: otherTrash.appendingPathComponent(".hidden/b.bin"))
        let big = Int(CleanScanner.mailAttachmentMinSize)
        try write(big, to: home.appendingPathComponent("Library/Mail/V10/acc/INBOX.mbox/x/Data/1/Attachments/5/2/big.pdf"))
        try write(4096, to: home.appendingPathComponent("Library/Mail/V10/acc/INBOX.mbox/x/Data/1/Attachments/5/3/small.pdf"))
        try write(big, to: home.appendingPathComponent("Library/Mail/V10/acc/INBOX.mbox/x/Data/1/Messages/5.emlx"))
        try write(4096, to: home.appendingPathComponent("Library/Containers/com.apple.mail/Data/Library/Mail Downloads/UUID/opened.pdf"))

        let scan = try await CleanScanner.scan(home: home, sources: CleanSystemSources(
            otherTrashFolders: { [otherTrash] }, snapshotDates: { ["2026-12-18-101112"] }
        ))
        #expect(names(scan, .trash) == [".hidden", "a.bin"])
        #expect(names(scan, .mailAttachments) == ["UUID", "big.pdf"])
        #expect(names(scan, .localSnapshots) == ["2026-12-18-101112"])
        #expect(scan.unreadable.isEmpty)
        let items = scan.categories.flatMap(\.items)
        for item in items where item.category == .trash || item.category == .localSnapshots {
            #expect(!item.canTrash)
            #expect(item.deletesPermanently == (item.category == .trash))
        }
    }

    @Test
    func reportsFoldersItMayNotRead() async throws {
        let home = try makeHome()
        let trash = home.appendingPathComponent(".Trash")
        let chrome = home.appendingPathComponent("Library/Application Support/Google/Chrome")
        defer {
            chmod(trash.path, 0o700)
            chmod(chrome.path, 0o700)
            try? FileManager.default.removeItem(at: home)
        }
        try write(4096, to: trash.appendingPathComponent("a.bin"))
        try write(4096, to: chrome.appendingPathComponent("Default/Preferences"))
        chmod(trash.path, 0)
        chmod(chrome.path, 0)
        #expect(try await CleanScanner.scan(home: home).unreadable == [.trash, .browserCaches])
    }

    @Test
    func listsCachesOfSeveralBrowsersButNotTheirData() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let caches = home.appendingPathComponent("Library/Caches")
        let chrome = home.appendingPathComponent("Library/Application Support/Google/Chrome")
        try write(4096, to: caches.appendingPathComponent("Google/Chrome/Default/Cache/f"))
        try write(4096, to: caches.appendingPathComponent("Vivaldi/f"))
        try write(4096, to: chrome.appendingPathComponent("Default/Preferences"))
        try write(4096, to: chrome.appendingPathComponent("Default/History"))
        try write(4096, to: chrome.appendingPathComponent("Default/GPUCache/f"))
        try write(4096, to: chrome.appendingPathComponent("Default/Service Worker/CacheStorage/f"))
        try write(4096, to: chrome.appendingPathComponent("Default/Service Worker/Database/f"))
        try write(4096, to: chrome.appendingPathComponent("NotAProfile/GPUCache/f"))
        let running = SystemProcessInfo(
            pid: 1, name: "Google Chrome", executablePath: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome")

        let scan = try await CleanScanner.scan(home: home, processes: [running])
        #expect(names(scan, .browserCaches) == [
            "Chrome", "Google Chrome · Default · GPUCache", "Google Chrome · Default · Service Worker/CacheStorage", "Vivaldi"
        ])
        #expect(names(scan, .userCaches).isEmpty)
        #expect(scan.runningBrowsers == ["Google Chrome"])
        // Browser activity blocks selection until a new, idle scan.
        let items = try #require(scan.categories.first { $0.id == .browserCaches }).items
        #expect(items.filter(\.canBulkSelect).isEmpty)
    }

    @Test
    func leftoversNeedAnUninstalledVendorAndOldData() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let now = Date()
        let old = now.addingTimeInterval(-AppLeftovers.minimumAge - 3600)
        let support = home.appendingPathComponent("Library/Application Support")
        try write(4096, to: support.appendingPathComponent("com.gone.app/f"), modifiedAt: old)
        try write(4096, to: support.appendingPathComponent("com.recent.app/f"))
        try write(4096, to: support.appendingPathComponent("com.kept.other/f"), modifiedAt: old)
        try write(4096, to: support.appendingPathComponent("com.external.app/f"), modifiedAt: old)
        try write(4096, to: support.appendingPathComponent("com.apple.thing/f"), modifiedAt: old)
        try write(4096, to: support.appendingPathComponent("is.workflow.my.app/f"), modifiedAt: old)
        try write(4096, to: support.appendingPathComponent("com.plugin.license.lic"), modifiedAt: old)
        try write(4096, to: home.appendingPathComponent("Library/Group Containers/group.com.gone.app/f"), modifiedAt: old)
        try write(4096, to: support.appendingPathComponent("Plain Name/f"), modifiedAt: old)
        try write(4096, to: home.appendingPathComponent("Library/Containers/com.docker.docker/f"), modifiedAt: old)
        let leftovers = AppLeftovers(installedIDs: ["com.Kept.main"]) { $0 == "com.external.app" }

        let scan = try await CleanScanner.scan(home: home, now: now, sources: CleanSystemSources(leftovers: { leftovers }))
        #expect(names(scan, .appLeftovers) == ["com.gone.app"])
        #expect(try await names(CleanScanner.scan(home: home, now: now), .appLeftovers).isEmpty)
    }

    @Test(arguments: [
        ("com.a.b", "com.a.b"), ("ABCDE12345.com.a.b", "com.a.b"),
        ("com.a.b.savedState", "com.a.b"), ("59FA9F11-1ED4", nil), ("Google", nil), ("my.app", nil),
        ("com..b", nil), ("com.a.b c", nil)
    ] as [(String, String?)])
    func readsBundleIdentifiersFromFolderNames(name: String, id: String?) {
        #expect(AppLeftovers.bundleID(from: name) == id)
    }

    // MARK: Permanent deletion

    @Test
    func onlyDirectChildrenOfTheTrashAreDeletable() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let trash = home.appendingPathComponent(".Trash")
        let link = home.appendingPathComponent("link")
        try write(1, to: trash.appendingPathComponent("a"))
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: trash)
        func allowed(_ path: String, _ folders: [URL]) -> Bool {
            PermanentDeleter.isTrashItem(URL(fileURLWithPath: path), folders: folders)
        }
        #expect(allowed(trash.path + "/a", [trash]))
        #expect(!allowed(trash.path, [trash]))
        #expect(!allowed(trash.path + "/a/b", [trash]))
        #expect(!allowed(trash.path + "/../a", [trash]))
        #expect(!allowed(home.path + "/a", [trash]))
        #expect(!allowed(link.path + "/a", [link]))
        #expect(!allowed("/", [trash]))
    }

    @Test @MainActor
    func emptyingTheTrashDeletesOnlyListedItemsAndLogs() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let trash = home.appendingPathComponent(".Trash")
        try write(4096, to: trash.appendingPathComponent("a.bin"))
        let keep = home.appendingPathComponent("Documents/keep.bin")
        try write(4096, to: keep)
        let log = tempLog(home)
        let model = CleanModel(
            deleter: PermanentDeleter(
                trashFolders: { [trash] }, freeBytes: { _ in 1 }
            ),
            activityLog: log, volumeReadings: { [] }
        )
        model.apply(try await CleanScanner.scan(
            home: home, sources: CleanSystemSources(snapshotDates: { ["2026-12-18-101112"] })
        ))
        let items = model.categories.flatMap(\.items).filter(\.deletesPermanently)
        let forged = CleanItem(url: keep, name: "keep.bin", allocatedSize: 1, modifiedAt: nil, category: .trash)

        await model.deletePermanently(items, readOnly: true)
        await model.deletePermanently([forged], readOnly: false)
        #expect(model.deletionReport == nil)

        await model.deletePermanently(items + [forged], readOnly: false)
        #expect(model.deletionReport == nil)
        await model.deletePermanently(items, readOnly: false)
        #expect(model.deletionReport?.removed.count == 1)
        #expect(model.deletionReport?.estimatedBytes == 4096)
        #expect(!FileManager.default.fileExists(atPath: trash.path + "/a.bin"))
        #expect(FileManager.default.fileExists(atPath: keep.path))
        let snapshot = try #require(model.categories.first { $0.id == .localSnapshots }?.items.first)
        let blocked = await PermanentDeleter(trashFolders: { [] }, freeBytes: { _ in nil },
                                             remove: { _ in Issue.record("No volume-bound proof") }).delete([snapshot])
        #expect(blocked.failed == [snapshot.url])
        #expect(model.emptyCategories.contains(.trash))
        #expect(try String(contentsOf: log.fileURL, encoding: .utf8).contains("deleted permanently: 1 items, failed 0, estimated 4096 B"))
    }

    @Test
    func snapshotDatesAreValidated() {
        #expect(LocalSnapshots.parse("Snapshot dates for all disks:\n2026-12-18-101112\n") == ["2026-12-18-101112"])
        #expect(!LocalSnapshots.isDate("/"))
        #expect(!LocalSnapshots.isDate("2026-12-18-101112 x"))
    }

    // MARK: Browser copies

    @Test
    func clonePruneReportsOnlySpaceNotSharedWithTheApp() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let app = home.appendingPathComponent("App/binary")
        try write(1 << 20, to: app)
        let clone = home.appendingPathComponent("X/com.google.Chrome.code_sign_clone/code_sign_clone.abc123")
        try write(4096, to: clone.appendingPathComponent("own"))
        try #require(clonefile(app.path, clone.path + "/binary", 0) == 0)
        let remover = CodeSignCloneRemover(processes: { [SystemProcessInfo(pid: 1, name: "x", executablePath: "/bin/x")] },
                                           verifiedCopy: { _, _ in true })
        let report = await remover.prune([clone], root: home.appendingPathComponent("X"), requireMinimumAge: false,
                                   previews: [clone: try #require(CleanupPreview.browserClone(clone))])
        #expect(report.removed.count == 1)
        #expect(report.removedBytes == 4096)
    }
}
