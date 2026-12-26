import Darwin
import Foundation
import Testing
@testable import RadixCore

struct CleanupPreviewTests {
    @Test func directTrashRejectsProtectedDescendantBeforeAnyMove() throws {
        let parent = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: parent) }
        let payload = parent.appending(path: "app-support/Claude/vm_bundles/sessiondata.img")
        try FileManager.default.createDirectory(at: payload.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("unique".utf8).write(to: payload)
        let node = makeTestDirectoryNode(
            id: parent.path, name: parent.lastPathComponent, children: [],
            fileIdentity: try ScanMetadataLoader().fileSystemIdentity(at: parent)
        )
        var moved: [URL] = []
        let result = try? SystemIntegration.moveToTrash(
            node, identityVerifier: SystemIntegration.verifyTrashIdentity,
            trashItem: { moved.append($0) }
        )
        #expect(result != .matches)
        #expect(moved.isEmpty)
        #expect(try Data(contentsOf: payload) == Data("unique".utf8))
    }

    @Test func selectionIsBoundToParentVolumeAndExactItem() throws {
        let base = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let folder = base.appending(path: "original")
        let item = folder.appending(path: "test")
        let other = folder.appending(path: "hardlink")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data([1]).write(to: item)
        try FileManager.default.linkItem(at: item, to: other)
        let preview = try #require(CleanupPreview.capture(item, volumeID: { _ in "original-volume" }))
        #expect(preview.validate(item, isIdle: { _ in true }, volumeID: { _ in "original-volume" }))
        #expect(preview.sameEntry(at: item, volumeID: { _ in "original-volume" }))
        #expect(!preview.sameEntry(at: item, volumeID: { _ in "replacement" }))
        #expect(!preview.validate(item, isIdle: { _ in true }, volumeID: { _ in "replacement" }))
        #expect(!preview.validate(item, isIdle: { _ in true }, volumeID: { _ in nil }))
        #expect(!preview.validate(other, isIdle: { _ in true }, volumeID: { _ in "original-volume" }))

        let oldParent = base.appending(path: "moved")
        try FileManager.default.moveItem(at: folder, to: oldParent)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try FileManager.default.moveItem(at: oldParent.appending(path: "test"), to: item)
        #expect(!preview.validate(item, isIdle: { _ in true }, volumeID: { _ in "original-volume" }))
        #expect(!preview.sameEntry(at: item, volumeID: { _ in "original-volume" }))
    }

    @Test func replacementBySymbolicLinkAndNestedWritesInvalidatePreview() throws {
        let base = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let selected = base.appending(path: "selection")
        let file = selected.appending(path: "nested/data")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1]).write(to: file)
        let preview = try #require(CleanupPreview.capture(selected))
        #expect(preview.validate(selected.resolvingSymlinksInPath(), isIdle: { _ in true }))
        try Data([1, 2]).write(to: file)
        #expect(!preview.validate(selected, isIdle: { _ in true }))
        let newPreview = try #require(CleanupPreview.capture(selected))
        let moved = base.appending(path: "original")
        try FileManager.default.moveItem(at: selected, to: moved)
        try FileManager.default.createSymbolicLink(at: selected, withDestinationURL: moved)
        #expect(!newPreview.validate(selected, isIdle: { _ in true }))
        #expect(!newPreview.sameEntry(at: selected))
        #expect(CleanupPreview.capture(file) == nil)
        try FileManager.default.createSymbolicLink(at: moved.appending(path: "outside"), withDestinationURL: base)
        #expect(CleanupPreview.capture(moved) == nil)
        #expect(CleanupPreview.capture(moved, allowInternalLinks: true) == nil)
    }

    @Test func renewedActivityStopsFurtherOperations() throws {
        let base = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let first = base.appending(path: "one")
        let second = base.appending(path: "two")
        try Data().write(to: first)
        try Data().write(to: second)
        let entries = try [first, second].map { ($0, try #require(CleanupPreview.capture($0))) }
        var operations: [URL] = []
        for (url, preview) in entries where preview.validate(url, isIdle: { _ in operations.isEmpty }) {
            operations.append(url)
        }
        #expect(operations == [first])
        let watch = open(base.path, O_EVTONLY | O_CLOEXEC)
        try #require(watch >= 0)
        defer { close(watch) }
        #expect(CleanupPreview.isIdle(base))
        let file = try FileHandle(forReadingFrom: second)
        defer { try? file.close() }
        #expect(!CleanupPreview.isIdle(second))
        #expect(!CleanupPreview.isIdle(base))
    }

    @Test func permanentDeletionDeniesUnknownActivityAndDifferentHardLink() async throws {
        let parent = try makeTemporaryDirectory().resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: parent) }
        let item = parent.appending(path: "original")
        let sibling = parent.appending(path: "sibling")
        try Data([42]).write(to: item)
        try FileManager.default.linkItem(at: item, to: sibling)
        let node = makeTestFileNode(
            id: item.path, name: item.lastPathComponent,
            fileIdentity: try ScanMetadataLoader().fileSystemIdentity(at: item)
        )
        for url in [sibling, item] {
            let outcome = try await PermanentDeletion.remove(node, at: url, isIdle: { $0 == sibling }) { _ in [] }
            guard case .unchanged(.mismatch) = outcome else {
                Issue.record("A blocked permanent operation reached unlink")
                return
            }
            #expect(try Data(contentsOf: url) == Data([42]))
        }
    }

    @Test(arguments: [false, true]) @MainActor
    func staleManualPreviewCancelsBeforeMove(discardPile: Bool) async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let node = makeTestDirectoryNode(
            id: root.path, name: root.lastPathComponent, children: [],
            fileIdentity: try ScanMetadataLoader().fileSystemIdentity(at: root)
        )
        let controller = TrashFlowController()
        let selection: TrashFlowController.PendingTrashSelection
        let capture = AppSystemActions.live.captureManualPreview
        if discardPile {
            selection = try TrashFlowController.prepareDiscardPileTrashRequest(
                nodes: [node], trashSafetyPolicy: .live(), capture: capture,
                verifyIdentity: SystemIntegration.verifyTrashIdentity
            )
        } else {
            try controller.stageTrashRequest(
                for: [node], activeTarget: nil, trashSafetyPolicy: .live(), fileTreeStore: nil, capture: capture
            )
            try await waitUntil("The direct confirmation is ready") { controller.pendingTrashSelection != nil }
            selection = try #require(controller.pendingTrashSelection)
        }
        try #require(selection.nodes == [node])
        try Data([42]).write(to: root.appending(path: "added-since-preview"))
        var calls = 0
        var blocked = false
        controller.startConfirmedMove(
            selection.nodes, discardPileBatch: selection.discardPileBatch, directPreviews: selection.directPreviews,
            moveToTrash: { _ in calls += 1; return TrashMoveOutcome(.matches) },
            beginMove: {},
            onFinish: { _, result, error, _ in blocked = result.operations.isEmpty && error != nil }
        )
        try await waitUntil("The changed selection was revalidated") { !controller.isMovingFiles }
        #expect(calls == 0)
        #expect(blocked)
    }
}
