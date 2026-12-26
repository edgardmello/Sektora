import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    let softwareUpdates: SoftwareUpdateModel
    @AppStorage("selectedSettingsTab") private var selectedTab = SettingsTab.scanning

    var body: some View {
        TabView(selection: $selectedTab) {
            ScanningSettingsPane()
                .tabItem {
                    Label("Scanning", systemImage: "magnifyingglass")
                }
                .tag(SettingsTab.scanning)

            DiskMapSettingsPane()
                .tabItem { Label("Disk Maps", systemImage: "chart.pie") }
                .tag(SettingsTab.diskMaps)

            StatsSettingsPane()
                .tabItem { Label("Stats", systemImage: "chart.bar") }
                .tag(SettingsTab.stats)

            AISettingsPane()
                .tabItem { Label("AI", systemImage: "sparkles") }
                .tag(SettingsTab.ai)

            CleanSettingsPane()
                .tabItem { Label("Clean", systemImage: "trash") }
                .tag(SettingsTab.clean)

            GeneralSettingsPane(softwareUpdates: softwareUpdates)
                .tabItem { Label("General", systemImage: "gearshape") }
                .tag(SettingsTab.general)
        }
        .frame(width: 600, height: 580)
    }
}

private enum SettingsTab: String {
    case scanning
    case diskMaps
    case stats
    case ai
    case clean
    case general
}

private struct ScanningSettingsPane: View {
    @EnvironmentObject private var appModel: AppModel
    @State private var choosingSnapshotFolder = false

    var body: some View {
        Form {
            Section("Scan Options") {
                SettingsToggle(
                    "Include hidden files",
                    detail: "Include dotfiles and hidden folders. Volume scans always include them.",
                    isOn: $appModel.showHiddenFiles
                )
                SettingsToggle(
                    "Expand packages",
                    detail: "Explore app bundles and other packages as folders.",
                    isOn: $appModel.treatPackagesAsDirectories
                )
                SettingsToggle(
                    "Summarize large folders",
                    detail: "Group folders with thousands of tiny files.",
                    isOn: $appModel.autoSummarizeDirectories
                )
                SettingsToggle(
                    "Keep the current folder updated",
                    detail: "When possible, automatically refresh the folder you’re browsing as its contents change.",
                    isOn: $appModel.automaticallyRefreshFocusedFolder
                )
            }

            Section("Snapshots") {
                SettingsToggle(
                    "Save a snapshot after each scan",
                    detail: "Partial rescans and automatic refreshes are skipped.",
                    isOn: Binding(
                        get: { appModel.snapshotAutosaveFolder != nil },
                        set: { enabled in
                            if enabled {
                                choosingSnapshotFolder = true
                            } else {
                                appModel.snapshotAutosaveFolder = nil
                            }
                        }
                    )
                )
                if let folder = appModel.snapshotAutosaveFolder {
                    Toggle("Only save volume scans", isOn: $appModel.autosaveVolumesOnly)
                        .controlSize(.mini)
                    LabeledContent {
                        Button("Choose Folder…") { choosingSnapshotFolder = true }
                    } label: {
                        Text(verbatim: folder.path)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(folder.path)
                    }
                }
            }

            Section("Exclusions") {
                SettingsToggle(
                    "Use exclusions",
                    detail: "Skip matching files and folders when scanning.",
                    isOn: $appModel.useScanExclusions
                )
                ExclusionPatternsEditor(patterns: $appModel.exclusionPatterns)
                    .disabled(!appModel.useScanExclusions)
            }
        }
        .formStyle(.grouped)
        .fileImporter(isPresented: $choosingSnapshotFolder, allowedContentTypes: [.folder]) { result in
            guard case .success(let folder) = result else { return }
            appModel.snapshotAutosaveFolder = folder
        }
        .fileDialogDefaultDirectory(appModel.snapshotAutosaveFolder)
        .fileDialogMessage("Snapshot Folder")
        .fileDialogConfirmationLabel("Choose")
    }
}

private struct DiskMapSettingsPane: View {
    @EnvironmentObject private var appModel: AppModel
    @State private var previewMode = ScanVisualizationMode.sunburst

