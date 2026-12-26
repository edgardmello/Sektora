import Foundation
import Testing

@testable import RadixCore

@Suite
struct CodeSignCloneTests {
    private let now = Date(timeIntervalSince1970: 2_000_000_000)

    /// A temporary `…/X` root with a Chrome owner folder.
    private func makeRoot() throws -> URL {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("radix-clones-\(UUID().uuidString)", isDirectory: true)
        let root = base.appendingPathComponent("X", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        // Canonical form, like the app's root: realpath keeps the /private prefix.
        let resolved = try #require(realpath(root.path, nil))
        defer { free(resolved) }
        return URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
    }

    @discardableResult
    private func makeClone(
        _ name: String, in root: URL, owner: String = "com.google.Chrome.code_sign_clone", ageHours: Double
    ) throws -> URL {
        let clone = root.appendingPathComponent(owner).appendingPathComponent(name)
        let binary = clone.appendingPathComponent("Google Chrome.app.bundle/Contents/MacOS/Google Chrome")
        try FileManager.default.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 1, count: 8192).write(to: binary)
        try FileManager.default.setAttributes(
            [.creationDate: now.addingTimeInterval(-ageHours * 3600)], ofItemAtPath: clone.path
        )
        return clone
    }

    private func process(_ path: String) -> SystemProcessInfo {
        SystemProcessInfo(pid: 1, name: "Google Chrome", executablePath: path)
    }

    private let unrelated = [SystemProcessInfo(pid: 9, name: "launchd", executablePath: "/sbin/launchd")]

    // MARK: Discovery and validation

    @Test
    func findsClonesOfEveryChromiumOwnerAndSizesThem() throws {
        let root = try makeRoot()
        try makeClone("code_sign_clone.Ab12Cd", in: root, ageHours: 48)
        try makeClone("code_sign_clone.Zz99Yy", in: root, owner: "com.brave.Browser.code_sign_clone", ageHours: 1)
        let clones = CodeSignCloneScanner.clones(in: root)
        #expect(clones.map(\.url.lastPathComponent) == ["code_sign_clone.Zz99Yy", "code_sign_clone.Ab12Cd"])
        #expect(clones.map(\.browserBundleID) == ["com.brave.Browser", "com.google.Chrome"])
        #expect(clones.allSatisfy { $0.allocatedSize > 0 })
    }

