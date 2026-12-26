import Foundation
import Testing

@testable import RadixCore

@MainActor
@Suite
struct CleanPagingTests {
    private static let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("radix-paging-\(UUID().uuidString)", isDirectory: true)

    private func category(_ id: CleanCategoryID, count: Int) -> CleanCategoryResult {
        CleanCategoryResult(id: id, items: (0..<count).map { index in
            let name = "item-\(index)"
            return CleanItem(
                url: Self.root.appendingPathComponent("\(id.rawValue)/\(name)"),
                name: name, allocatedSize: 4096, modifiedAt: nil, category: id
            )
        })
    }

    private func model(with categories: [CleanCategoryResult]) -> CleanModel {
        let model = CleanModel(codeSignCloneRoot: nil, volumeReadings: { [] }, swapUsedBytes: { nil })
        model.apply(CleanScanResult(categories: categories, runningBuildTools: []))
        return model
    }

    @Test
    func visibleItemsPageThroughLargeCategoryInScannerOrder() {
        let downloads = category(.oldDownloads, count: 8_123)
        let model = model(with: [downloads])

        #expect(model.visibleItems(in: downloads) == Array(downloads.items.prefix(200)))
        #expect(model.hiddenItemCount(in: downloads) == 7_923)

        model.showMoreRows()
        #expect(model.visibleItems(in: downloads) == Array(downloads.items.prefix(400)))
        #expect(model.hiddenItemCount(in: downloads) == 7_723)
    }

    @Test
    func smallCategoryShowsEveryItem() {
        let small = category(.oldDownloads, count: 5)
        let model = model(with: [small])

        #expect(model.visibleItems(in: small) == small.items)
        #expect(model.hiddenItemCount(in: small) == 0)
    }

    @Test
    func pageLimitResetsWhenExpandedCategoryChangesOrResultsApply() {
        let downloads = category(.oldDownloads, count: 8_123)
        let model = model(with: [downloads])
        model.expandedCategory = .oldDownloads

        model.showMoreRows()
        #expect(model.visibleRowLimit == 2 * CleanModel.rowPageSize)
        model.expandedCategory = .duplicateDownloads
        #expect(model.visibleRowLimit == CleanModel.rowPageSize)

        model.showMoreRows()
        #expect(model.visibleRowLimit == 2 * CleanModel.rowPageSize)
        model.apply(CleanScanResult(categories: [downloads], runningBuildTools: []))
        #expect(model.visibleRowLimit == CleanModel.rowPageSize)
    }

    @Test
    func selectAllNeverIncludesPersonalDownloads() {
        let downloads = category(.oldDownloads, count: 8_123)
        let model = model(with: [downloads])

        model.selectAll(in: .oldDownloads)
        #expect(model.selectedIDs.isEmpty)
    }
}
