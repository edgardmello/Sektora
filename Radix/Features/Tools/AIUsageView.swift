import SwiftUI

/// Shows what AI tools cost this Mac: disk usage by tool and model, live
/// memory/CPU/GPU pressure, local servers, and every running AI process
/// (tools and MCP servers). Verified idle caches can be selected
/// and moved to the Trash (recoverable); application data is never cleanable.
struct AIUsageView: View {
    @ObservedObject var model: AIUsageModel
    var isReadOnly = false
    let revealInFinder: (URL) -> Void
    let scanFolder: (URL) -> Void
    let trash: ([AIUsageLocation]) async -> ToolTrashExecutor.Report
    let close: () -> Void

    @State private var runningFilter: RunningFilter = .all
    @State private var confirmedItems: [AIUsageLocation] = []
    @State private var isConfirmingTrash = false
    @StateObject private var move = ToolTrashProgress()

    enum RunningFilter: String, CaseIterable, Identifiable {
        case all
        case tools
        case mcp

        var id: String { rawValue }

        var title: String {
            switch self {
            case .all: String(localized: "All", comment: "AI running-process filter: every process.")
            case .tools: String(localized: "Tools", comment: "AI running-process filter: catalog tools only.")
            case .mcp: String(localized: "MCP", comment: "AI running-process filter: MCP servers only.")
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
            ToolTrashStatus(move: move)
            if let snapshot = model.snapshot, !AIUsageCleanup.reclaimableLocations(of: snapshot).isEmpty {
                Divider()
                footer
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle(WorkspaceTool.aiUsage.title)
        .confirmationDialog(
            String(
                format: String(localized: "Move %lld items to the Trash?", comment: "Confirmation title for trashing selected AI caches/models."),
                model.selectedLocations.count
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
                    format: String(localized: "%@ will be moved to the Trash. You can restore them from there.", comment: "Confirmation message for trashing selected AI caches/models."),
                    RadixFormatters.size(model.selectedSize)
                )
            )
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: WorkspaceTool.aiUsage.symbolName)
                .font(.title2)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(WorkspaceTool.aiUsage.title)
                    .font(.headline)
                Text(model.snapshot?.isIncomplete == true ? String(localized: "Scan incomplete") : WorkspaceTool.aiUsage.subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if let snapshot = model.snapshot {
                Text(RadixFormatters.size(snapshot.totalAllocatedSize))
                    .font(.title3.monospacedDigit())
                    .fontWeight(.semibold)
            }
            if model.isScanning {
                Button(String(localized: "Cancel")) { model.cancelScan() }
            } else {
                Button {
                    model.refresh()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .help(String(localized: "Rescan AI tool storage", comment: "Tooltip for the AI usage refresh button."))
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

    @ViewBuilder
    private var content: some View {
        if model.isScanning && model.snapshot == nil {
            VStack(spacing: 12) {
                ProgressView()
                Text("Measuring AI tool storage…")
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let snapshot = model.snapshot, !snapshot.tools.isEmpty || !snapshot.runningProcesses.isEmpty {
            VStack(spacing: 0) {
                metricsRow(snapshot: snapshot)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                Divider()
                HStack(alignment: .top, spacing: 0) {
                    diskList(snapshot: snapshot)
                    Divider()
                    runningPanel(snapshot: snapshot)
                        .frame(width: 320)
                }
            }
        } else {
            ContentUnavailableView(
                "No AI Tool Data",
                systemImage: "sparkles",
                description: Text(
                    "Sektora looks for models, caches and app data from tools like Ollama, LM Studio and Cursor."
                )
            )
        }
    }

    // MARK: - Metric cards

    private func metricsRow(snapshot: AIUsageSnapshot) -> some View {
        let candidates = AIUsageCleanup.reclaimableLocations(of: snapshot)
        let recovery = snapshot.reclaim.estimate(for: candidates.map(\.url))
        return HStack(spacing: 10) {
            metricCard(
                label: String(localized: "Allocated"),
                value: RadixFormatters.size(snapshot.totalAllocatedSize),
                detail: String(
                    format: String(localized: "%@ models · %@ cache", comment: "AI disk metric detail. First %@ is models size, second %@ is cache size."),
                    locale: .current,
                    RadixFormatters.size(snapshot.totalSize(ofCategory: .models)),
                    RadixFormatters.size(snapshot.totalSize(ofCategory: .caches))
                )
            )
            metricCard(
                label: String(localized: "Estimated recovery"),
                value: RadixFormatters.size(recovery.bytes),
                detail: snapshot.isIncomplete || recovery.isPartial
                    ? String(localized: "Partial estimate") : String(localized: "Caches")
            )
            metricCard(
                label: String(localized: "Memory Now", comment: "AI metric card: resident memory of running AI processes."),
                value: RadixFormatters.size(Int64(clamping: snapshot.totalResidentBytes)),
                detail: String(
                    format: String(localized: "%lld AI processes running", comment: "AI memory metric detail. %lld is the process count."),
                    locale: .current,
                    snapshot.runningProcesses.count
                )
            )
            metricCard(
                label: String(localized: "CPU Now", comment: "AI metric card: combined CPU share of AI processes."),
                value: String(format: "%.0f%%", locale: .current, snapshot.totalCPUPercent),
                detail: nil
            )
            metricCard(
                label: String(localized: "GPU", comment: "AI metric card: graphics processor utilization."),
                value: model.gpuUsage.map { String(format: "%.0f%%", locale: .current, $0) } ?? "—",
                detail: nil
            )
            metricCard(
                label: String(localized: "Local Servers", comment: "AI metric card: system-wide listening TCP sockets."),
                value: model.systemListeningCount.map(String.init) ?? "—",
                detail: String(
                    format: String(localized: "%lld AI listening", comment: "AI servers metric detail. %lld is the count of distinct ports owned by AI processes."),
                    locale: .current,
                    snapshot.aiListeningPortCount
                )
            )
        }
    }

    private func metricCard(label: String, value: String, detail: String?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.title3.monospacedDigit())
                .fontWeight(.semibold)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            if let detail {
                Text(detail)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(.quaternary.opacity(0.4)))
    }

    // MARK: - On disk

    private func diskList(snapshot: AIUsageSnapshot) -> some View {
        ScrollView {
            LazyVStack(spacing: 12) {
                HStack(spacing: 6) {
                    Text("On Disk")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text(
                        String(
                            format: String(localized: "Scanned %@", comment: "Relative time of the last scan or measurement."),
                            RadixFormatters.date(snapshot.scannedAt)
                        )
                    )
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    Spacer()
                }
                ForEach(snapshot.tools) { usage in
                    AIToolUsageCard(
                        usage: usage,
                        revealInFinder: revealInFinder,
                        scanFolder: scanFolder,
                        isSelected: { model.selectedURLs.contains($0) },
                        canSelect: { model.canSelect($0) },
                        toggleSelection: { model.toggleSelection($0) }
                    )
                }
            }
            .padding(16)
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Cleanup footer

    private var footer: some View {
        HStack(spacing: 10) {
            Button(String(localized: "Select all caches", comment: "AI cleanup button: select every tool's caches for trashing.")) {
                model.selectAllCaches()
            }
            .font(.callout)
            .disabled(model.isScanning || move.running || model.snapshot.map { AIUsageCleanup.reclaimableLocations(of: $0).isEmpty } != false)
            if !model.selectedLocations.isEmpty {
                CleanupSelectionSummary(count: model.selectedLocations.count, allocated: model.selectedSize,
                                        recovery: model.selectedRecovery)
            }
            Spacer()
            Button(String(localized: "Clear", comment: "Button to clear the large files selection.")) {
                model.clearSelection()
            }
            .disabled(model.selectedLocations.isEmpty)
            Button {
                confirmedItems = model.trashableSelection
                isConfirmingTrash = true
            } label: {
                if move.running {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Label(String(localized: "Move to Trash", comment: "Confirm button for trashing selected large files."), systemImage: "trash")
                }
            }
            .disabled(model.trashableSelection.isEmpty || move.running)
            .disabled(isReadOnly || model.isScanning)
            .keyboardShortcut(.delete, modifiers: [])
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private func moveToTrash() {
        guard !isReadOnly, !model.isScanning, confirmedItems == model.trashableSelection else { return }
        let locations = model.trashableSelection
        guard !locations.isEmpty else { return }
        move.run {
            let report = await trash(locations)
            model.clearSelection()
            model.refresh()
            return report
        }
    }

    // MARK: - Running now

    private func filteredProcesses(_ snapshot: AIUsageSnapshot) -> [AIRunningProcess] {
        let all = snapshot.runningProcesses.sorted { $0.residentBytes > $1.residentBytes }
        switch runningFilter {
        case .all: return all
        case .tools: return all.filter { $0.kind == .tool }
        case .mcp: return all.filter { $0.kind == .mcp }
        }
    }

    private func runningPanel(snapshot: AIUsageSnapshot) -> some View {
        let all = snapshot.runningProcesses
        let processes = filteredProcesses(snapshot)
        return VStack(alignment: .leading, spacing: 8) {
            Text("Running Now")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Picker("Filter", selection: $runningFilter) {
                ForEach(RunningFilter.allCases) { filter in
                    Text(verbatim: "\(filter.title) \(count(for: filter, in: all))")
                        .tag(filter)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            if processes.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "moon.zzz")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                    Text("Nothing running")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(processes) { process in
                            runningRow(process)
                        }
                    }
                }
            }
        }
        .padding(16)
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private func count(for filter: RunningFilter, in processes: [AIRunningProcess]) -> Int {
        switch filter {
        case .all: processes.count
        case .tools: processes.count { $0.kind == .tool }
        case .mcp: processes.count { $0.kind == .mcp }
        }
    }

    private func runningRow(_ process: AIRunningProcess) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(process.name)
                    .font(.callout)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(processSubtitle(process))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 1) {
                Text(process.cpuPercent.map { String(format: "%.0f%%", locale: .current, $0) } ?? "—")
                    .font(.caption.monospacedDigit())
                Text(RadixFormatters.size(Int64(clamping: process.residentBytes)))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 8).fill(.quaternary.opacity(0.3)))
    }

    private func processSubtitle(_ process: AIRunningProcess) -> String {
        if process.kind == .mcp {
            return String(localized: "MCP server", comment: "Subtitle for a running MCP server process.")
        }
        return AIToolCatalog.tool(id: process.toolID)?.name ?? process.toolID
    }
}

private struct AIToolUsageCard: View {
    let usage: AIToolUsage
    let revealInFinder: (URL) -> Void
    let scanFolder: (URL) -> Void
    let isSelected: (URL) -> Bool
    let canSelect: (AIUsageLocation) -> Bool
    let toggleSelection: (URL) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: usage.definition.symbolName)
                    .foregroundStyle(.secondary)
                Text(usage.definition.name)
                    .font(.headline)
                if usage.isRunning {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(.green)
                            .frame(width: 7, height: 7)
                        Text("Running")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Text(RadixFormatters.size(usage.totalAllocatedSize))
                    .font(.body.monospacedDigit())
                    .fontWeight(.medium)
            }

            ForEach(usage.locations) { location in
                HStack(spacing: 8) {
                    if canSelect(location) {
                        Toggle(
                            isOn: Binding(
                                get: { isSelected(location.url) },
                                set: { _ in toggleSelection(location.url) }
                            )
                        ) {
                            EmptyView()
                        }
                        .toggleStyle(.checkbox)
                        .labelsHidden()
                        .accessibilityLabel(location.url.path)
                        .help(String(localized: "Select to move to the Trash"))
                    } else {
                        let reason = location.isIncomplete ? String(localized: "Scan incomplete")
                            : usage.isRunning && location.preview != nil
                                ? String(localized: "Tool active or status unknown") : String(localized: "Protected data")
                        Image(systemName: "lock").foregroundStyle(.secondary)
                            .help(reason).accessibilityLabel(reason)
                    }
                    Text(location.category.title)
                        .font(.caption)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(.quaternary))
                    Text(location.url.path)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Text("\(location.fileCount) files")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Text(RadixFormatters.size(location.allocatedSize))
                        .font(.caption.monospacedDigit())
                }
                .contentShape(Rectangle())
                .contextMenu {
                    Button("Reveal in Finder", systemImage: "folder") {
                        revealInFinder(location.url)
                    }
                    Button("Scan in Sektora", systemImage: "chart.pie") {
                        scanFolder(location.url)
                    }
                }
            }

            if !usage.models.isEmpty {
                DisclosureGroup {
                    ForEach(usage.models) { model in
                        HStack(spacing: 8) {
                            Text(model.name)
                                .font(.caption)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Text(RadixFormatters.size(model.allocatedSize))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Text("Models")
                            .font(.caption.weight(.medium))
                        Text(verbatim: "\(usage.models.count)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }

            let ports = usage.processes.flatMap(\.listeningPorts).sorted()
            if !ports.isEmpty {
                Text(
                    String(
                        format: String(localized: "Listening on port %@", comment: "Local server ports reported for a running AI tool. %@ is a comma-separated port list."),
                        locale: .current,
                        ports.map(String.init).joined(separator: ", ")
                    )
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(.quaternary.opacity(0.4)))
    }
}

extension AIUsageCategory {
    var title: String {
        switch self {
        case .models:
            String(localized: "Models", comment: "AI usage category for downloaded model weights.")
        case .caches:
            String(localized: "Caches", comment: "AI usage category for regenerable caches.")
        case .appData:
            String(localized: "App Data", comment: "AI usage category for settings, history and extensions.")
        }
    }
}