    var body: some View {
        Form {
            Section("Display") {
                Picker("Detail depth", selection: $appModel.maxRenderedDepth) {
                    ForEach(3...10, id: \.self) { depth in
                        Text("\(depth) levels").tag(depth)
                    }
                }
                .pickerStyle(.menu)

                Toggle("Show free space in volume scans", isOn: $appModel.showFreeSpaceInDiskMaps)
            }

            Section("Live Preview") {
                VStack(spacing: 0) {
                    Picker("Disk map preview", selection: $previewMode) {
                        Text("Sunburst").tag(ScanVisualizationMode.sunburst)
                        Text("Treemap").tag(ScanVisualizationMode.treemap)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(maxWidth: 240)
                    .padding(.top, 8)

                    SettingsDiskMapPreview(
                        mode: previewMode,
                        depthLimit: appModel.maxRenderedDepth,
                        showFreeSpace: appModel.showFreeSpaceInDiskMaps
                    )
                }
                .frame(maxWidth: .infinity)
            }
        }
        .formStyle(.grouped)
    }
}

private struct GeneralSettingsPane: View {
    @EnvironmentObject private var appModel: AppModel
    @ObservedObject var softwareUpdates: SoftwareUpdateModel
    @AppStorage(AppAppearance.storageKey) private var appearance = AppAppearance.system
    @AppStorage(MenuBarHealthPreference.storageKey) private var showsMenuBarHealth = MenuBarHealthPreference.defaultValue
    @State private var resetAction = SettingsResetAction.settings
    @State private var confirmsReset = false

    private var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
    }

    private var build: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—"
    }

    var body: some View {
        Form {
            Section {
                LabeledContent("Appearance") {
                    Picker("Appearance", selection: $appearance) {
                        ForEach(AppAppearance.allCases) { option in
                            Text(option.title).tag(option)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 215)
                }

                Toggle("Show health in menu bar", isOn: $showsMenuBarHealth)
            }

            Section("Software Updates") {
                HStack(spacing: 12) {
                    Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                        .font(.system(size: 32))
                        .foregroundStyle(.tint)
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 3) {
                        Text("Sektora").font(.headline)
                        Text("Version \(version) (\(build))").foregroundStyle(.secondary)
                    }
                    Spacer()
                    if softwareUpdates.isUpdateFeedConfigured {
                        CheckForUpdatesView(softwareUpdates: softwareUpdates)
                            .labelStyle(.titleOnly)
                    }
                }
                .padding(.vertical, 5)

                if softwareUpdates.isUpdateFeedConfigured {
                    Toggle(
                        "Automatically check for updates",
                        isOn: Binding(
                            get: { softwareUpdates.automaticallyChecksForUpdates },
                            set: { softwareUpdates.setAutomaticallyChecksForUpdates($0) }
                        )
                    )

                    Group {
                        if let lastCheck = softwareUpdates.lastUpdateCheckDate {
                            Text("Last checked \(lastCheck.formatted(date: .abbreviated, time: .shortened))")
                        } else {
                            Text("No update checks yet.")
                        }
                    }
                    .font(.callout)
                    .foregroundStyle(.secondary)
                }
            }

            Section {
                Toggle(isOn: Binding(
                    get: { appModel.isReadOnlyMode },
                    set: { appModel.setReadOnlyMode($0) }
                )) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Read-only mode", tableName: "Interface")
                        Text("Disable file cleanup actions while browsing.", tableName: "Interface")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
                .disabled(!appModel.canChangeReadOnlyMode)
                .accessibilityLabel(Text("Read-only mode", tableName: "Interface"))
                .accessibilityHint(Text("Disable file cleanup actions while browsing.", tableName: "Interface"))
            } header: {
                Text("File Cleanup", tableName: "Interface")
            }

            Section("Full Disk Access") {
                Label(
                    appModel.fullDiskAccessStatus.fullDiskAccessSettingsSummary,
                    systemImage: appModel.fullDiskAccessStatus.fullDiskAccessSystemImage
                )
                .foregroundStyle(appModel.fullDiskAccessStatus.fullDiskAccessColor)
                .font(.callout)

                Text("Allow Sektora to scan protected locations such as Mail, Messages, and Safari data.")
                    .foregroundStyle(.secondary)

                HStack {
                    Button("Open System Settings…") {
                        appModel.prepareAndOpenFullDiskAccessSettings()
                    }
                    Button("Recheck") {
                        appModel.refreshFullDiskAccessStatus()
                    }
                }
            }

            Section("Welcome") {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Get to know Sektora")
                        Text("Revisit the welcome screen and guided tour.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Show Welcome Screen") {
                        appModel.presentOnboarding()
                    }
                }
            }

            Section("Reset") {
                HStack {
                    Button("Clear Recent Scans…", role: .destructive) { confirm(.recents) }
                        .disabled(appModel.recentTargets.isEmpty)
                    Spacer()
                    Text("\(appModel.recentTargets.count) locations").foregroundStyle(.secondary)
                }
                Button("Reset Stats…", role: .destructive) { confirm(.stats) }
                    .disabled(appModel.usageStats.isEmpty)
                Button("Reset All Settings…", role: .destructive) { confirm(.settings) }
            }
        }
        .formStyle(.grouped)
        .alert(resetAction.title, isPresented: $confirmsReset) {
            Button("Cancel", role: .cancel) {}
            Button(resetAction.buttonTitle, role: .destructive) { performReset() }
        } message: {
            Text(resetAction.message)
        }
    }

    private func confirm(_ action: SettingsResetAction) {
        resetAction = action
        confirmsReset = true
    }

    private func performReset() {
        switch resetAction {
        case .settings:
            appModel.restoreDefaultPreferences()
            softwareUpdates.restoreDefaultPreferences()
            appearance = .system
        case .stats:
            appModel.clearUsageStats()
        case .recents:
            appModel.clearRecentTargets()
        }
    }
}

