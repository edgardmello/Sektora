import SwiftUI

/// Projects workspace: locates Git working trees across the chosen roots
/// (including external disks), groups copies by normalized remote, and shows
/// removal candidates with evidence, blockers and pending checks.
///
/// Inspection only: nothing here moves, repairs or deletes a project. The
/// "preserve and remove" flow is a later, explicitly confirmed evolution.
struct ProjectsView: View {
    @ObservedObject var model: ProjectsModel
    @ObservedObject var clean: CleanModel
    let reviewArtifacts: (URL) -> Void
    let revealInFinder: (URL) -> Void
    let scanFolder: (URL) -> Void
    let close: () -> Void

    @State private var expanded: Set<String> = []

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            rootsBar
            Divider()
            content
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle(WorkspaceTool.projects.title)
        .task { await model.syncRoots() }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: WorkspaceTool.projects.symbolName)
                .font(.title2)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(WorkspaceTool.projects.title)
                    .font(.headline)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if model.isScanning {
                Button {
                    model.cancel()
                    clean.cancelScan()
                } label: {
                    Label(String(localized: "Stop", comment: "Button to cancel the projects discovery scan."), systemImage: "stop")
                }
            } else {
                Button {
                    model.refresh()
                    clean.refreshProjectInventory()
                } label: {
                    Label(String(localized: "Scan projects", comment: "Button to discover Git projects in the chosen roots."), systemImage: "arrow.clockwise")
                }
                .disabled(model.roots.isEmpty || clean.isCleaning || clean.isScanning)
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
        if model.isScanning {
            return String(
                format: String(localized: "Discovering projects… %lld folders examined", comment: "Progress subtitle while discovering Git projects."),
                model.examinedDirectories
            )
        }
        let copies = model.families.reduce(0) { $0 + $1.copies.count }
        if let scannedAt = model.scannedAt {
            return String(
                format: String(localized: "%lld families · %lld copies · scanned %@", comment: "Projects summary: family count, copy count and relative scan time."),
                model.families.count, copies, RadixFormatters.date(scannedAt)
            )
        }
        return String(localized: "Choose folders to discover Git projects.", comment: "Projects empty subtitle before the first scan.")
    }

    // MARK: Roots

    private var rootsBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(String(localized: "Search roots", comment: "Label for the list of folders scanned for Git projects."))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if let orca = model.suggestedOrca, !model.roots.contains(where: { $0.path == orca.path }) {
                    Button {
                        model.addRoot(orca)
                    } label: {
                        Label(String(localized: "Add ~/orca"), systemImage: "plus")
                            .font(.caption)
                    }
                    .help(orca.path)
                }
                Button {
                    Task { await model.suggestRoots() }
                } label: {
                    Text(String(localized: "Suggest", comment: "Button to add common development folders as search roots."))
                        .font(.caption)
                }
                Button {
                    chooseRoot()
                } label: {
                    Label(String(localized: "Add folder…", comment: "Button to add a search root for project discovery."), systemImage: "plus")
                        .font(.caption)
                }
                .disabled(model.fixtureHome != nil)
            }
            if model.roots.isEmpty {
                Text(String(localized: "No roots yet. Add a folder or use Suggest. External disks under /Volumes are supported.", comment: "Hint shown when no project search roots are configured."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                FlowLayout(spacing: 6) {
                    ForEach(model.roots, id: \.self) { root in
                        HStack(spacing: 4) {
                            Text(root.path)
                                .font(.caption.monospaced())
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Button {
                                model.removeRoot(root)
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.caption2)
                            }
                            .buttonStyle(.plain)
                            .help(String(localized: "Remove this root", comment: "Tooltip for removing a project search root."))
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(.quaternary, in: Capsule())
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private func chooseRoot() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = String(localized: "Add", comment: "Confirm button for adding project search roots.")
        if panel.runModal() == .OK {
            for url in panel.urls { model.addRoot(url) }
        }
    }

    // MARK: Content

    @ViewBuilder
    private var content: some View {
        if model.isScanning && model.families.isEmpty {
            VStack(spacing: 12) {
                ProgressView()
                Text(String(localized: "Discovering projects…", comment: "Progress label while discovering Git projects."))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if model.families.isEmpty && model.buildBackups.isEmpty {
            VStack(spacing: 8) {
                coverageBanner
                Image(systemName: "folder.badge.questionmark")
                    .font(.largeTitle)
                    .foregroundStyle(.secondary)
                Text(String(localized: "No projects found", comment: "Empty state when no Git projects were discovered."))
                    .font(.headline)
                Text(String(localized: "Add roots that contain your repositories, then scan.", comment: "Empty state hint for the projects tool."))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            let byProject = Dictionary(grouping: clean.categories.filter { $0.id.isBuildCategory }.flatMap(\.items)) {
                $0.projectRoot.map(CleanupSafety.canonical) ?? ""
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    coverageBanner
                    ForEach(model.families) { family in
                        familyCard(family, byProject: byProject)
                    }
                    buildBackupsSection
                    Text(String(localized: "Inspection only — no project is moved, repaired or deleted. Occupied size is not the same as recoverable space: APFS clones and snapshots can share blocks.", comment: "Footer disclaimer for the projects tool."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(16)
            }
        }
    }

    @ViewBuilder
    private var coverageBanner: some View {
        if !model.coverageIssues.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                label(String(localized: "Incomplete coverage", comment: "Title for the project discovery coverage warnings."), systemImage: "exclamationmark.triangle.fill", color: .orange)
                    .font(.caption.weight(.semibold))
                ForEach(model.coverageIssues, id: \.self) { issue in
                    Text(verbatim: issue)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    // MARK: Family card

    private func familyCard(_ family: ProjectFamily, byProject: [String: [CleanItem]]) -> some View {
        let isExpanded = expanded.contains(family.id)
        return VStack(alignment: .leading, spacing: 8) {
            Button {
                if isExpanded { expanded.remove(family.id) } else { expanded.insert(family.id) }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(family.displayName)
                            .font(.headline)
                        Text(verbatim: family.remoteNormalized ?? String(localized: "No remote (local only)", comment: "Label for a project family without a Git remote."))
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(
                        String(format: String(localized: "%lld copies", comment: "Number of working-tree copies in a project family."), family.copies.count)
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    Text(RadixFormatters.size(family.totalAllocated))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .buttonStyle(.plain)

            if isExpanded {
                ForEach(family.copies) { copy in
                    copyRow(copy, family: family, artifacts: byProject[CleanupSafety.canonical(copy.path)] ?? [])
                }
                candidatesSection(family)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10))
    }

    private func copyRow(_ copy: GitRepositoryFacts, family: ProjectFamily, artifacts: [CleanItem]) -> some View {
        let isPrimary = family.primaryPath == copy.path
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                kindBadge(copy)
                if copy.toolOwner == .orca && copy.kind != .clone {
                    Text(verbatim: copy.toolOwner.label).font(.caption2).foregroundStyle(.secondary)
                }
                if isPrimary && copy.kind == .clone {
                    Text(String(localized: "Primary", comment: "Badge marking the primary location of a project family."))
                        .font(.caption2.weight(.bold))
                        .padding(.horizontal, 6).padding(.vertical, 1)
                        .background(.blue.opacity(0.18), in: Capsule())
                }
                Text(copy.name)
                    .font(.callout.weight(.medium))
                Spacer()
                Button {
                    if isPrimary { model.clearPrimary(family) } else { model.markPrimary(family, path: copy.path) }
                } label: {
                    Text(isPrimary
                         ? String(localized: "Unmark", comment: "Button to remove the primary mark from a project copy.")
                         : String(localized: "Mark primary", comment: "Button to mark a project copy as the primary location."))
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .disabled(copy.kind != .clone)
                Button {
                    revealInFinder(copy.path)
                } label: {
                    Image(systemName: "folder")
                }
                .buttonStyle(.borderless)
                .help(String(localized: "Reveal in Finder", comment: "Tooltip to reveal a project copy in Finder."))
                .accessibilityLabel(String(localized: "Reveal in Finder", comment: "Tooltip to reveal a project copy in Finder."))
            }
            Text(copy.path.path)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            HStack(spacing: 10) {
                Label(copy.volumeName ?? String(localized: "Unknown"), systemImage: "externaldrive")
                if let modified = copy.size?.lastModified {
                    Text(String(localized: "Modified \(RadixFormatters.date(modified))"))
                }
                Text(copy.observedActivity ? String(localized: "Activity observed") : String(localized: "Activity unknown"))
                    .foregroundStyle(copy.observedActivity ? .orange : .secondary)
            }
            .font(.caption)
            if copy.kind == .worktree, let main = copy.commonDir {
                Label(main.deletingLastPathComponent().path, systemImage: "point.3.connected.trianglepath.dotted")
                    .font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
            }
            HStack(spacing: 10) {
                if let branch = copy.branch {
                    Text(verbatim: branch).font(.caption.monospaced())
                } else if copy.isDetached {
                    Text(String(localized: "detached", comment: "Label for a detached Git HEAD.")).font(.caption)
                }
                if let head = copy.headCommit {
                    Text(verbatim: String(head.prefix(8))).font(.caption.monospaced()).foregroundStyle(.secondary)
                }
                if let status = copy.status {
                    Text(
                        String(format: String(localized: "%lld changed · %lld untracked · %lld ignored", comment: "Git status counts for a project copy."), status.trackedChanges, status.untracked, status.ignored)
                    )
                    .font(.caption)
                    .foregroundStyle(status.hasLocalWork ? .orange : .secondary)
                } else if copy.kind == .workingFolder {
                    Text(String(localized: "No Git metadata. Original files are protected."))
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text(String(localized: "status not read", comment: "Label when Git status was not obtained for a copy.")).font(.caption).foregroundStyle(.tertiary)
                }
            }
            if let size = copy.size {
                HStack(spacing: 10) {
                    sizePart(String(localized: "Allocated"), size.totalAllocated)
                    sizePart(String(localized: "sources", comment: "Size bucket label for project source files."), size.sources)
                    sizePart(String(localized: "builds", comment: "Size bucket label for regenerable build output."), size.builds)
                    sizePart(String(localized: "deps", comment: "Size bucket label for regenerable dependencies."), size.dependencies)
                    sizePart(String(localized: "data", comment: "Size bucket label for irreplaceable data files."), size.data)
                    if !size.isComplete {
                        Text(String(localized: "partial", comment: "Label when a size breakdown is incomplete.")).font(.caption2).foregroundStyle(.orange)
                    }
                }
                .font(.caption.monospacedDigit())
            }
            if !artifacts.isEmpty, clean.scannedAt != nil, !clean.isScanning {
                HStack(spacing: 10) {
                    if artifacts.contains(where: \.canTrash) {
                        let recovery = clean.recovery(for: artifacts)
                        sizePart(recovery.isPartial ? String(localized: "Partial estimate") : String(localized: "Estimated recovery"),
                                 recovery.bytes)
                    } else {
                        verdictBadge(.protected)
                    }
                    Button(String(localized: "Review artifacts in Clean")) { reviewArtifacts(copy.path) }
                        .disabled(clean.isCleaning || model.isScanning)
                }
                .font(.caption)
            }
            if copy.isBrokenWorktree {
                label(copy.accessError ?? String(localized: "Broken worktree reference.", comment: "Fallback label for a broken worktree."), systemImage: "exclamationmark.triangle.fill", color: .red)
                    .font(.caption)
            } else if let accessError = copy.accessError {
                label(accessError, systemImage: "exclamationmark.triangle", color: .orange)
                    .font(.caption)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
    }

    private func sizePart(_ title: String, _ bytes: Int64) -> some View {
        Text(verbatim: "\(title) \(RadixFormatters.size(bytes))")
            .foregroundStyle(.secondary)
    }

    private func kindBadge(_ copy: GitRepositoryFacts) -> some View {
        let text: String
        let color: Color
        switch copy.kind {
        case .clone:
            text = copy.toolOwner == .none
                ? String(localized: "clone", comment: "Badge for an independent Git clone.")
                : String(format: String(localized: "clone · %@", comment: "Badge for a tool-managed Git clone."), copy.toolOwner.label)
            color = copy.toolOwner == .none ? .secondary : .purple
        case .worktree:
            text = String(localized: "worktree", comment: "Badge for a Git worktree.")
            color = .teal
        case .submodule:
            text = String(localized: "submodule", comment: "Badge for a Git submodule.")
            color = .teal
        case .workingFolder:
            text = String(localized: "Working folder")
            color = .secondary
        case .unknown:
            text = String(localized: "unknown", comment: "Badge for an unrecognized Git entry.")
            color = .orange
        }
        return Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background(color.opacity(0.18), in: Capsule())
            .foregroundStyle(color)
    }

    // MARK: Removal candidates

    @ViewBuilder
    private func candidatesSection(_ family: ProjectFamily) -> some View {
        let candidates = ProjectRemovalEvaluator.candidates(for: family)
        if !candidates.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text(String(localized: "Removal candidates (inspection only)", comment: "Section title for project removal candidates."))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                ForEach(candidates) { candidate in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            verdictBadge(candidate.verdict)
                            Text(candidate.copy.name).font(.caption.weight(.medium))
                            Text(RadixFormatters.size(candidate.copy.size?.totalAllocated ?? 0))
                                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                        ForEach(candidate.evidence, id: \.self) { line in
                            Text(verbatim: "• \(line)").font(.caption2).foregroundStyle(.secondary)
                        }
                        ForEach(candidate.blockers, id: \.self) { line in
                            Text(verbatim: "⛔ \(line)").font(.caption2).foregroundStyle(.red)
                        }
                        ForEach(candidate.pendingChecks, id: \.self) { line in
                            Text(verbatim: "… \(line)").font(.caption2).foregroundStyle(.orange)
                        }
                    }
                    .padding(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.background.opacity(0.4), in: RoundedRectangle(cornerRadius: 6))
                }
            }
        }
    }

    private func verdictBadge(_ verdict: RemovalVerdict) -> some View {
        let text: String
        let color: Color
        switch verdict {
        case .protected:
            text = String(localized: "protected", comment: "Verdict badge for a protected project copy.")
            color = .teal
        case .keep:
            text = String(localized: "keep", comment: "Verdict badge for a copy that must be kept.")
            color = .red
        case .reviewOnly:
            text = String(localized: "review", comment: "Verdict badge for a copy that needs review before removal.")
            color = .orange
        }
        return Text(text)
            .font(.caption2.weight(.bold))
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background(color.opacity(0.18), in: Capsule())
            .foregroundStyle(color)
    }

    // MARK: Build backups

    @ViewBuilder
    private var buildBackupsSection: some View {
        if !model.buildBackups.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text(String(localized: "Build backups (no live project)", comment: "Section title for pure build-output backup directories."))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                ForEach(model.buildBackups) { backup in
                    HStack(spacing: 8) {
                        Image(systemName: "archivebox").foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(backup.path.lastPathComponent).font(.callout.weight(.medium))
                            Text(backup.path.path).font(.caption.monospaced()).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle)
                        }
                        Spacer()
                        Button {
                            scanFolder(backup.path)
                        } label: {
                            Text(String(localized: "Scan", comment: "Button to scan a build backup folder for details.")).font(.caption)
                        }
                        .buttonStyle(.borderless)
                        Button {
                            revealInFinder(backup.path)
                        } label: {
                            Image(systemName: "folder")
                        }
                        .buttonStyle(.borderless)
                    }
                    .padding(8)
                    .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 6))
                }
            }
        }
    }

    private func label(_ text: String, systemImage: String, color: Color) -> some View {
        HStack(spacing: 5) {
            Image(systemName: systemImage).foregroundStyle(color)
            Text(verbatim: text).foregroundStyle(.secondary)
        }
    }
}

/// Minimal wrapping layout for root chips.
private struct FlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x + size.width > maxWidth, x > 0 {
                x = 0; y += rowHeight + spacing; rowHeight = 0
            }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: maxWidth == .infinity ? x : maxWidth, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x + size.width > bounds.maxX, x > bounds.minX {
                x = bounds.minX; y += rowHeight + spacing; rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}