    @Test
    func sizeCountsEveryFileInFrameworksFullOfSymlinks() throws {
        let root = try makeRoot()
        let clone = try makeClone("code_sign_clone.Frame0", in: root, ageHours: 48)
        let framework = clone.appendingPathComponent("Google Chrome.app.bundle/Contents/Frameworks/F.framework")
        let version = framework.appendingPathComponent("Versions/159")
        for index in 0..<40 {
            let file = version.appendingPathComponent("Libraries/lib\(index).dylib")
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: 2, count: 65_536).write(to: file)
        }
        for name in ["Current", "Headers", "Libraries", "Resources", "a", "m", "z"] {
            try FileManager.default.createSymbolicLink(
                at: framework.appendingPathComponent(name), withDestinationURL: version)
        }
        let measured = try #require(CodeSignCloneScanner.validatedClone(at: clone, root: root)).allocatedSize
        #expect(measured >= Int64(40 * 65_536 + 8_192))
    }

    @Test
    func rejectsSymlinksUnexpectedNamesAndPathsOutsideRoot() throws {
        let root = try makeRoot()
        let owner = root.appendingPathComponent("com.google.Chrome.code_sign_clone")
        try FileManager.default.createDirectory(at: owner, withIntermediateDirectories: true)
        let victim = root.deletingLastPathComponent().appendingPathComponent("Documents")
        try FileManager.default.createDirectory(at: victim, withIntermediateDirectories: true)

        let link = owner.appendingPathComponent("code_sign_clone.Link00")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: victim)
        let badName = owner.appendingPathComponent("code_sign_clone.toolong1")
        try FileManager.default.createDirectory(at: badName, withIntermediateDirectories: true)
        let elsewhere = try makeRoot()
        let foreign = try makeClone("code_sign_clone.Ab12Cd", in: elsewhere, ageHours: 48)

        #expect(CodeSignCloneScanner.clones(in: root).isEmpty)
        #expect(CodeSignCloneScanner.validatedClone(at: link, root: root) == nil)
        #expect(CodeSignCloneScanner.validatedClone(at: badName, root: root) == nil)
        #expect(CodeSignCloneScanner.validatedClone(at: foreign, root: root) == nil)
        #expect(CodeSignCloneScanner.validatedClone(
            at: URL(fileURLWithPath: owner.path + "/../com.google.Chrome.code_sign_clone/code_sign_clone.Ab12Cd"),
            root: root
        ) == nil)
        #expect(CodeSignCloneScanner.validatedClone(at: URL(fileURLWithPath: ""), root: root) == nil)
    }

    @Test
    func ownerAndCloneNamesFollowChromiumShape() {
        #expect(CodeSignCloneScanner.isOwnerName("com.google.Chrome.beta.code_sign_clone"))
        #expect(!CodeSignCloneScanner.isOwnerName(".code_sign_clone"))
        #expect(!CodeSignCloneScanner.isOwnerName("../x.code_sign_clone"))
        #expect(CodeSignCloneScanner.isCloneName("code_sign_clone.0XOBh4"))
        #expect(!CodeSignCloneScanner.isCloneName("code_sign_clone.0XOB/4"))
        #expect(!CodeSignCloneScanner.isCloneName("code_sign_clone."))
    }

    @Test
    func userRootIsThePerUserXFolder() throws {
        let root = try #require(CodeSignCloneScanner.userRoot())
        #expect(root.lastPathComponent == "X")
        #expect(root.path.hasPrefix("/private/var/folders/"))
    }

    // MARK: Policy

    @Test
    func blocksCloneExecutedByARunningProcessUnderEitherVarSpelling() throws {
        let root = try makeRoot()
        let url = try makeClone("code_sign_clone.Ab12Cd", in: root, ageHours: 72)
        let clone = try #require(CodeSignCloneScanner.validatedClone(at: url, root: root))
        let executable = url.appendingPathComponent("Google Chrome.app.bundle/Contents/MacOS/Google Chrome").path
        #expect(CodeSignCloneScanner.blockReason(for: clone, processes: [process(executable)], now: now) == .inUse)
        let varSpelling = executable.replacingOccurrences(of: "/private/var/", with: "/var/")
        #expect(CodeSignCloneScanner.blockReason(for: clone, processes: [process(varSpelling)], now: now) == .inUse)
    }

    @Test
    func failsClosedWithoutAProcessList() throws {
        let root = try makeRoot()
        let url = try makeClone("code_sign_clone.Ab12Cd", in: root, ageHours: 72)
        let clone = try #require(CodeSignCloneScanner.validatedClone(at: url, root: root))
        #expect(CodeSignCloneScanner.blockReason(for: clone, processes: [], now: now) == .processListUnavailable)
    }

    @Test
    func requiresMinimumAgeWhileBrowserRunsOrUnattended() throws {
        let root = try makeRoot()
        let running = try makeClone("code_sign_clone.Run000", in: root, ageHours: 1)
        let young = try #require(CodeSignCloneScanner.validatedClone(
            at: try makeClone("code_sign_clone.Young0", in: root, ageHours: 2), root: root))
        let old = try #require(CodeSignCloneScanner.validatedClone(
            at: try makeClone("code_sign_clone.Old000", in: root, ageHours: 30), root: root))
        let browser = [process(running.appendingPathComponent("Google Chrome.app.bundle/Contents/MacOS/Google Chrome").path)]

        #expect(CodeSignCloneScanner.blockReason(for: young, processes: browser, now: now) == .tooRecent)
        #expect(CodeSignCloneScanner.blockReason(for: old, processes: browser, now: now) == nil)
        #expect(CodeSignCloneScanner.blockReason(for: young, processes: unrelated, now: now) == nil)
        #expect(CodeSignCloneScanner.blockReason(
            for: young, processes: unrelated, now: now, requireMinimumAge: true) == .tooRecent)
        #expect(CodeSignCloneScanner.blockReason(
            for: old, processes: unrelated, now: now, requireMinimumAge: true) == nil)
    }

    // MARK: Removal

    @Test
    func pruneRemovesOnlyRemovableClonesAndRechecksProcesses() async throws {
        let root = try makeRoot()
        let old = try makeClone("code_sign_clone.Old000", in: root, ageHours: 48)
        let held = try makeClone("code_sign_clone.Held00", in: root, ageHours: 48)
        let young = try makeClone("code_sign_clone.Young0", in: root, ageHours: 1)
        let browser = [process(held.appendingPathComponent("Google Chrome.app.bundle/Contents/MacOS/Google Chrome").path)]
        let fixedNow = now
        let remover = CodeSignCloneRemover(
            processes: { browser }, freeBytes: { _ in 1_000 }, now: { fixedNow }, verifiedCopy: { _, _ in true }
        )
        // The user saw all three as removable; the recheck must still skip two.
        let report = await remover.prune([old, held, young], root: root, requireMinimumAge: false,
                                   previews: [old: try #require(CleanupPreview.browserClone(old)),
                                              held: try #require(CleanupPreview.browserClone(held)),
                                              young: try #require(CleanupPreview.browserClone(young))])
        #expect(report.removed == [old])
        #expect(report.skipped.map(\.reason) == [.inUse, .tooRecent])
        #expect(!FileManager.default.fileExists(atPath: old.path))
        #expect(FileManager.default.fileExists(atPath: held.path))
        #expect(FileManager.default.fileExists(atPath: young.path))
        #expect(report.removedBytes > 0)
    }

    @Test
    func pruneRefusesPathsOutsideTheRootAndSymlinks() async throws {
        let root = try makeRoot()
        let elsewhere = try makeRoot()
        let foreign = try makeClone("code_sign_clone.Ab12Cd", in: elsewhere, ageHours: 48)
        let fixedNow = now
        let unrelated = unrelated
        let remover = CodeSignCloneRemover(
            processes: { unrelated }, freeBytes: { _ in nil },
            remove: { _ in Issue.record("Must not remove") }, now: { fixedNow }, verifiedCopy: { _, _ in true }
        )
        let report = await remover.prune([foreign, root, URL(fileURLWithPath: "/")], root: root, requireMinimumAge: false)
        #expect(report.removed.isEmpty)
        #expect(report.failed.count == 3)
        #expect(FileManager.default.fileExists(atPath: foreign.path))
    }

    @Test
    func scheduleIsWeekly() {
        #expect(CodeSignCloneSchedule.isDue(lastRun: nil, now: now))
        #expect(!CodeSignCloneSchedule.isDue(lastRun: now.addingTimeInterval(-6 * 86_400), now: now))
        #expect(CodeSignCloneSchedule.isDue(lastRun: now.addingTimeInterval(-7 * 86_400), now: now))
        #expect(CodeSignCloneSchedule.isDue(lastRun: now.addingTimeInterval(86_400), now: now))
    }

    // MARK: Clean integration

    @Test
    func cleanCategoryListsClonesAsPermanentNonTrashItems() throws {
        let root = try makeRoot()
        try makeClone("code_sign_clone.Old000", in: root, ageHours: 48)
        let category = CleanScanner.codeSignCloneCategory(root: root, processes: unrelated, now: now, verifiedCopy: { _, _ in true })
        #expect(category.id.risk == .safe)
        let item = try #require(category.items.first)
        #expect(item.deletesPermanently)
        #expect(!item.canTrash)
        #expect(item.codeSignBlock == nil)
        #expect(item.detail == "com.google.Chrome")
    }

    @MainActor
    @Test
    func modelDeletesConfirmedClonesLogsAndRunsScheduleOnlyWhenEnabled() async throws {
        let root = try makeRoot()
        let manual = try makeClone("code_sign_clone.Old000", in: root, ageHours: 48)
        let log = CleanupActivityLog(fileURL: root.deletingLastPathComponent().appendingPathComponent("cleanup.log"))
        let defaults = try #require(UserDefaults(suiteName: "radix-clones-\(UUID().uuidString)"))
        let fixedNow = now
        let unrelated = unrelated
        let model = CleanModel(
            cloneRemover: CodeSignCloneRemover(processes: { unrelated }, freeBytes: { _ in 0 }, now: { fixedNow }, verifiedCopy: { _, _ in true }),
            codeSignCloneRoot: root, activityLog: log, defaults: defaults
        )
        let category = CleanScanner.codeSignCloneCategory(root: root, processes: unrelated, now: now, verifiedCopy: { _, _ in true })
        model.apply(CleanScanResult(categories: [category], runningBuildTools: []))
        #expect(model.removableClones.count == 1)

        await model.deleteRemovableClones(model.removableClones, readOnly: true)
        #expect(FileManager.default.fileExists(atPath: manual.path))
        await model.deleteRemovableClones(model.removableClones, readOnly: false)
        #expect(!FileManager.default.fileExists(atPath: manual.path))
        #expect(model.cloneReport?.removed == [manual])

        let scheduled = try makeClone("code_sign_clone.Sched0", in: root, ageHours: 48)
        await model.runScheduledCloneRemovalIfDue(readOnly: false, now: now)
        #expect(FileManager.default.fileExists(atPath: scheduled.path))
        model.autoDeletesClones = true
        await model.runScheduledCloneRemovalIfDue(readOnly: false, now: now)
        #expect(!FileManager.default.fileExists(atPath: scheduled.path))

        let again = try makeClone("code_sign_clone.Again0", in: root, ageHours: 48)
        await model.runScheduledCloneRemovalIfDue(readOnly: false, now: now.addingTimeInterval(3600))
        #expect(FileManager.default.fileExists(atPath: again.path))

        let text = try String(contentsOf: log.fileURL, encoding: .utf8)
        #expect(text.contains("[manual] code_sign_clone: removed 1"))
        #expect(text.contains("[scheduled] code_sign_clone: removed 1"))
        #expect(!text.contains(manual.path))
    }

    @Test
    func pruneEligibleListsWithoutMeasuringButReportsRemovedBytes() async throws {
        let root = try makeRoot()
        let clone = try makeClone("code_sign_clone.Old000", in: root, ageHours: 48)
        #expect(CodeSignCloneScanner.clones(in: root, measuringSize: false).map(\.allocatedSize) == [0])
        let fixedNow = now
        let unrelated = unrelated
        let remover = CodeSignCloneRemover(processes: { unrelated }, freeBytes: { _ in nil }, now: { fixedNow }, verifiedCopy: { _, _ in true })
        let report = await remover.pruneEligible(root: root, requireMinimumAge: true)
        #expect(report.removed == [clone])
        #expect(report.removedBytes > 0)
    }

    @MainActor
    @Test
    func modelLogsAndDropsItemsMovedToTrash() async throws {
        let base = try makeRoot().deletingLastPathComponent()
        let log = CleanupActivityLog(fileURL: base.appendingPathComponent("cleanup.log"))
        let model = CleanModel(
            codeSignCloneRoot: nil, activityLog: log,
            defaults: try #require(UserDefaults(suiteName: "radix-clean-\(UUID().uuidString)"))
        )
        let url = base.appendingPathComponent("Downloads/old.dmg")
        let item = { (category: CleanCategoryID) in
            CleanItem(url: url, name: "old.dmg", allocatedSize: 4096, modifiedAt: nil, category: category)
        }
        model.apply(CleanScanResult(categories: [
            CleanCategoryResult(id: .oldDownloads, items: [item(.oldDownloads)]),
            CleanCategoryResult(id: .duplicateDownloads, items: [item(.duplicateDownloads)]),
        ], runningBuildTools: []))

        await model.recordMovedToTrash([])
        #expect(!FileManager.default.fileExists(atPath: log.fileURL.path))

        await model.recordMovedToTrash([url])
        #expect(model.categories.allSatisfy { $0.items.isEmpty })
        let text = try String(contentsOf: log.fileURL, encoding: .utf8)
        #expect(text.contains("[manual] moved to Trash: 1 items, 4096 B\n"))
        #expect(!text.contains(url.path))
    }
}
