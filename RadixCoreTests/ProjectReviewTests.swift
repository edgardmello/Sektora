import Foundation
import Testing
@testable import RadixCore

@MainActor struct ProjectReviewTests {
    @Test func scopeNeverSelectsHiddenProjectsOrReviewOnlyItems() throws {
        let key = "review.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: key))
        defer { defaults.removePersistentDomain(forName: key) }
        let home = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: home) }
        let model = CleanModel(devRootsStore: CleanDevRootsStore(defaults: defaults),
                               codeSignCloneRoot: nil, defaults: defaults, volumeReadings: { [] })
        func item(_ path: String, review: Bool) throws -> CleanItem {
            let project = home.appending(path: path)
            let url = project.appending(path: review ? "review" : "cache")
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            var result = CleanItem(url: url, name: url.lastPathComponent, allocatedSize: 4096,
                                   modifiedAt: nil, category: .buildArtifacts, projectRoot: project)
            result.artifactReviewOnly = review
            result.preview = CleanupPreview.capture(url)
            return result
        }
        let first = try item("A", review: false)
        let second = try item("A2", review: false)
        let review = try item("A", review: true)
        let items = [first, second, review]
        model.apply(CleanScanResult(categories: [.init(id: .buildArtifacts, items: items)], runningBuildTools: []))
        model.reviewProject(try #require(first.projectRoot))
        model.selectAll(in: .buildArtifacts)
        #expect(model.selectedItems == [first])
        model.setSelection(true, for: items.map(\.url))
        #expect(model.selectedItems == [first])
        model.toggleSelection(review.url)
        #expect(model.selectedItems == [review])
        model.reviewProject(try #require(second.projectRoot))
        #expect(model.selectedItems.isEmpty)
        #expect(model.scopedCategories.flatMap(\.items) == [second])
    }
}
