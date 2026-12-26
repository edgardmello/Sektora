#if DEBUG
import SwiftUI

/// An alternate Debug entry point. Never instantiate the live application
/// model, its update service, automatic scans or scheduled cleanup.
struct CleanupFixtureApp: App {
    var body: some Scene {
        Window(Text(verbatim: "Sektora · SEKTORA_FIXTURE"), id: "cleanup-fixture") {
            CleanupFixtureView()
                .frame(minWidth: 1100, minHeight: 660)
        }
        .defaultSize(width: 1250, height: 820)
    }
}

private struct CleanupFixtureView: View {
    @State private var session: FixtureSession?
    @State private var error: String?
    @State private var tool = WorkspaceTool.clean.id

    var body: some View {
        Group {
            if let session {
                tabs(session).defaultAppStorage(session.defaults)
            } else if let error {
                Text(verbatim: error)
            } else {
                ProgressView()
            }
        }
        .task {
            guard session == nil else { return }
            do {
                let home = try await FixtureSession.makeHome()
                session = try FixtureSession(home: home)
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func tabs(_ session: FixtureSession) -> some View {
        TabView(selection: $tool) {
            CleanView(model: session.clean, isReadOnly: { false }, revealInFinder: { _ in }, scanFolder: { _ in },
                      trash: { .init(blocked: $0.map(\.url)) }, openSystemMonitor: {}, openFullDiskAccessSettings: {}, close: {})
                .tabItem { tab(.clean) }.tag(WorkspaceTool.clean.id)
            ProjectsView(model: session.projects, clean: session.clean, reviewArtifacts: { project in
                session.clean.reviewProject(project)
                tool = WorkspaceTool.clean.id
            }, revealInFinder: { _ in }, scanFolder: { _ in }, close: {})
                .tabItem { tab(.projects) }.tag(WorkspaceTool.projects.id)
            AIUsageView(model: session.ai, revealInFinder: { _ in }, scanFolder: { _ in }, trash: { .init(blocked: $0.map(\.url)) }, close: {})
                .tabItem { tab(.aiUsage) }.tag(WorkspaceTool.aiUsage.id)
            LargeFilesView(model: session.large, revealInFinder: { _ in }, scanFolder: { _ in },
                           trash: { .init(blocked: $0.map(\.url)) }, close: {})
                .tabItem { tab(.largeFiles) }.tag(WorkspaceTool.largeFiles.id)
            MonitorView(model: session.monitor, clean: session.clean, openClean: { tool = WorkspaceTool.clean.id }, close: {})
                .tabItem { tab(.systemMonitor) }.tag(WorkspaceTool.systemMonitor.id)
            HealthPanel(monitor: session.monitor, aiUsage: session.ai, clean: session.clean) { tool = $0.id }
                .tabItem { Label("Sektora Health", systemImage: "menubar.rectangle") }.tag("health")
            CleanSettingsPane(store: session.clean.devRootsStore, fixtureHome: session.home)
                .tabItem { Label("Developer Folders", systemImage: "folder") }.tag("developer-folders")
            DiskDiagnosisView(model: session.diagnosis, highlights: .empty, hasComparison: false,
                              revealInFinder: { _ in }, scanFolder: { _ in }, compareSaved: {}, close: {})
                .tabItem { tab(.diskDiagnosis) }.tag(WorkspaceTool.diskDiagnosis.id)
        }
    }

    private func tab(_ tool: WorkspaceTool) -> some View {
        Label(tool.title, systemImage: tool.symbolName)
    }
}

@MainActor
private final class FixtureSession {
    let defaults: UserDefaults
    let home: URL
    let monitor = SystemMonitorModel(initial: .init(
        memoryTotal: 16_000_000_000, memoryUsed: 12_000_000_000, memoryCached: 2_000_000_000,
        diskTotal: 500_000_000_000, diskAvailable: 9_000_000_000,
        topProcesses: [.init(pid: 10, name: "Sample", residentBytes: 2_000_000_000, cpuPercent: 15)],
        wifi: .connected(channel: 36, signal: -80, rate: 540)), release: { 16_000_000 })
    let large = LargeFilesModel()
    let clean: CleanModel
    let ai: AIUsageModel
    let projects: ProjectsModel
    let diagnosis: DiskDiagnosisModel

    init(home: URL) throws {
        guard let defaults = UserDefaults(suiteName: UUID().uuidString) else { throw CocoaError(.fileWriteUnknown) }
        self.defaults = defaults
        self.home = home
        let roots = CleanDevRootsStore(defaults: defaults)
        roots.save([home.appendingPathComponent("Developer/Sample")])
        let policy = TrashSafetyPolicy(homeDirectory: home, mountedVolumeURLs: [], protectedLocations: [])
        let processes = [SystemProcessInfo(pid: 100, name: "fixture", executablePath: "")]
        let readings = [VolumeSpaceReading(volumeUUID: "Fixture", name: "Sample SSD", mountPath: "/",
                                            totalBytes: 500_000_000_000, freeBytes: 9_000_000_000,
                                            importantUsageBytes: nil, isInternal: true, isRootFileSystem: true)]
        let binary = home.appendingPathComponent("Cellar/uv/0.13.2/bin/uv")
        let executor = CacheCleanupExecutor(
            resolve: { _ in binary }, freeBytes: { _ in 9_000_000_000 }, run: { _, _, _, _ in 1 },
            home: home, devRoots: { [] }, processes: { processes }, prefixes: [home],
            volumeID: { _ in "fixture" }, isIdle: { _ in true }, policy: policy
        )
        clean = CleanModel(
            devRootsStore: roots, executor: executor,
            cloneRemover: .init(processes: { processes }, freeBytes: { _ in nil }, remove: { _ in throw CancellationError() }),
            deleter: .init(trashFolders: { [] }, freeBytes: { _ in nil }, remove: { _ in throw CancellationError() }),
            codeSignCloneRoot: nil, activityLog: CleanupActivityLog(fileURL: home.appendingPathComponent("cleanup.log")),
            defaults: defaults, scan: { devRoots, _, progress, onCategory in
                try await CleanScanner.scan(home: home, devRoots: devRoots, processes: processes, sources: .init(), policy: policy,
                                            progress: progress, onCategory: onCategory)
            }, volumeReadings: { readings }, swapUsedBytes: { nil }
        )
        clean.useFixtureScan = true
        ai = AIUsageModel(customPathsStore: .init(defaults: defaults), scanner: {
            try await AIUsageScanner.scan(home: home, processes: processes, environment: [:], customPaths: [])
        })
        projects = ProjectsModel(devRootsStore: roots, primaryStore: .init(defaults: defaults), fixtureHome: home)
        diagnosis = DiskDiagnosisModel(directoryURL: home, defaults: defaults, sampler: {
            DiskSpaceGrouping.logicalDisks(from: readings, sampledAt: Date())
        })
        // Simulated allocation so the real threshold slider needs no large files.
        let previewURL = home.appendingPathComponent("Downloads/export.mov")
        let image = home.appendingPathComponent("Library/Application Support/Claude/vm_bundles/rootfs.img")
        let file = LargeFileEntry(url: previewURL, name: previewURL.lastPathComponent, allocatedSize: 600_000_000, modifiedAt: .now)
        let vm = LargeFileEntry(url: image, name: image.lastPathComponent, allocatedSize: 550_000_000, modifiedAt: .now)
        let files = large
        Task {
            let inventory = await Task.detached {
                var review = file
                review.preview = CleanupPreview.capture(previewURL)
                return LargeFilesScanner.Inventory(entries: [review, vm],
                    reclaim: CleanReclaimIndex([previewURL: ItemReclaim(exclusiveBytes: 100_000_000)]), isIncomplete: false)
            }.value
            files.fixtureInventory = inventory
            files.apply(inventory)
        }
        clean.refresh()
        projects.refresh()
        ai.refresh()
        diagnosis.refreshNow()
    }

    @concurrent
    nonisolated static func makeHome() async throws -> URL {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        func write(_ path: String, _ data: Data = Data(repeating: 1, count: 4096)) throws {
            let file = home.appendingPathComponent(path)
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file, options: .withoutOverwriting)
        }
        try write("Downloads/export.mov")
        try write("Library/Caches/Google/Chrome/index")
        try write("Library/Application Support/Claude/Code Cache/index")
        try write("Library/Application Support/Claude/vm_bundles/rootfs.img")
        try write("Library/Group Containers/HUAQ24HBR6.dev.orbstack/data/data.img.raw")
        try write(".gemini/antigravity-cli/cache/auth.json")
        try write(".cache/codex-runtimes/bin/agent")
        try write(".hermes/cache/fixture")
        try write("Developer/Sample/package.json", Data("{}".utf8))
        try write("Developer/Sample/node_modules/demo/index.js")
        try write("orca/projects/Example/README.md")
        try write("orca/workspaces/Example/branch/.git", Data("gitdir: ../../missing/.git/worktrees/branch\n".utf8))
        try write("orca/Film/media/sample.mov")
        // Only a Mach-O marker for the preview. The executor above never
        // starts a process, even after confirming a simulated command.
        try write("Cellar/uv/0.13.2/bin/uv", Data([0xcf, 0xfa, 0xed, 0xfe]))
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: home.appendingPathComponent("Cellar/uv/0.13.2/bin/uv").path)
        try write("Cellar/uv/0.13.2/INSTALL_RECEIPT.json", Data("{}".utf8))
        let uv = ".gemini/antigravity-cli/cache/uv/"
        try write(uv + ".lock", Data())
        try write(uv + "CACHEDIR.TAG", Data("Signature: 8a477f597d28d172789f06886806bc55".utf8))
        try write(uv + "wheels-v7/pypi/item")
        try write(uv + "wheels-v6/pkg/item")
        return home
    }
}
#endif