private enum SettingsResetAction {
    case settings
    case stats
    case recents

    var title: LocalizedStringKey {
        switch self {
        case .settings: "Reset all settings?"
        case .stats: "Reset stats?"
        case .recents: "Clear recent scans?"
        }
    }

    var buttonTitle: LocalizedStringKey {
        switch self {
        case .settings: "Reset All Settings"
        case .stats: "Reset Stats"
        case .recents: "Clear Recent Scans"
        }
    }

    var message: LocalizedStringKey {
        switch self {
        case .settings:
            "Restores default settings, including appearance, snapshot autosave, and exclusion patterns. Recent scans, stats, and Full Disk Access are kept."
        case .stats:
            "Clears the aggregate usage stats stored on this Mac. Preferences and recent scans are kept."
        case .recents:
            "Removes recent locations from the sidebar. Your files and saved scan snapshots are kept."
        }
    }
}

struct CleanSettingsPane: View {
    private let store: CleanDevRootsStore
    private let fixtureHome: URL?
    @State private var roots: [URL]

    init(store: CleanDevRootsStore = CleanDevRootsStore(), fixtureHome: URL? = nil) {
        self.store = store
        self.fixtureHome = fixtureHome
        _roots = State(initialValue: store.load())
    }
    @State private var suggestions: [URL] = []
    @State private var choosingFolder = false

    var body: some View {
        Form {
            Section {
                if roots.isEmpty {
                    Text("No developer folders yet. Add the folders that contain your projects.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(roots, id: \.path) { root in
                        LabeledContent {
                            Button("Remove", role: .destructive) { remove(root) }
                                .controlSize(.small)
                        } label: {
                            Text(verbatim: root.path)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help(root.path)
                        }
                    }
                }
                Button("Add Folder…") { choosingFolder = true }.disabled(fixtureHome != nil)
                HStack {
                    Text("External cache folder")
                    Spacer()
                    Text(verbatim: "orca-caches/{uv,npm}").foregroundStyle(.secondary)
                }
            } header: {
                Text("Developer Folders")
            } footer: {
                Text("Review generated files separately. Repositories, final products and unverified folders stay protected.")
            }

            Section("Suggestions") {
                ForEach(suggestions, id: \.path) { suggestion in
                    let alreadyAdded = roots.contains { $0.path == suggestion.path }
                    Button {
                        add(suggestion)
                    } label: {
                        HStack {
                            Text(verbatim: (suggestion.path as NSString).abbreviatingWithTildeInPath)
                            Spacer()
                            Image(systemName: alreadyAdded ? "checkmark" : "plus")
                                .foregroundStyle(.secondary)
                        }
                    }
                    .disabled(alreadyAdded)
                }
            }
        }
        .formStyle(.grouped)
        .task {
            roots = store.load()
            let home = fixtureHome ?? FileManager.default.homeDirectoryForCurrentUser
            suggestions = await Task.detached(priority: .utility) { CleanDevRoots.suggestedRoots(home: home) }.value
        }
        .fileImporter(isPresented: $choosingFolder, allowedContentTypes: [.folder]) { result in
            guard case .success(let folder) = result else { return }
            add(folder)
        }
        .fileDialogMessage("Developer Folder")
        .fileDialogConfirmationLabel("Add")
    }

    private func add(_ url: URL) {
        var current = store.load()
        current.append(url)
        current = CleanDevRoots.normalized(current.map(\.path))
        store.save(current)
        roots = current
    }

    private func remove(_ url: URL) {
        var current = store.load()
        current.removeAll { $0.path == url.path }
        store.save(current)
        roots = current
    }
}

private struct SettingsToggle: View {
    let title: LocalizedStringKey
    let detail: LocalizedStringKey
    @Binding var isOn: Bool

    init(_ title: LocalizedStringKey, detail: LocalizedStringKey, isOn: Binding<Bool>) {
        self.title = title
        self.detail = detail
        _isOn = isOn
    }

    var body: some View {
        Toggle(isOn: $isOn) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                Text(detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityLabel(Text(title))
        .accessibilityHint(Text(detail))
        .padding(.vertical, 3)
    }
}
