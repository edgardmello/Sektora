import SwiftUI

/// Clean-by-risk workspace: one scan groups regenerable data, personal files
/// and irreplaceable data into categories. Tool commands have their own confirmation.
struct CleanView: View {
    @ObservedObject var model: CleanModel
    let isReadOnly: () -> Bool
    let revealInFinder: (URL) -> Void
    let scanFolder: (URL) -> Void
    let trash: ([URL]) async -> [URL]
    let openSystemMonitor: () -> Void
    let openFullDiskAccessSettings: () -> Void
    let close: () -> Void

    private struct PendingCleanup {
        let item: CleanItem
        let command: CacheCleanup
    }

    @State private var pendingCleanup: PendingCleanup?
    /// Trash items or snapshots waiting for confirmation; all of one category.
    @State private var pendingDeletion: [CleanItem] = []
    @State private var isConfirmingTrash = false
    @State private var isMovingToTrash = false
    @State private var isConfirmingCloneDeletion = false

    var body: some View {
        VStack(spacing: 0) {
            header
            diskSummaries
            Divider()
            content
            Divider()
            if let command = model.runningCommand {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(verbatim: command.display)
                    Button(String(localized: "Cancel")) { model.cancelCleanup() }
                }.padding(.top, 8)
            } else if model.isCleaning {
                ProgressView().controlSize(.small).padding(.top, 8)
            } else if let result = model.cleanupResult {
                Text(result.message).padding(.top, 8)
            }
            if let report = model.cloneReport, !model.isDeletingClones {
                Text(report.message).padding(.top, 8)
            }
            if let report = model.deletionReport, !model.isDeletingPermanently {
                Text(report.message).padding(.top, 8)
            }
            if model.failedTrashCount > 0 {
                Text(
                    String(
                        format: String(localized: "%lld items could not be moved to the Trash.", comment: "Clean result: how many selected items could not be moved to the Trash."),
                        model.failedTrashCount
                    )
                )
                .foregroundStyle(.orange)
                .padding(.top, 8)
            }
            footer
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle(WorkspaceTool.clean.title)
        .alert(String(localized: "Run cleanup command?"), isPresented: Binding(
            get: { pendingCleanup != nil },
            set: { if !$0 { pendingCleanup = nil } }
        ), presenting: pendingCleanup) { pending in
            Button(String(localized: "Clean cache"), role: .destructive) {
                Task { await model.runConfirmedCleanup(pending.item, command: pending.command, readOnly: isReadOnly()) }
            }
            Button(String(localized: "Cancel"), role: .cancel) {}
        } message: { pending in
            Text(verbatim: [pending.command.display, pending.item.url.path,
                String(localized: "This command bypasses the Trash and cannot be undone."),
                pending.command == .brew ? String(localized: "Homebrew also removes old installed versions.") : "",
                spaceWarning
            ].filter { !$0.isEmpty }.joined(separator: "\n\n"))
        }
        .alert(
            deletionTitle,
            isPresented: Binding(
                get: { !pendingDeletion.isEmpty },
                set: { if !$0 { pendingDeletion = [] } }
            ),
            presenting: pendingDeletion
        ) { items in
            Button(String(localized: "Delete permanently", comment: "Confirm button for permanently deleting unused browser copies."), role: .destructive) {
                Task { await model.deletePermanently(items, readOnly: isReadOnly()) }
            }
            Button(String(localized: "Cancel"), role: .cancel) {}
        } message: { items in
            Text(deletionMessage(items))
        }
        .alert(
            String(
                format: String(localized: "Delete %lld browser copies permanently?", comment: "Confirmation title for permanently deleting unused browser code-signing copies."),
                model.removableClones.count
            ),
            isPresented: $isConfirmingCloneDeletion
        ) {
            Button(String(localized: "Delete permanently", comment: "Confirm button for permanently deleting unused browser copies."), role: .destructive) {
                Task { await model.deleteRemovableClones(readOnly: isReadOnly()) }
            }
            Button(String(localized: "Cancel"), role: .cancel) {}
        } message: {
            Text(
                String(
                    format: String(localized: "Frees about %@. Each copy is checked again right before removal, and copies a running browser uses are skipped.", comment: "Confirmation message for permanently deleting unused browser copies: estimated space freed."),
                    RadixFormatters.size(model.removableClonesFreedSize ?? model.removableClones.reduce(0) { $0 + $1.allocatedSize })
                )
            )
        }
        .confirmationDialog(
            String(
                format: String(localized: "Move %lld files to the Trash?", comment: "Confirmation title for trashing selected large files."),
                model.selectedItems.count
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
            Image(systemName: WorkspaceTool.clean.symbolName)
                .font(.title2)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(WorkspaceTool.clean.title)
                    .font(.headline)
                if let subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            if model.isScanning && !showsScanningPlaceholder {
                ProgressView().controlSize(.small)
            }
            Button {
                model.refresh()
            } label: {
                Label(String(localized: "Scan again", comment: "Button to rescan for large files."), systemImage: "arrow.clockwise")
            }
            .disabled(isBusy)

            Button(action: close) {
                Image(systemName: "xmark")
            }
            .help(String(localized: "Back to scan workspace", comment: "Tooltip for closing a tool view."))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    /// Until a scan lists something, a placeholder replaces the categories.
    private var showsScanningPlaceholder: Bool {
        model.isScanning && model.categories.allSatisfy { $0.items.isEmpty }
    }

    private var subtitle: String? {
        if let scannedAt = model.scannedAt {
            return String(
                format: String(localized: "Scanned %@", comment: "Relative time of the last scan or measurement."),
                RadixFormatters.date(scannedAt)
            )
        }
        return model.isScanning
            ? String(localized: "Scanning cleanable data…", comment: "Progress subtitle while scanning clean categories.")
            : nil
    }

    @ViewBuilder
    private var diskSummaries: some View {
        if !model.diskSummaries.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(model.diskSummaries) { disk in
                    Text(diskLine(disk))
                }
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.bottom, 8)
        }
    }

    /// "Name · X free · cleaning frees ~Y → ~Z free"; "~" marks values that rest
    /// on an estimate meaningfully lower than the listed size.
    private func diskLine(_ disk: CleanDiskSummary) -> String {
        let free = RadixFormatters.size(disk.freeBytes)
        guard disk.freedBytes > 0 else {
            return String(
                format: String(localized: "%1$@ · %2$@ free", comment: "Clean disk summary: disk name and its free space."),
                disk.name, free
            )
        }
        let prefix = CleanReclaimIndex.isMeaningfullyLower(freed: disk.freedBytes, listed: disk.listedBytes) ? "~" : ""
        return String(
            format: String(localized: "%1$@ · %2$@ free · cleaning frees %3$@ → %4$@ free", comment: "Clean disk summary: disk name, free space now, space cleaning frees there and free space after. The 3rd and 4th values may start with ~ when estimated."),
            disk.name, free, prefix + RadixFormatters.size(disk.freedBytes), prefix + RadixFormatters.size(disk.freeAfterBytes)
        )
    }

    @ViewBuilder
    private var content: some View {
        if showsScanningPlaceholder {
            VStack(spacing: 12) {
                ProgressView()
                Text(String(localized: "Scanning cleanable data…", comment: "Progress subtitle while scanning clean categories."))
                    .foregroundStyle(.secondary)
                if model.examinedItemCount > 0 {
                    Text(
                        String(
                            format: String(localized: "%lld files examined", comment: "Progress count of files examined during the large-files scan."),
                            model.examinedItemCount
                        )
                    )
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.tertiary)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if model.categories.allSatisfy({ $0.items.isEmpty }), model.unreadableCategories.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "checkmark.circle")
                    .font(.largeTitle)
                    .foregroundStyle(.secondary)
                Text(String(localized: "Nothing to clean", comment: "Empty state when no clean candidates were found."))
                    .font(.headline)
                Text(String(localized: "Your Mac is tidy. Scan again anytime.", comment: "Empty state hint for the clean tool."))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text(spaceWarning).font(.callout).foregroundStyle(.secondary)
                    ForEach(model.lowSpaceAlerts) { alert in
                        lowSpaceBanner(alert)
                    }
                    buildToolWarning
                    unreadableBanner
                    ForEach(CleanRisk.allCases, id: \.self) { risk in
                        riskSection(risk)
                    }
                    if !model.emptyCategories.isEmpty {
                        Text(
                            String(
                                format: String(localized: "Checked, nothing found: %@", comment: "Clean footnote: list of category names the scan checked and found empty."),
                                model.emptyCategories.map(\.title).formatted(.list(type: .and))
                            )
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }
                .padding(16)
            }
        }
    }

    private func lowSpaceBanner(_ alert: CleanLowSpaceAlert) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 6) {
                Text(
                    String(
                        format: String(localized: "%1$@ is almost full: %2$@ free", comment: "Clean low-space banner title: disk name and its free space."),
                        alert.disk.name, RadixFormatters.size(alert.disk.freeBytes)
                    )
                )
                .font(.callout.weight(.semibold))
                if !alert.gains.isEmpty {
                    Text(String(localized: "Biggest gains here", comment: "Clean low-space banner: heading above the items that free the most space on the low disk."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    ForEach(alert.gains, id: \.url) { gain in
                        Text(verbatim: "\(gain.name) · ~\(RadixFormatters.size(gain.freedBytes))")
                            .font(.callout.monospacedDigit())
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                if let swap = alert.swapUsedBytes {
                    HStack(spacing: 8) {
                        Text(
                            String(
                                format: String(localized: "Swap is using %@. Quitting memory-heavy apps frees it.", comment: "Clean low-space banner: swap in use on the boot disk."),
                                RadixFormatters.size(swap)
                            )
                        )
                        .font(.callout)
                        Button(String(localized: "Open System Monitor", comment: "Clean low-space banner button that opens the System Monitor tool."), action: openSystemMonitor)
                            .controlSize(.small)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
    }

    /// Without Full Disk Access macOS hides some folders, which would look empty.
    @ViewBuilder
    private var unreadableBanner: some View {
        if !model.unreadableCategories.isEmpty {
            HStack(spacing: 8) {
                Image(systemName: "lock.fill")
                    .foregroundStyle(.orange)
                Text(
                    String(
                        format: String(localized: "macOS did not let Sektora read: %@. Allow Full Disk Access and scan again.", comment: "Clean warning: list of category names the scan could not read."),
                        model.unreadableCategories.map(\.title).sorted().formatted(.list(type: .and))
                    )
                )
                .font(.callout)
                Spacer()
                Button(String(localized: "Open Full Disk Access Settings"), action: openFullDiskAccessSettings)
                    .controlSize(.small)
            }
            .padding(10)
            .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    @ViewBuilder
    private var buildToolWarning: some View {
        if !model.runningBuildTools.isEmpty {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text(
                    String(
                        format: String(localized: "A build tool is running (%@). Cleaning build output now may interrupt it.", comment: "Warning shown when a build tool process is detected during a clean scan."),
                        model.runningBuildTools.joined(separator: ", ")
                    )
                )
                .font(.callout)
                Spacer()
            }
            .padding(10)
            .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    @ViewBuilder
    private func riskSection(_ risk: CleanRisk) -> some View {
        let categories = model.items(for: risk)
        if !categories.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: risk.symbolName)
                        .foregroundStyle(risk.tint)
                    Text(risk.title)
                        .font(.headline)
                    Text(RadixFormatters.size(model.size(for: risk)))
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                Text(risk.subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                ForEach(categories, id: \.id) { category in
                    categoryCard(category)
                }
            }
        }
    }

    private func categoryCard(_ category: CleanCategoryResult) -> some View {
        let isExpanded = model.expandedCategory == category.id
        let selectedCount = category.items.filter { model.selectedIDs.contains($0.url) }.count
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) {
                    model.expandedCategory = isExpanded ? nil : category.id
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 12)
                    Image(systemName: category.id.symbolName)
                        .foregroundStyle(.secondary)
                    Text(category.id.title)
                        .font(.callout.weight(.medium))
                    if selectedCount > 0 {
                        Text(verbatim: "\(selectedCount)")
                            .font(.caption2.monospacedDigit())
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(.quaternary, in: Capsule())
                    }
                    Spacer()
                    Text(
                        String(
                            format: String(localized: "%lld items · %@", comment: "Clean category summary: item count and total size."),
                            category.items.count,
                            category.items.allSatisfy(\.hasKnownSize)
                                ? sizeLabel(listed: category.totalSize, freed: model.estimatedSize(for: category.id))
                                : unknownSize
                        )
                    )
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded {
                Divider()
                if category.id == .browserCodeSignClones {
                    cloneControls
                    Divider()
                } else if let note = categoryNote(category.id) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(note)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        if category.items.contains(where: \.deletesPermanently) {
                            Button(deleteAllTitle(category)) { pendingDeletion = category.items }
                                .disabled(isBusy || isReadOnly())
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    Divider()
                }
                if category.items.contains(where: \.canTrash) {
                    HStack(spacing: 10) {
                        if category.items.contains(where: \.canBulkSelect) {
                            Button(String(localized: "Select all", comment: "Button to select every item in a clean category.")) {
                                model.selectAll(in: category.id)
                            }
                            .font(.caption)
                        }
                        Button(String(localized: "Deselect all", comment: "Button to clear the selection in a clean category.")) {
                            model.clearSelection(in: category.id)
                        }
                        .font(.caption)
                        .disabled(selectedCount == 0)
                        Spacer()
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    Divider()
                }
                categoryRows(category)
            }
        }
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
    }

    /// Renders only the model's visible page of rows, lazily, so expanding a
    /// category with thousands of items stays responsive.
    private func categoryRows(_ category: CleanCategoryResult) -> some View {
        let visible = model.visibleItems(in: category)
        let hidden = model.hiddenItemCount(in: category)
        return LazyVStack(alignment: .leading, spacing: 0) {
            if category.id.isBuildCategory {
                ForEach(projectGroups(visible), id: \.root.path) { group in
                    projectHeader(group)
                    ForEach(group.items) { item in
                        itemRow(item)
                        if item.id != group.items.last?.id {
                            Divider().padding(.leading, 40)
                        }
                    }
                }
            } else {
                ForEach(visible) { item in
                    itemRow(item)
                    if item.id != visible.last?.id {
                        Divider().padding(.leading, 40)
                    }
                }
            }
            if hidden > 0 {
                Divider()
                HStack(spacing: 10) {
                    Button(
                        String(
                            localized: "Show \(min(CleanModel.rowPageSize, hidden)) More",
                            comment: "Action that reveals more items of a long list."
                        )
                    ) {
                        model.showMoreRows()
                    }
                    .font(.caption)
                    Text(
                        String(
                            localized: "\(hidden) more not shown",
                            comment: "Caption with the number of clean category items not yet listed."
                        )
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
            }
        }
    }

    private struct ProjectGroup {
        let root: URL
        let items: [CleanItem]
        var totalSize: Int64 { items.reduce(0) { $0 + $1.allocatedSize } }
    }

    /// Groups build items by their project root, preserving the scanner's order
    /// (project path, then size). Items without a project root fall back to their
    /// parent directory so the grouping never drops a candidate.
    private func projectGroups(_ items: [CleanItem]) -> [ProjectGroup] {
        var order: [URL] = []
        var byRoot: [String: [CleanItem]] = [:]
        for item in items {
            let root = item.projectRoot ?? item.url.deletingLastPathComponent()
            let key = root.path
            if byRoot[key] == nil { order.append(root) }
            byRoot[key, default: []].append(item)
        }
        return order.map { root in ProjectGroup(root: root, items: byRoot[root.path] ?? []) }
    }

    private func projectHeader(_ group: ProjectGroup) -> some View {
        let urls = group.items.map(\.url)
        let allSelected = urls.allSatisfy { model.selectedIDs.contains($0) }
        return HStack(spacing: 8) {
            Toggle(
                isOn: Binding(
                    get: { allSelected },
                    set: { model.setSelection($0, for: urls) }
                )
            ) {
                EmptyView()
            }
            .toggleStyle(.checkbox)
            .labelsHidden()
            Image(systemName: "folder")
                .font(.caption)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 0) {
                Text(group.root.lastPathComponent)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                Text((group.root.path as NSString).abbreviatingWithTildeInPath)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            Text(RadixFormatters.size(group.totalSize))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(.quaternary.opacity(0.3))
    }

    private func itemRow(_ item: CleanItem) -> some View {
        HStack(spacing: 8) {
            if item.canTrash {
                Toggle(
                    isOn: Binding(
                        get: { model.selectedIDs.contains(item.url) },
                        set: { _ in model.toggleSelection(item.url) }
                    )
                ) {
                    EmptyView()
                }
                .toggleStyle(.checkbox)
                .labelsHidden()
            }
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(item.name)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let detail = item.detail {
                        Text(detail)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(.quaternary, in: Capsule())
                    }
                }
                Text((item.url.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .contextMenu {
                Button(String(localized: "Reveal in Finder", comment: "Context menu item to show a file in Finder.")) {
                    revealInFinder(item.url)
                }
                Button(String(localized: "Scan in Sektora", comment: "Context menu item to scan a folder in Sektora.")) {
                    scanFolder(item.url.deletingLastPathComponent())
                }
            }
            Spacer()
            if let command = item.cleanupCommand {
                VStack(alignment: .trailing) {
                    Text(verbatim: command.display).font(.caption.monospaced())
                    if item.category == .dockerData {
                        Text(String(localized: "VM size only. Prune build cache only.")).font(.caption)
                    }
                    if !model.availableCommands.contains(command) {
                        Text(command == .npx
                            ? String(localized: "npm with support for npm cache npx rm is required.")
                            : String(format: String(localized: "%@ not found"), command.tool))
                            .font(.caption).foregroundStyle(.orange)
                    } else if isReadOnly() {
                        Text(FileActionError.readOnlyMode.localizedDescription).font(.caption)
                    }
                }
                if item.cleanupCommands.contains(.uvPrune) {
                    uvCleanupButtons(item)
                } else {
                    Button(String(localized: "Clean cache")) { pendingCleanup = PendingCleanup(item: item, command: command) }
                        .disabled(!model.availableCommands.contains(command) || isReadOnly() || isBusy)
                }
            } else if item.deletesPermanently {
                if let block = item.codeSignBlock {
                    Text(block.message).font(.caption).foregroundStyle(.orange)
                } else if item.category != .browserCodeSignClones {
                    Button(String(localized: "Delete…", comment: "Row button that asks before permanently deleting one Trash item or snapshot.")) {
                        pendingDeletion = [item]
                    }
                    .disabled(isBusy || isReadOnly())
                }
            } else if !item.canTrash {
                Text(String(localized: "Size only")).font(.caption).foregroundStyle(.secondary)
            }
            itemSize(item)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    private func itemSize(_ item: CleanItem) -> some View {
        let freed = model.estimatedSize(for: item)
        return VStack(alignment: .trailing, spacing: 0) {
            Text(item.hasKnownSize ? RadixFormatters.size(item.allocatedSize) : unknownSize)
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
            if let freed, CleanReclaimIndex.isMeaningfullyLower(freed: freed, listed: item.allocatedSize) {
                Text(
                    String(
                        format: String(localized: "frees ~%@", comment: "Clean item caption: estimated space freed by removing the item."),
                        RadixFormatters.size(freed)
                    )
                )
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            }
        }
    }

    /// Both uv cleanups, each with the space it frees.
    private func uvCleanupButtons(_ item: CleanItem) -> some View {
        VStack(alignment: .trailing, spacing: 4) {
            Button(uvTitle(
                String(localized: "Remove unused", comment: "uv cache button: runs uv cache prune, which keeps packages that can still be reused."),
                freed: item.pruneFreedBytes
            )) {
                pendingCleanup = PendingCleanup(item: item, command: .uvPrune)
            }
            .help(Text(verbatim: CacheCleanup.uvPrune.display))
            Button(uvTitle(
                String(localized: "Remove everything", comment: "uv cache button: runs uv cache clean, which empties the cache."),
                freed: model.estimatedSize(for: item)
            )) {
                pendingCleanup = PendingCleanup(item: item, command: .uv)
            }
            .help(Text(verbatim: CacheCleanup.uv.display))
        }
        .controlSize(.small)
        .disabled(!model.availableCommands.contains(.uv) || isReadOnly() || isBusy)
    }

    private func uvTitle(_ action: String, freed: Int64?) -> String {
        guard let freed else { return action }
        return String(
            format: String(localized: "%1$@ · frees ~%2$@", comment: "Listed size and estimated space freed."),
            action, RadixFormatters.size(freed)
        )
    }

    private var isBusy: Bool { model.isCleaning || model.isScanning || isMovingToTrash }

    private var unknownSize: String {
        String(localized: "size unknown", comment: "Shown instead of a size for snapshots, because macOS does not report it.")
    }

    /// What to know before cleaning a category, shown above its items.
    private func categoryNote(_ id: CleanCategoryID) -> String? {
        switch id {
        case .trash:
            String(localized: "Files in the Trash still take up space until they are deleted. This includes the Trash of other connected disks.", comment: "Explanation of the Trash category in the clean tool.")
        case .localSnapshots:
            String(localized: "Snapshots keep recently deleted data on this disk. macOS removes them by itself when space runs low; backups on your backup disk are not affected.", comment: "Explanation of the local Time Machine snapshots category.")
        case .spotlightJournals:
            String(localized: "macOS keeps every Spotlight processing journal instead of replacing the finished one, so this folder grows by the day. Spotlight rebuilds them from your documents.", comment: "Explanation of the Spotlight index journals category.")
        case .mailAttachments:
            String(localized: "Attachments of 1 MB or more. Mail can download them again only while the message is still on the server.", comment: "Explanation of the Mail attachments category.")
        case .appLeftovers:
            String(localized: "Data of apps that were not found on this Mac, unchanged for 30 days. Check each one: the app may be on a disk that is not connected.", comment: "Explanation of the uninstalled app leftovers category.")
        case .browserCaches where !model.runningBrowsers.isEmpty:
            String(
                format: String(localized: "Quit %@ first: an open browser writes its cache again.", comment: "Browser caches warning: list of browsers that are running."),
                model.runningBrowsers.formatted(.list(type: .and))
            )
        default:
            nil
        }
    }

    private func deleteAllTitle(_ category: CleanCategoryResult) -> String {
        switch category.id {
        case .trash:
            String(
                format: String(localized: "Empty Trash (%@)…", comment: "Button that asks before permanently deleting every Trash item: total size."),
                sizeLabel(listed: category.totalSize, freed: model.estimatedSize(for: category.id))
            )
        case .spotlightJournals:
            String(
                format: String(localized: "Delete all journals (%@)…", comment: "Button that asks before permanently deleting every Spotlight index journal: total size."),
                sizeLabel(listed: category.totalSize, freed: model.estimatedSize(for: category.id))
            )
        default:
            String(localized: "Delete all snapshots…", comment: "Button that asks before deleting every local Time Machine snapshot.")
        }
    }

    private var deletionTitle: String {
        switch pendingDeletion.first?.category {
        case .localSnapshots:
            String(format: String(localized: "Delete %lld local snapshots?", comment: "Confirmation title for deleting local Time Machine snapshots."), pendingDeletion.count)
        case .spotlightJournals:
            String(format: String(localized: "Delete %lld Spotlight index journals permanently?", comment: "Confirmation title for permanently deleting Spotlight index journals."), pendingDeletion.count)
        default:
            String(format: String(localized: "Delete %lld Trash items permanently?", comment: "Confirmation title for permanently deleting Trash items."), pendingDeletion.count)
        }
    }

    private func deletionMessage(_ items: [CleanItem]) -> String {
        var lines = items.prefix(5).map(\.name)
        if items.count > lines.count { lines.append("…") }
        let warning = items.first?.category == .localSnapshots
            ? String(localized: "You will no longer be able to restore files from these moments without your backup disk. This cannot be undone.", comment: "Confirmation message for deleting local Time Machine snapshots.")
            : String(
                format: String(localized: "Frees about %@. This cannot be undone.", comment: "Confirmation message for permanently deleting Trash items: estimated space freed."),
                RadixFormatters.size(model.freedSize(for: items))
            )
        return lines.joined(separator: "\n") + "\n\n" + warning
    }

    /// The listed size, followed by the estimated space freed when there is one
    /// and it is meaningfully lower.
    private func sizeLabel(listed: Int64, freed: Int64?) -> String {
        guard let freed, CleanReclaimIndex.isMeaningfullyLower(freed: freed, listed: listed) else {
            return RadixFormatters.size(listed)
        }
        return String(
            format: String(localized: "%1$@ · frees ~%2$@", comment: "Listed size and estimated space freed."),
            RadixFormatters.size(listed), RadixFormatters.size(freed)
        )
    }

    private var cloneControls: some View {
        let removable = model.removableClones
        return VStack(alignment: .leading, spacing: 8) {
            Text(String(localized: "Chromium browsers copy themselves here at each launch or update and often never remove the copies. Unused copies are deleted permanently, because the Trash would not free the space.", comment: "Explanation of browser code-signing copies in the clean tool."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Button(String(
                    format: String(localized: "Delete %lld unused copies (%@)", comment: "Button to permanently delete unused browser copies: count and total size."),
                    removable.count, sizeLabel(listed: removable.reduce(0) { $0 + $1.allocatedSize }, freed: model.removableClonesFreedSize)
                )) {
                    isConfirmingCloneDeletion = true
                }
                .disabled(removable.isEmpty || isBusy || isReadOnly())
                Spacer()
            }
            Toggle(String(localized: "Delete unused copies older than 24 hours every week", comment: "Toggle for the weekly automatic removal of unused browser copies."), isOn: $model.autoDeletesClones)
                .toggleStyle(.checkbox)
                .font(.caption)
                .help(String(localized: "Runs while Sektora is open. Every removal is logged in ~/Library/Logs/Sektora/cleanup.log.", comment: "Help for the weekly automatic removal of unused browser copies."))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var spaceWarning: String {
        String(localized: "“Frees” accounts for APFS clones and hard links. Local Time Machine snapshots can keep deleted data on disk for a while.", comment: "Explains how the estimated space freed is measured and why free space can lag behind.")
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if !model.selectedItems.isEmpty {
                Text(
                    String(
                        format: String(localized: "%lld selected · %@", comment: "Selection summary: count and total size."),
                        model.selectedItems.count, sizeLabel(listed: model.selectedSize, freed: model.selectedFreedSize)
                    )
                )
                .font(.callout.monospacedDigit())
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(.quaternary, in: Capsule())
            }
            Spacer()
            Button(String(localized: "Clear", comment: "Button to clear the large files selection.")) {
                model.clearSelection()
            }
            .disabled(model.selectedItems.isEmpty)
            Button {
                isConfirmingTrash = true
            } label: {
                if isMovingToTrash {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Label(String(localized: "Move to Trash", comment: "Confirm button for trashing selected large files."), systemImage: "trash")
                }
            }
            .disabled(model.selectedItems.isEmpty || isBusy || isReadOnly())
            .keyboardShortcut(.delete, modifiers: [])
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private func moveToTrash() {
        let urls = model.selectedItems.map(\.url)
        // A scan's result predates the trash and would list the moved items again.
        guard !urls.isEmpty, !model.isScanning else { return }
        isMovingToTrash = true
        Task {
            let moved = await trash(urls)
            model.recordMovedToTrash(moved, requested: urls.count)
            isMovingToTrash = false
        }
    }
}

// MARK: - Presentation metadata

extension CleanRisk {
    var title: String {
        switch self {
        case .safe:
            String(localized: "Safe to clean", comment: "Risk group title for regenerable data.")
        case .review:
            String(localized: "Review before cleaning", comment: "Risk group title for personal files.")
        case .care:
            String(localized: "Handle with care", comment: "Risk group title for irreplaceable data.")
        }
    }

    var subtitle: String {
        switch self {
        case .safe:
            String(localized: "Regenerable data — apps recreate it as needed.", comment: "Risk group description for regenerable data.")
        case .review:
            String(localized: "Your files — look before removing.", comment: "Risk group description for personal files.")
        case .care:
            String(localized: "Cannot be recreated — keep backups.", comment: "Risk group description for irreplaceable data.")
        }
    }

    var symbolName: String {
        switch self {
        case .safe: "checkmark.shield"
        case .review: "eye"
        case .care: "exclamationmark.triangle"
        }
    }

    var tint: Color {
        switch self {
        case .safe: .green
        case .review: .orange
        case .care: .red
        }
    }
}

extension CleanCategoryID {
    var title: String {
        switch self {
        case .userCaches:
            String(localized: "User Caches", comment: "Clean category for per-app caches.")
        case .browserCodeSignClones:
            String(localized: "Browser Code-Signing Copies", comment: "Clean category for copies Chromium browsers leave in the temporary folder.")
        case .xdgCaches:
            String(localized: "XDG Caches", comment: "Clean category for cache folders in ~/.cache.")
        case .browserCaches:
            String(localized: "Browser Caches", comment: "Clean category for browser caches.")
        case .systemLogs:
            String(localized: "System Logs", comment: "Clean category for user-level logs.")
        case .spotlightJournals:
            String(localized: "Spotlight Index Journals", comment: "Clean category for CoreSpotlight document-processing journals that macOS rebuilds on its own.")
        case .xcodeDerivedData:
            String(localized: "Xcode Derived Data", comment: "Clean category for Xcode build intermediates.")
        case .packageCaches:
            String(localized: "Package Manager Caches", comment: "Clean category for npm, Yarn, Homebrew, Cargo and Gradle caches.")
        case .trash:
            String(localized: "Trash", comment: "Clean category for files in the Trash.")
        case .localSnapshots:
            String(localized: "Time Machine Local Snapshots", comment: "Clean category for local Time Machine snapshots.")
        case .mailAttachments:
            String(localized: "Mail Attachments", comment: "Clean category for large attachments stored by Mail.")
        case .appLeftovers:
            String(localized: "Uninstalled App Leftovers", comment: "Clean category for data of apps that are no longer installed.")
        case .oldDownloads:
            String(localized: "Old Downloads", comment: "Clean category for downloads older than 90 days.")
        case .duplicateDownloads:
            String(localized: "Duplicate Downloads", comment: "Clean category for same-content files in Downloads.")
        case .largeOldFiles:
            String(localized: "Large Old Files", comment: "Clean category for personal files older than 180 days and larger than 100 MB.")
        case .duplicateFiles:
            String(localized: "Duplicate Files", comment: "Clean category for same-content files across developer folders and Downloads.")
        case .iosBackups:
            String(localized: "iOS Backups", comment: "Clean category for local iPhone and iPad backups.")
        case .xcodeArchives:
            String(localized: "Xcode Archives", comment: "Clean category for Xcode app archives.")
        case .dockerData:
            String(localized: "Docker and OrbStack Data", comment: "Clean category for Docker and OrbStack virtual machine data.")
        case .buildArtifacts:
            String(localized: "Build Artifacts", comment: "Clean category for regenerable build output in developer projects.")
        case .dependencies:
            String(localized: "Dependencies", comment: "Clean category for installed dependencies such as node_modules and virtual environments.")
        case .trackedBuildOutput:
            String(localized: "Committed Build Output", comment: "Clean category for build output that is committed to git.")
        }
    }

    var symbolName: String {
        switch self {
        case .userCaches, .xdgCaches: "internaldrive"
        case .browserCodeSignClones: "square.on.square.dashed"
        case .browserCaches: "globe"
        case .systemLogs: "doc.text"
        case .spotlightJournals: "magnifyingglass"
        case .xcodeDerivedData: "hammer"
        case .packageCaches: "shippingbox"
        case .trash: "trash"
        case .localSnapshots: "clock.badge.xmark"
        case .mailAttachments: "paperclip"
        case .appLeftovers: "app.dashed"
        case .oldDownloads: "arrow.down.circle"
        case .duplicateDownloads: "doc.on.doc"
        case .largeOldFiles: "clock.arrow.circlepath"
        case .duplicateFiles: "doc.on.doc.fill"
        case .iosBackups: "iphone"
        case .xcodeArchives: "archivebox"
        case .dockerData: "cube"
        case .buildArtifacts: "hammer.circle"
        case .dependencies: "shippingbox.circle"
        case .trackedBuildOutput: "arrow.triangle.branch"
        }
    }
}
private extension CacheCleanupExecutor.Result {
    var message: String {
        switch self {
        case .completed(let gain):
            if let gain {
                return String(format: String(localized: "Free space gained: %@"), RadixFormatters.size(gain))
            }
            return String(localized: "Cleanup finished. Free space could not be measured.")
        case .unavailable:
            return String(localized: "Tool or cache unavailable.")
        case .cancelled:
            return String(localized: "Cleanup cancelled.")
        case .inUse:
            return String(localized: "The uv cache is in use by running uv processes, such as MCP servers in AI apps. Quit those apps and try again.", comment: "Result when a uv cache cleanup did not run because other processes hold the cache.")
        case .timedOut:
            return String(localized: "Cleanup timed out and was stopped.")
        case .failed:
            return String(localized: "Cleanup failed. Check that the tool is ready.")
        }
    }
}

private extension CodeSignCloneBlock {
    var message: String {
        switch self {
        case .inUse:
            String(localized: "In use by a running browser", comment: "Why a browser copy cannot be deleted: a running process uses it.")
        case .processListUnavailable:
            String(localized: "Kept: running apps could not be checked", comment: "Why a browser copy cannot be deleted: the process list is unavailable.")
        case .tooRecent:
            String(localized: "Less than 24 hours old while the browser runs", comment: "Why a browser copy cannot be deleted: it is recent and its browser is running.")
        }
    }
}

private extension PermanentDeletionReport {
    var message: String {
        String(
            format: String(localized: "Deleted %1$lld items, %2$lld failed. Free space gained: %3$@", comment: "Result of a permanent deletion: deleted count, failed count and measured free space gained."),
            removed.count, failed.count, RadixFormatters.size(freedBytes ?? estimatedBytes)
        )
    }
}

private extension CodeSignClonePruneReport {
    var message: String {
        String(
            format: String(localized: "Deleted %1$lld copies, skipped %2$lld. Free space gained: %3$@", comment: "Result of deleting browser copies: deleted count, skipped count and measured free space gained."),
            removed.count, skipped.count + failed.count, RadixFormatters.size(freedBytes ?? removedBytes)
        )
    }
}
