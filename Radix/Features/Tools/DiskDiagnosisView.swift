import SwiftUI

/// "Why did my disk fill up?" — shows the free-space trend per disk from the
/// local history, the configurable low-space alert, and (when a scan comparison
/// is loaded) the folders/files that explain the drop. It guides investigation
/// and reuses the existing file-review actions; it never deletes anything itself.
struct DiskDiagnosisView: View {
    @ObservedObject var model: DiskDiagnosisModel
    @State private var window: GrowthWindow = .week
    let highlights: DiskChangeHighlights
    let hasComparison: Bool
    let revealInFinder: (URL) -> Void
    let scanFolder: (URL) -> Void
    let compareSaved: () -> Void
    let close: () -> Void

    private let columns = [GridItem(.adaptive(minimum: 300, maximum: 460), spacing: 12)]

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    trendsSection
                    growthSection
                    alertSection
                    changesSection
                }
                .padding(16)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle(WorkspaceTool.diskDiagnosis.title)
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: WorkspaceTool.diskDiagnosis.symbolName)
                .font(.title2)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(WorkspaceTool.diskDiagnosis.title)
                    .font(.headline)
                Text(WorkspaceTool.diskDiagnosis.subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                model.refreshNow()
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .help(String(localized: "Sample free space now", comment: "Tooltip for refreshing disk free-space samples."))
            Button(action: close) {
                Image(systemName: "xmark")
            }
            .help(String(localized: "Back to scan workspace", comment: "Tooltip for closing a tool view."))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    // MARK: - Free-space trend

    private var trendsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(String(localized: "Free space over time", comment: "Section title for per-disk free-space trends."))
                .font(.headline)
            if model.trends.isEmpty {
                Text(String(localized: "Collecting the first free-space sample…", comment: "Empty state before any disk sample exists."))
                    .foregroundStyle(.secondary)
            } else {
                LazyVGrid(columns: columns, spacing: 12) {
                    ForEach(model.trends) { trend in
                        trendCard(trend)
                    }
                }
            }
        }
    }

    private func trendCard(_ trend: DiskSpaceTrend) -> some View {
        let isSelected = model.selectedDiskID == trend.diskID
        return VStack(alignment: .leading, spacing: 8) {
            Label(trend.displayName, systemImage: trend.isInternal ? "internaldrive" : "externaldrive")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            if !model.mounted.contains(trend.diskID) {
                Label(String(localized: "Disconnected · last reading"), systemImage: "externaldrive.badge.xmark")
                    .font(.caption).foregroundStyle(.secondary)
            } else if model.isCritical(trend) {
                Label(String(localized: "Critical space level"), systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.red)
            }
            Text(String(
                format: String(localized: "%@ free", comment: "Disk trend headline: current effective free space."),
                locale: .current,
                RadixFormatters.size(trend.currentFreeBytes)
            ))
            .font(.title2.monospacedDigit())
            .fontWeight(.semibold)

            if trend.hasHistory, let lost = trend.lostBytes, let referenceDate = trend.referenceDate {
                Text(String(
                    format: String(localized: "%@ since %@", comment: "Disk trend change: bytes lost (or gained) since the reference date."),
                    locale: .current,
                    signedSize(lost),
                    referenceDate.formatted(date: .abbreviated, time: .omitted)
                ))
                .font(.callout.monospacedDigit())
                .foregroundStyle(lost > 0 ? .red : .green)
            } else {
                Text(String(localized: "No earlier reference yet — history starts now.", comment: "Disk trend state when only one sample exists."))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            if let important = trend.currentImportantUsageBytes {
                Text(String(
                    format: String(localized: "≈ %@ for important writes", comment: "Disk trend detail: estimated space available for important usage, distinct from effective free space."),
                    locale: .current,
                    RadixFormatters.size(important)
                ))
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Text(String(
                format: String(localized: "of %@", comment: "Disk trend detail: total capacity."),
                locale: .current,
                RadixFormatters.size(trend.totalBytes)
            ))
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(.quaternary.opacity(0.4)))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(isSelected ? Color.accentColor : .clear, lineWidth: 2))
        .contentShape(Rectangle())
        .onTapGesture { model.selectDisk(trend.diskID) }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { model.selectDisk(trend.diskID) }
    }

    /// Formats a lost/gained byte count with an explicit sign (loss is positive).
    private func signedSize(_ lostBytes: Int64) -> String {
        let magnitude = RadixFormatters.size(abs(lostBytes))
        if lostBytes > 0 {
            return String(format: String(localized: "−%@", comment: "Disk trend: space lost, shown with a minus sign."), locale: .current, magnitude)
        } else if lostBytes < 0 {
            return String(format: String(localized: "+%@", comment: "Disk trend: space regained, shown with a plus sign."), locale: .current, magnitude)
        }
        return magnitude
    }

    @ViewBuilder private var growthSection: some View {
        if let disk = selectedTrend {
            let start = window.start(now: Date(), cleanup: model.cleanupDates[disk.diskID])
            let rows = model.growth.changes(diskID: disk.diskID, start: start, now: Date())
            let connected = model.mounted.contains(disk.diskID)
            VStack(alignment: .leading, spacing: 10) {
                Text(String(localized: "Growth in developer folders")).font(.headline)
                Picker(String(localized: "Period"), selection: $window) {
                    Text(String(localized: "Today")).tag(GrowthWindow.today)
                    Text(String(localized: "7 days")).tag(GrowthWindow.week)
                    Text(String(localized: "30 days")).tag(GrowthWindow.month)
                    Text(String(localized: "Since cleanup")).tag(GrowthWindow.cleanup)
                }.pickerStyle(.segmented).labelsHidden()
                if let free = model.freeChange(diskID: disk.diskID, since: start) {
                    LabeledContent(String(localized: "Free-space change"), value: signedSize(-free))
                        .font(.callout.monospacedDigit())
                }
                if model.samplingFolders {
                    Label(String(localized: "Sampling folders in stages…"), systemImage: "clock")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if model.coveragePartial || rows.contains(where: \.hasGap) {
                    Label(String(localized: "Partial coverage or gaps in the history"), systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange)
                }
                if rows.isEmpty || start == nil {
                    Text(String(localized: "No baseline for this period yet. Only approved developer folders are sampled."))
                        .font(.callout).foregroundStyle(.secondary)
                } else {
                    Text(String(localized: "Measured growth · files created in 7 days · source unknown"))
                        .font(.caption).foregroundStyle(.secondary)
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(rows) { row in
                            growthRow(row, mount: connected ? disk.mountPath : nil)
                        }
                    }
                }
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 10).fill(.quaternary.opacity(0.4)))
        }
    }

    private func growthRow(_ row: FolderGrowth, mount: String?) -> some View {
        let path = row.current.relativePath
        let delta = row.growth.map { signedSize(-$0) } ?? "—"
        let recent = row.current.recentBytes.map { RadixFormatters.size($0) } ?? "—"
        let date = row.current.date.formatted(date: .abbreviated, time: .shortened)
        let range = row.reference.map { $0.formatted(date: .abbreviated, time: .shortened) + " → " } ?? ""
        let values = [delta, recent, range + date, row.hasGap ? "△" : ""].filter { !$0.isEmpty }
        return changeRow(name: path, detail: values.joined(separator: "  ·  "),
                         url: mount.map { URL(filePath: $0).appending(path: path) })
    }

    // MARK: - Low-space alert

    private var alertSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(String(localized: "Low-space alert", comment: "Section title for the configurable low-space alert."))
                .font(.headline)
            Toggle(isOn: Binding(
                get: { model.alertSettings.isEnabled },
                set: { model.setAlertsEnabled($0) }
            )) {
                Text(String(localized: "Warn me when a disk drops below its threshold", comment: "Toggle enabling the low-space alert."))
            }
            HStack {
                Text(String(localized: "Internal SSD threshold", comment: "Label for the internal disk low-space threshold."))
                Spacer()
                Stepper(value: Binding(
                    get: { Double(model.alertSettings.internalThresholdBytes) / 1_000_000_000 },
                    set: { model.setInternalThresholdGB($0) }
                ), in: 1...500, step: 1) {
                    Text(String(
                        format: String(localized: "%lld GB", comment: "Internal disk threshold value in gigabytes."),
                        locale: .current,
                        Int(model.alertSettings.internalThresholdBytes / 1_000_000_000)
                    ))
                    .monospacedDigit()
                }
                .fixedSize()
            }
            HStack {
                Text(String(localized: "Internal SSD critical threshold"))
                Spacer()
                Stepper(value: Binding(
                    get: { Double(model.alertSettings.criticalThresholdBytes) / 1_000_000_000 },
                    set: { model.setCriticalThresholdGB($0) }
                ), in: 1...max(1, Double(model.alertSettings.internalThresholdBytes) / 1_000_000_000), step: 1) {
                    Text(String(format: String(localized: "%lld GB"), locale: .current,
                                model.alertSettings.criticalThresholdBytes / 1_000_000_000))
                        .monospacedDigit()
                }
                .fixedSize()
            }
            if let selected = selectedTrend {
                Toggle(isOn: Binding(
                    get: { model.alertSettings.mutedDiskIDs?.contains(selected.diskID) == true },
                    set: { model.setMuted($0, diskID: selected.diskID) }
                )) {
                    Text(String(localized: "Mute alerts for the selected disk"))
                }
            }
            Toggle(isOn: Binding(
                get: { model.alertSettings.externalThresholdBytes != nil },
                set: { model.setExternalThresholdGB($0 ? 25 : nil) }
            )) {
                Text(String(localized: "Also warn for external disks", comment: "Toggle enabling a low-space threshold for external disks."))
            }
            if let external = model.alertSettings.externalThresholdBytes {
                HStack {
                    Text(String(localized: "External disk threshold", comment: "Label for the external disk low-space threshold."))
                    Spacer()
                    Stepper(value: Binding(
                        get: { Double(external) / 1_000_000_000 },
                        set: { model.setExternalThresholdGB($0) }
                    ), in: 1...500, step: 1) {
                        Text(String(
                            format: String(localized: "%lld GB", comment: "External disk threshold value in gigabytes."),
                            locale: .current,
                            Int(external / 1_000_000_000)
                        ))
                        .monospacedDigit()
                    }
                    .fixedSize()
                }
            }
            Text(String(localized: "Each level alerts once until free space recovers."))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(.quaternary.opacity(0.4)))
    }

    // MARK: - What explains the drop

    private var changesSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(String(localized: "What explains the drop", comment: "Section title for the folders and files behind free-space loss."))
                .font(.headline)
            if !hasComparison {
                noComparisonState
            } else {
                if highlights.unknownGrowthCount > 0 {
                    Label(String(
                        format: String(localized: "%lld folder(s) were inaccessible in the earlier analysis — their growth is unknown, not zero.", comment: "Banner explaining that previously inaccessible folders have unknown growth."),
                        locale: .current,
                        highlights.unknownGrowthCount
                    ), systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.orange)
                }
                grownFoldersList
                addedFilesList
                recentDownloadsList
            }
        }
    }

    private var noComparisonState: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(String(localized: "No comparable analysis yet. Open a saved analysis to compare against now, or start a new scan of this disk.", comment: "Empty state guiding the user to load a comparison or scan."))
                .foregroundStyle(.secondary)
            HStack(spacing: 10) {
                Button(action: compareSaved) {
                    Label(String(localized: "Open Saved Analysis…", comment: "Button opening the comparison setup to choose saved snapshots."), systemImage: "doc.text.magnifyingglass")
                }
                Button {
                    if let trend = selectedTrend {
                        scanFolder(URL(filePath: trend.mountPath))
                    }
                } label: {
                    Label(String(localized: "Start New Scan", comment: "Button starting a fresh scan of the selected disk."), systemImage: "magnifyingglass")
                }
                .disabled(!model.mounted.contains(selectedTrend?.diskID ?? ""))
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(.quaternary.opacity(0.4)))
    }

    private var selectedTrend: DiskSpaceTrend? {
        model.trends.first(where: { $0.diskID == model.selectedDiskID }) ?? model.trends.first
    }

    private var grownFoldersList: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(String(localized: "Folders that grew", comment: "Subsection title for directories that increased in size."))
                .font(.subheadline)
            if highlights.topGrownFolders.isEmpty {
                Text(String(localized: "No folder growth detected.", comment: "Empty state for grown folders."))
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                ForEach(highlights.topGrownFolders, id: \.relativePath) { folder in
                    changeRow(
                        name: folder.name,
                        detail: String(format: String(localized: "+%@", comment: "Folder growth amount."), locale: .current, RadixFormatters.size(folder.allocatedDelta)),
                        url: folder.fileURL
                    )
                }
            }
        }
    }

    private var addedFilesList: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(String(localized: "New files", comment: "Subsection title for newly added files."))
                .font(.subheadline)
            if highlights.topAddedFiles.isEmpty {
                Text(String(localized: "No new files detected.", comment: "Empty state for added files."))
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                ForEach(highlights.topAddedFiles, id: \.relativePath) { row in
                    changeRow(
                        name: row.name,
                        detail: RadixFormatters.size(row.afterAllocatedSize ?? 0),
                        url: row.fileURL
                    )
                }
            }
        }
    }

    private var recentDownloadsList: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(String(localized: "Recent in Downloads", comment: "Subsection title for recently added files in the Downloads folder."))
                .font(.subheadline)
            if highlights.recentDownloads.isEmpty {
                Text(String(localized: "No recent Downloads additions.", comment: "Empty state for recent Downloads files."))
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                ForEach(highlights.recentDownloads, id: \.relativePath) { row in
                    changeRow(
                        name: row.name,
                        detail: RadixFormatters.size(row.afterAllocatedSize ?? 0),
                        url: row.fileURL
                    )
                }
            }
        }
    }

    private func changeRow(name: String, detail: String, url: URL?) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(name).lineLimit(1).truncationMode(.middle)
                Text(detail).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            Spacer()
            if let url {
                Button {
                    revealInFinder(url)
                } label: {
                    Image(systemName: "finder")
                }
                .buttonStyle(.borderless)
                .help(String(localized: "Reveal in Finder", comment: "Tooltip for revealing a file in Finder."))
                Button {
                    scanFolder(url)
                } label: {
                    Image(systemName: "magnifyingglass")
                }
                .buttonStyle(.borderless)
                .help(String(localized: "Scan this item", comment: "Tooltip for scanning a file or folder."))
            }
        }
        .padding(.vertical, 2)
    }
}
