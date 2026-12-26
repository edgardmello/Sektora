import SwiftUI

/// Lists the biggest files in the home directory above a size threshold,
/// with multi-selection and a batch Move to Trash action.
struct LargeFilesView: View {
    @ObservedObject var model: LargeFilesModel
    var isReadOnly = false
    let revealInFinder: (URL) -> Void
    let scanFolder: (URL) -> Void
    let trash: ([LargeFileEntry]) async -> ToolTrashExecutor.Report
    let close: () -> Void

    @State private var confirmedItems: [LargeFileEntry] = []
    @State private var isConfirmingTrash = false
    @StateObject private var move = ToolTrashProgress()

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
            Divider()
            ToolTrashStatus(move: move)
            footer
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle(WorkspaceTool.largeFiles.title)
        .confirmationDialog(
            String(
                format: String(localized: "Move %lld files to the Trash?", comment: "Confirmation title for trashing selected large files."),
                model.selectedEntries.count
            ),
            isPresented: $isConfirmingTrash,
            titleVisibility: .visible
        ) {
            Button(String(localized: "Move to Trash", comment: "Confirm button for trashing selected large files."), role: .destructive) {
                moveToTrash()
            }
        } message: {
            Text(
                String(
                    format: String(localized: "%@ will be moved to the Trash. You can restore them from there.", comment: "Confirmation message for trashing selected large files."),
                    RadixFormatters.size(model.selectedSize)
                )
            )
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: WorkspaceTool.largeFiles.symbolName)
                .font(.title2)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(WorkspaceTool.largeFiles.title)
                    .font(.headline)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            HStack(spacing: 6) {
                Text(String(localized: "Over", comment: "Label before the large-files size threshold slider."))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Slider(
                    value: Binding(
                        get: { Double(model.thresholdIndex) },
                        set: { model.thresholdIndex = Int($0.rounded()) }
                    ),
                    in: 0...Double(LargeFilesModel.thresholdSteps.count - 1),
                    step: 1
                )
                .frame(width: 140)
                Text(RadixFormatters.size(model.threshold))
                    .font(.callout.monospacedDigit())
                    .frame(width: 70, alignment: .leading)
            }
            if model.isScanning {
                Button(String(localized: "Cancel")) { model.cancelScan() }
            } else {
                Button {
                    model.refresh()
                } label: {
                    Label(String(localized: "Scan again", comment: "Button to rescan for large files."), systemImage: "arrow.clockwise")
                }
                .disabled(move.running)
            }

            Button(action: close) {
                Image(systemName: "xmark")
            }
            .help(String(localized: "Back to scan workspace", comment: "Tooltip for closing a tool view."))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var subtitle: String {
        if model.isScanning && model.entries.isEmpty {
            return String(localized: "Scanning your home folder…", comment: "Progress subtitle while scanning for large files.")
        }
        if model.isIncomplete { return String(localized: "Scan incomplete") }
        let count = model.visibleEntries.count
        let total = RadixFormatters.size(model.visibleTotalSize)
        let threshold = RadixFormatters.size(model.threshold)
        if let scannedAt = model.scannedAt {
            return String(
                format: String(localized: "%lld files over %@ · %@ total · scanned %@", comment: "Large files summary: count, threshold, total size, relative scan time."),
                count, threshold, total, RadixFormatters.date(scannedAt)
            )
        }
        return String(
            format: String(localized: "%lld files over %@ · %@ total", comment: "Large files summary without a scan time."),
            count, threshold, total
        )
    }

    @ViewBuilder
    private var content: some View {
        if model.isScanning && model.entries.isEmpty {
            VStack(spacing: 12) {
                ProgressView()
                Text(String(localized: "Looking for large files…", comment: "Progress message while scanning for large files."))
                    .foregroundStyle(.secondary)
                if model.examinedFileCount > 0 {
                    Text(
                        String(
                            format: String(localized: "%lld files examined", comment: "Progress count of files examined during the large-files scan."),
                            model.examinedFileCount
                        )
                    )
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.tertiary)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if model.visibleEntries.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: model.isIncomplete ? "exclamationmark.triangle" : "checkmark.circle")
                    .font(.largeTitle)
                    .foregroundStyle(.secondary)
                Text(model.isIncomplete ? String(localized: "Scan incomplete") : String(localized: "No files over the threshold", comment: "Empty state when no large files match the threshold."))
                    .font(.headline)
                Text(String(localized: "Lower the threshold or scan again.", comment: "Empty state hint for the large files tool."))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            Table(model.visibleEntries) {
                TableColumn(String(localized: "Select", comment: "Column title for the selection checkbox in the large files table.")) { entry in
                    Toggle(
                        isOn: Binding(
                            get: { model.selectedIDs.contains(entry.url) },
                            set: { _ in model.toggleSelection(entry.url) }
                        )
                    ) {
                        EmptyView()
                    }
                    .disabled(entry.preview == nil || model.isScanning)
                    .toggleStyle(.checkbox)
                    .labelsHidden()
                    .accessibilityLabel(entry.name)
                    .help(entry.preview == nil ? String(localized: "Protected data") : String(localized: "Select to move to the Trash"))
                }
                .width(28)
                TableColumn(String(localized: "Name", comment: "Column title for the file name in the large files table.")) { entry in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(entry.name)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text((entry.url.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .contextMenu {
                        Button(String(localized: "Reveal in Finder", comment: "Context menu item to show a file in Finder.")) {
                            revealInFinder(entry.url)
                        }
                        Button(String(localized: "Scan in Sektora", comment: "Context menu item to scan a folder in Sektora.")) {
                            scanFolder(entry.url.deletingLastPathComponent())
                        }
                    }
                }
                TableColumn(String(localized: "Allocated")) { entry in
                    Text(RadixFormatters.size(entry.allocatedSize))
                        .monospacedDigit()
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
                .width(min: 90, ideal: 110, max: 140)
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Picker(String(localized: "Sort", comment: "Label for the large files sort order picker."), selection: $model.sortMode) {
                Text(String(localized: "By size", comment: "Sort large files by size.")).tag(LargeFilesModel.SortMode.size)
                Text(String(localized: "By name", comment: "Sort large files by name.")).tag(LargeFilesModel.SortMode.name)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 180)

            if !model.selectedEntries.isEmpty {
                CleanupSelectionSummary(count: model.selectedEntries.count, allocated: model.selectedSize,
                                        recovery: model.selectedRecovery)
            }
            Spacer()
            Button(String(localized: "Clear", comment: "Button to clear the large files selection.")) {
                model.clearSelection()
            }
            .disabled(model.selectedEntries.isEmpty)
            Button {
                confirmedItems = model.selectedEntries
                isConfirmingTrash = true
            } label: {
                if move.running {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Label(String(localized: "Move to Trash", comment: "Confirm button for trashing selected large files."), systemImage: "trash")
                }
            }
            .disabled(model.selectedEntries.isEmpty || move.running)
            .disabled(isReadOnly || model.isScanning)
            .keyboardShortcut(.delete, modifiers: [])
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private func moveToTrash() {
        guard !isReadOnly, !model.isScanning, confirmedItems == model.selectedEntries else { return }
        let urls = model.selectedEntries
        guard !urls.isEmpty else { return }
        move.run {
            let report = await trash(urls)
            model.removeEntries(report.moved)
            return report
        }
    }
}
