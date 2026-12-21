import Foundation
import Testing

@testable import RadixCore

@Suite
struct SpotlightJournalCleanupTests {
    private func makeHome() throws -> URL {
        let home = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("radix-journals-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        return home
    }

    private func write(_ bytes: Int, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data((0..<bytes).map { _ in UInt8.random(in: 0...255) }).write(to: url)
    }

    private func journals(_ pipeline: String, in home: URL) -> URL {
        SpotlightJournals.root(home).appendingPathComponent("\(pipeline)/Journals")
    }

    private func scan(_ home: URL) async throws -> CleanScanResult {
        try await CleanScanner.scan(home: home, sources: CleanSystemSources(snapshotDates: { [] }))
    }

    @Test
    func journalsAreListedPerPipelineAsPermanentNonTrashItems() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        try write(4_096, to: journals("LSSR5EventsandordersBackground", in: home).appendingPathComponent("evt_1.journal"))
        try write(2_048, to: journals("Embedding", in: home).appendingPathComponent("evt_3.journal"))
        try write(1_024, to: SpotlightJournals.root(home).appendingPathComponent("Migration/State/store.sqlite"))

        let category = try #require(try await scan(home).categories.first { $0.id == .spotlightJournals })
        #expect(category.risk == .safe)
        #expect(category.items.map(\.name) == ["LSSR5EventsandordersBackground", "Embedding"])
        #expect(category.items.map(\.url.lastPathComponent) == ["Journals", "Journals"])
        #expect(category.items[0].allocatedSize >= 4_096)
        #expect(category.items.allSatisfy { $0.deletesPermanently })
        #expect(category.items.allSatisfy { !$0.canTrash })
    }

    @Test
    func deleterRemovesOnlyJournalsFoldersUnderTheRoot() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let state = SpotlightJournals.root(home).appendingPathComponent("Migration/State")
        let outside = home.appendingPathComponent("Library/Logs/Journals")
        let targets = [journals("Embedding", in: home), journals("Keyphrase", in: home)]
        for folder in targets + [state, outside] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let items = (targets + [state, outside]).map {
            CleanItem(url: $0, name: "", allocatedSize: 1_024, modifiedAt: nil, category: .spotlightJournals)
        }

        let report = await PermanentDeleter(trashFolders: { [] }, freeBytes: { _ in nil }).delete(items)

        #expect(report.removed == targets)
        #expect(report.failed == [state, outside])
        #expect(report.freedBytes == nil)
        for folder in targets { #expect(!FileManager.default.fileExists(atPath: folder.path)) }
        #expect(FileManager.default.fileExists(atPath: state.path))
        #expect(FileManager.default.fileExists(atPath: outside.path))
    }

    @Test @MainActor
    func modelDeletesConfirmedJournalsOnlyWhenNotReadOnlyAndLogs() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let target = journals("LSSR5EventsandordersBackground", in: home)
        try write(8_192, to: target.appendingPathComponent("evt.journal"))
        let log = CleanupActivityLog(fileURL: home.appendingPathComponent("log/cleanup.log"))
        let model = CleanModel(
            deleter: PermanentDeleter(trashFolders: { [] }, freeBytes: { _ in 0 }),
            activityLog: log,
            defaults: try #require(UserDefaults(suiteName: "radix-journals-\(UUID().uuidString)")),
            volumeReadings: { [] }
        )
        model.apply(try await scan(home))
        let items = model.categories.first { $0.id == .spotlightJournals }?.items ?? []
        #expect(items.count == 1)
        #expect(items.first?.name == "LSSR5EventsandordersBackground")

        await model.deletePermanently(items, readOnly: true)
        #expect(FileManager.default.fileExists(atPath: target.path))
        #expect(model.deletionReport == nil)

        await model.deletePermanently(items, readOnly: false)
        #expect(!FileManager.default.fileExists(atPath: target.path))
        #expect(model.deletionReport?.removed.map(\.lastPathComponent) == ["Journals"])
        #expect(model.emptyCategories.contains(.spotlightJournals))
        let logged = try String(contentsOf: log.fileURL, encoding: .utf8)
        #expect(logged.contains("deleted permanently: 1 items, failed 0"))
    }
}
